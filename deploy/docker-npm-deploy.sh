#!/usr/bin/env bash
# ============================================================
#  kanle 一键部署脚本（Docker + 已有 Nginx Proxy Manager）
#
#  用法：
#    bash deploy/docker-npm-deploy.sh [域名]
#    DOMAIN=kanle.example.com bash deploy/docker-npm-deploy.sh
#    DOMAIN=kanle.example.com ADMIN_PASSWORD='YourPassword' bash deploy/docker-npm-deploy.sh
#
#  说明：
#    - 首次运行会生成 deploy/linux/.env，并随机生成数据库密码、
#      JWT_SECRET 和管理员密码。
#    - 从 GHCR 拉取 GitHub Actions 构建好的前后端镜像并启动，
#      不在服务器上构建镜像。
#    - 不会启动 Caddy，不会占用 80/443，反向代理由 NPM 自行配置。
#    - 可重复执行；已有 .env、数据库数据和上传文件会被保留。
# ============================================================

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEPLOY_DIR="$SCRIPT_DIR/linux"
COMPOSE_FILE="$DEPLOY_DIR/docker-compose.npm.yml"
ENV_FILE="$DEPLOY_DIR/.env"
UPLOADS_DIR="$REPO_ROOT/backend/public/uploads"
PLUGINS_DIR="$REPO_ROOT/backend/plugins"
DB_INIT_FILE="$DEPLOY_DIR/database/kanle.sql"

log()  { printf '\033[1;32m[kanle]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[kanle]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[kanle]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
kanle 一键部署脚本（Docker + 已有 NPM 反向代理）

用法：
  bash deploy/docker-npm-deploy.sh [域名]
  DOMAIN=kanle.example.com bash deploy/docker-npm-deploy.sh
  bash deploy/docker-npm-deploy.sh --help

可用环境变量（留空则使用默认值/自动生成）：
  DOMAIN               站点域名，如 kanle.example.com（首次运行必填）
  DB_PASSWORD          MySQL root / kanle 用户密码
  JWT_SECRET           后端 JWT 密钥
  REVALIDATE_SECRET    前后端按需重验证密钥，默认 kanle-revalidate
                       （若 GitHub 仓库配置了同名 Variable，需要与其一致）
  ADMIN_USERNAME       后台用户名，默认 admin
  ADMIN_EMAIL          后台邮箱，默认 admin@kanle.net
  ADMIN_PASSWORD       后台密码
  IMAGE_TAG            镜像标签，默认 latest（如 sha-abc1234 可固定版本）
  GHCR_USERNAME        私有 GHCR 包时用于登录的 GitHub 用户名
  GHCR_TOKEN           私有 GHCR 包时用于登录的 PAT（需 read:packages）

脚本不会配置 NPM 反向代理，结束后会打印需要你在 NPM 里填写的参数。
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
if [[ $# -gt 1 ]]; then
  die "参数过多，用法：bash deploy/docker-npm-deploy.sh [域名]"
fi

# ---------- 基础检查 ----------
command -v docker >/dev/null 2>&1 || die "未找到 docker，请先安装 Docker。"
docker info >/dev/null 2>&1 || die "无法访问 Docker，请使用 sudo 运行，或把当前用户加入 docker 组后重新登录。"
docker compose version >/dev/null 2>&1 || die "未找到 docker compose 插件，请安装 docker-compose-plugin。"

[[ -f "$COMPOSE_FILE" ]] || die "缺少文件：$COMPOSE_FILE"
[[ -f "$DB_INIT_FILE" ]] || die "缺少数据库初始化文件：$DB_INIT_FILE"

mkdir -p "$UPLOADS_DIR" "$PLUGINS_DIR"

rand_hex() {
  local bytes="${1:-24}"
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex "$bytes"
  else
    head -c "$bytes" /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}

normalize_domain() {
  local d="$1"
  d="${d#http://}"
  d="${d#https://}"
  d="${d%%/*}"
  printf '%s' "$d"
}

validate_domain() {
  local d="$1"
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] \
    || die "域名格式不正确：$d（只填域名，不要带 https:// 或路径）"
}

get_env_value() {
  local key="$1" line value
  [[ -f "$ENV_FILE" ]] || return 0
  line="$(grep -E "^${key}=" "$ENV_FILE" | tail -n 1 || true)"
  [[ -n "$line" ]] || return 0
  value="${line#*=}"
  value="${value#\"}"; value="${value%\"}"
  value="${value#\'}"; value="${value%\'}"
  printf '%s' "$value"
}

set_env_value() {
  local key="$1" value="$2"
  if grep -qE "^${key}=" "$ENV_FILE"; then
    sed -i -E "s|^${key}=.*$|${key}=${value}|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$value" >> "$ENV_FILE"
  fi
}

is_placeholder() {
  case "$1" in
    *change-this*|*change-me*|*please-generate*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- 生成 / 校验 .env ----------
NEW_ENV=0
ADMIN_PASSWORD_GENERATED=0
ADMIN_PASSWORD_TO_SHOW=""

if [[ -f "$ENV_FILE" ]]; then
  log "检测到已存在的 $ENV_FILE，将保留现有配置和数据。"

  existing_domain="$(get_env_value DOMAIN)"
  if [[ -n "${1:-}" ]]; then
    input_domain="$(normalize_domain "$1")"
    validate_domain "$input_domain"
    if [[ "$input_domain" != "$existing_domain" ]]; then
      warn "更新 DOMAIN：$existing_domain -> $input_domain"
      set_env_value DOMAIN "$input_domain"
    fi
  elif [[ -n "${DOMAIN:-}" ]]; then
    input_domain="$(normalize_domain "$DOMAIN")"
    validate_domain "$input_domain"
    if [[ "$input_domain" != "$existing_domain" ]]; then
      warn "更新 DOMAIN：$existing_domain -> $input_domain"
      set_env_value DOMAIN "$input_domain"
    fi
  fi

  DOMAIN="$(get_env_value DOMAIN)"
  [[ -n "$DOMAIN" ]] || die ".env 中缺少 DOMAIN，请补充后重试。"
  validate_domain "$DOMAIN"
  [[ "$DOMAIN" != "kanle.example.com" ]] || die ".env 中 DOMAIN 仍是示例值，请改成你的真实域名。"

  for key in DB_PASSWORD JWT_SECRET REVALIDATE_SECRET; do
    value="$(get_env_value "$key")"
    [[ -n "$value" ]] || die ".env 中缺少 $key，请补充后重试。"
    if is_placeholder "$value"; then
      die ".env 中 $key 仍是示例值，请改成随机字符串（openssl rand -hex 32）后重试。"
    fi
  done

  # 兼容旧版 .env：缺少管理员配置时自动补齐
  ADMIN_USERNAME="$(get_env_value ADMIN_USERNAME)"
  ADMIN_EMAIL="$(get_env_value ADMIN_EMAIL)"
  ADMIN_PASSWORD="$(get_env_value ADMIN_PASSWORD)"
  if [[ -z "$ADMIN_USERNAME" ]]; then set_env_value ADMIN_USERNAME "admin"; ADMIN_USERNAME="admin"; fi
  if [[ -z "$ADMIN_EMAIL" ]]; then set_env_value ADMIN_EMAIL "admin@kanle.net"; ADMIN_EMAIL="admin@kanle.net"; fi
  if [[ -z "$ADMIN_PASSWORD" ]]; then
    ADMIN_PASSWORD="$(rand_hex 10)"
    set_env_value ADMIN_PASSWORD "$ADMIN_PASSWORD"
    ADMIN_PASSWORD_GENERATED=1
    ADMIN_PASSWORD_TO_SHOW="$ADMIN_PASSWORD"
  fi
  if [[ -z "$(get_env_value IMAGE_TAG)" ]]; then
    set_env_value IMAGE_TAG "latest"
  fi
else
  NEW_ENV=1

  if [[ -n "${1:-}" ]]; then
    DOMAIN="$(normalize_domain "$1")"
  elif [[ -n "${DOMAIN:-}" ]]; then
    DOMAIN="$(normalize_domain "$DOMAIN")"
  elif [[ -t 0 ]]; then
    read -r -p "请输入站点域名（例如 kanle.example.com）: " DOMAIN
    DOMAIN="$(normalize_domain "$DOMAIN")"
  else
    die "首次部署需要提供域名：bash deploy/docker-npm-deploy.sh kanle.example.com"
  fi
  validate_domain "$DOMAIN"

  DB_PASSWORD="${DB_PASSWORD:-$(rand_hex 24)}"
  JWT_SECRET="${JWT_SECRET:-$(rand_hex 32)}"
  REVALIDATE_SECRET="${REVALIDATE_SECRET:-kanle-revalidate}"
  ADMIN_USERNAME="${ADMIN_USERNAME:-admin}"
  ADMIN_EMAIL="${ADMIN_EMAIL:-admin@kanle.net}"
  ADMIN_PASSWORD_GENERATED=1
  ADMIN_PASSWORD="${ADMIN_PASSWORD:-$(rand_hex 10)}"
  ADMIN_PASSWORD_TO_SHOW="$ADMIN_PASSWORD"

  for pair in \
    "DB_PASSWORD=$DB_PASSWORD" \
    "REVALIDATE_SECRET=$REVALIDATE_SECRET" \
    "ADMIN_PASSWORD=$ADMIN_PASSWORD"; do
    name="${pair%%=*}"
    value="${pair#*=}"
    [[ "$value" =~ ^[A-Za-z0-9._@-]+$ ]] \
      || die "$name 仅支持字母、数字和 . _ @ -，请避免空格、引号、\$、# 等字符。"
  done

  umask 077
  cat > "$ENV_FILE" <<EOF
DOMAIN=$DOMAIN
DB_PASSWORD=$DB_PASSWORD
JWT_SECRET=$JWT_SECRET
REVALIDATE_SECRET=$REVALIDATE_SECRET
ADMIN_USERNAME=$ADMIN_USERNAME
ADMIN_EMAIL=$ADMIN_EMAIL
ADMIN_PASSWORD=$ADMIN_PASSWORD
IMAGE_TAG=latest
EOF
  umask 022
  chmod 600 "$ENV_FILE"
  log "已生成 $ENV_FILE（已设置权限 600）。"
fi

CURRENT_REVALIDATE_SECRET="$(get_env_value REVALIDATE_SECRET)"
if [[ "$CURRENT_REVALIDATE_SECRET" != "kanle-revalidate" ]]; then
  warn "REVALIDATE_SECRET 不是默认值 kanle-revalidate，请确认 GitHub 仓库 Variable 中的 REVALIDATE_SECRET 与之一致（否则客户端自动刷新会失效）。"
fi

CURRENT_IMAGE_TAG="${IMAGE_TAG:-$(get_env_value IMAGE_TAG)}"
CURRENT_IMAGE_TAG="${CURRENT_IMAGE_TAG:-latest}"

# ---------- 拉取并启动 ----------
compose() {
  docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" "$@"
}

if [[ -n "${GHCR_USERNAME:-}" && -n "${GHCR_TOKEN:-}" ]]; then
  printf '%s' "$GHCR_TOKEN" | docker login ghcr.io -u "$GHCR_USERNAME" --password-stdin >/dev/null
  log "已登录 ghcr.io。"
fi

log "拉取 GHCR 镜像（IMAGE_TAG=${CURRENT_IMAGE_TAG}）..."
if ! compose pull backend frontend; then
  cat >&2 <<EOF

[kanle] 镜像拉取失败。请检查：
  1. GitHub Actions 的 "Build and Publish Docker Images" 工作流是否已成功运行；
  2. GHCR 包是否为公开：GitHub -> Packages -> kanle-backend / kanle-frontend
     -> Package settings -> Change visibility -> Public（公开后服务器无需登录即可拉取）；
  3. 如果保持私有，请带凭据重新运行：
     GHCR_USERNAME=你的GitHub用户名 GHCR_TOKEN=有read:packages权限的PAT bash deploy/docker-npm-deploy.sh

EOF
  exit 1
fi

log "启动容器..."
if ! compose up -d --remove-orphans; then
  die "容器启动失败，请查看上面的日志。"
fi

# ---------- 等待服务就绪 ----------
wait_for_backend() {
  local i
  for i in $(seq 1 90); do
    if compose exec -T backend node -e \
      "fetch('http://127.0.0.1:4000/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" \
      >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

wait_for_frontend() {
  local i
  for i in $(seq 1 60); do
    if compose exec -T frontend node -e \
      "fetch('http://127.0.0.1:3003/').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" \
      >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

log "等待后端启动并完成数据库初始化..."
if ! wait_for_backend; then
  compose ps || true
  compose logs --tail=80 mysql backend || true
  die "后端未能就绪，请根据上面的日志排查。"
fi

log "等待前端启动..."
if ! wait_for_frontend; then
  compose ps || true
  compose logs --tail=80 frontend backend || true
  die "前端未能就绪，请根据上面的日志排查。"
fi

# ---------- 输出结果 ----------
cat <<EOF

============================================================
  kanle 容器已启动
============================================================
  站点地址:   https://${DOMAIN}
  后台地址:   https://${DOMAIN}/admin/login  （需先完成 NPM 反代）
  后台账号:   ${ADMIN_USERNAME}  /  ${ADMIN_EMAIL}
  镜像标签:   ${CURRENT_IMAGE_TAG}
EOF

if [[ "$NEW_ENV" -eq 1 || "$ADMIN_PASSWORD_GENERATED" -eq 1 ]]; then
  cat <<EOF
  后台密码:   ${ADMIN_PASSWORD_TO_SHOW}   （已保存到 $ENV_FILE 的 ADMIN_PASSWORD）
  说明:       该密码仅在首次创建管理员时生效；若数据库已有管理员，
              请使用原密码或下方“重置后台密码”命令。
EOF
else
  cat <<EOF
  后台密码:   见 $ENV_FILE 中的 ADMIN_PASSWORD
EOF
fi

cat <<EOF

---------------- 还需要你手动完成 NPM 反代 ----------------
1) 把 NPM 容器接入本项目网络（只需执行一次）：
   docker network connect kanle-net <NPM容器名>
   查找 NPM 容器名：
   docker ps --format '{{.Names}}\t{{.Image}}' | grep -iE 'nginx-proxy-manager|jc21'

2) 在 NPM 面板：Hosts -> Proxy Hosts -> Add Proxy Host
   Domain Names:        ${DOMAIN}
   Scheme:              http
   Forward Hostname:    frontend
   Forward Port:        3003
   勾选 Websockets Support、Block Common Exploits
   Advanced 中添加一行：
   client_max_body_size 100m;

3) SSL 标签页申请 Let's Encrypt 证书，开启 Force SSL / HTTP/2，保存。

首次登录后台后，到“站点设置 -> 域名”填写：https://${DOMAIN}
----------------------------------------------------------

常用命令：
  查看状态: docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" ps
  查看日志: docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" logs -f backend frontend
  重启服务: docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" restart
  更新部署: git pull && bash deploy/docker-npm-deploy.sh
  固定镜像版本: 编辑 $ENV_FILE 中 IMAGE_TAG=sha-xxxxxxx 后重新运行脚本
  重置后台密码: docker compose -f "$COMPOSE_FILE" --env-file "$ENV_FILE" exec -e ADMIN_EMAIL="$ADMIN_EMAIL" -e ADMIN_PASSWORD='新密码' backend node dist/scripts/reset-password.js

数据库和上传目录：
  MySQL 数据: Docker 卷 kanle_mysql_data
  上传文件:   $UPLOADS_DIR
  音乐插件:   $PLUGINS_DIR

EOF
