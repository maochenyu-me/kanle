/**
 * S3 兼容对象存储服务
 * 支持 AWS S3、Cloudflare R2、MinIO、Backblaze B2 等 S3 协议服务。
 * 使用 @aws-sdk/client-s3 进行上传/删除操作。
 */
import {
  S3Client,
  PutObjectCommand,
  DeleteObjectCommand,
} from "@aws-sdk/client-s3";
import { SiteSetting } from "../models";

export interface S3Config {
  enabled: boolean;
  /** 自定义 S3 API 地址；留空使用 AWS S3 默认地址。如 Cloudflare R2 / MinIO */
  endpoint: string;
  region: string;
  bucket: string;
  accessKeyId: string;
  secretAccessKey: string;
  /** 公开访问域名（如 CDN 域名、R2 公共域名、自定义域名），用于拼接返回的 URL */
  domain: string;
  /** 对象 key 前缀，可留空 */
  path: string;
  /** MinIO 等需要路径风格的兼容服务设为 true */
  forcePathStyle: boolean;
}

const EMPTY_CONFIG: S3Config = {
  enabled: false,
  endpoint: "",
  region: "us-east-1",
  bucket: "",
  accessKeyId: "",
  secretAccessKey: "",
  domain: "",
  path: "",
  forcePathStyle: false,
};

/** 从数据库读取 S3 配置 */
export async function getS3Config(): Promise<S3Config> {
  const setting = await SiteSetting.findByPk(1);
  if (!setting) return { ...EMPTY_CONFIG };
  return {
    enabled: !!setting.s3Enabled,
    endpoint: (setting.s3Endpoint || "").trim().replace(/\/+$/, ""),
    region: (setting.s3Region || "us-east-1").trim() || "us-east-1",
    bucket: (setting.s3Bucket || "").trim(),
    accessKeyId: (setting.s3AccessKeyId || "").trim(),
    secretAccessKey: (setting.s3SecretAccessKey || "").trim(),
    domain: (setting.s3Domain || "").trim().replace(/\/+$/, ""),
    path: (setting.s3Path || "").trim().replace(/^\/+|\/+$/g, ""),
    forcePathStyle: !!setting.s3ForcePathStyle,
  };
}

/** 判断 S3 是否已正确配置 */
export async function isS3Ready(): Promise<boolean> {
  const cfg = await getS3Config();
  return (
    cfg.enabled &&
    !!cfg.bucket &&
    !!cfg.accessKeyId &&
    !!cfg.secretAccessKey &&
    !!cfg.domain
  );
}

let cachedClient: S3Client | null = null;
let cachedClientKey = "";

/** 按配置缓存 S3Client；配置变更时自动重建 */
function getS3Client(cfg: S3Config): S3Client {
  const cacheKey = [
    cfg.endpoint,
    cfg.region,
    cfg.accessKeyId,
    cfg.secretAccessKey,
    cfg.forcePathStyle ? "path" : "virtual",
  ].join("|");

  if (cachedClient && cachedClientKey === cacheKey) {
    return cachedClient;
  }

  if (cachedClient) {
    cachedClient.destroy();
  }

  cachedClient = new S3Client({
    region: cfg.region || "us-east-1",
    endpoint: cfg.endpoint || undefined,
    forcePathStyle: cfg.forcePathStyle,
    credentials: {
      accessKeyId: cfg.accessKeyId,
      secretAccessKey: cfg.secretAccessKey,
    },
    // 新版 AWS SDK 默认附带 CRC32 校验头，部分 S3 兼容服务不支持。
    // 仅在服务端要求时计算/校验，兼容 MinIO、R2、Backblaze B2 等。
    requestChecksumCalculation: "WHEN_REQUIRED",
    responseChecksumValidation: "WHEN_REQUIRED",
  });
  cachedClientKey = cacheKey;
  return cachedClient;
}

/** 拼接对象 key（包含配置的 path 前缀） */
export function buildS3Key(pathPrefix: string, remotePath: string): string {
  const cleanPrefix = pathPrefix.replace(/^\/+|\/+$/g, "");
  const cleanPath = remotePath.replace(/^\/+/, "");
  return cleanPrefix ? `${cleanPrefix}/${cleanPath}` : cleanPath;
}

/** 构建文件的访问 URL（公开域名 + path 前缀 + 文件路径） */
export function buildS3AccessUrl(
  domain: string,
  pathPrefix: string,
  remotePath: string
): string {
  const cleanDomain = domain.replace(/\/+$/, "");
  return `${cleanDomain}/${buildS3Key(pathPrefix, remotePath)}`;
}

/**
 * 上传文件到 S3 兼容存储
 * @param buffer 文件内容
 * @param remotePath 相对路径（不含 path 前缀，如 2026/12/xxx.jpg）
 * @param mimeType 文件 MIME 类型
 * @returns 公开访问 URL
 */
export async function uploadToS3(
  buffer: Buffer,
  remotePath: string,
  mimeType: string
): Promise<string> {
  const cfg = await getS3Config();
  if (!cfg.enabled) {
    throw new Error("S3 存储未启用");
  }
  if (!cfg.bucket || !cfg.accessKeyId || !cfg.secretAccessKey || !cfg.domain) {
    throw new Error("S3 配置不完整（需要 bucket、AccessKey、SecretKey、访问域名）");
  }

  const client = getS3Client(cfg);
  const key = buildS3Key(cfg.path, remotePath);

  try {
    await client.send(
      new PutObjectCommand({
        Bucket: cfg.bucket,
        Key: key,
        Body: buffer,
        ContentLength: buffer.length,
        ContentType: mimeType || "application/octet-stream",
      })
    );
    return `${cfg.domain}/${key}`;
  } catch (err: any) {
    const msg = err?.message || err?.Code || "未知错误";
    throw new Error(`S3 上传失败: ${msg}`);
  }
}

/**
 * 从 S3 删除文件
 * @param remotePath 相对路径（不含 path 前缀）
 */
export async function deleteFromS3(remotePath: string): Promise<boolean> {
  const cfg = await getS3Config();
  if (!cfg.enabled || !cfg.bucket || !cfg.accessKeyId || !cfg.secretAccessKey) {
    return false;
  }

  try {
    const client = getS3Client(cfg);
    await client.send(
      new DeleteObjectCommand({
        Bucket: cfg.bucket,
        Key: buildS3Key(cfg.path, remotePath),
      })
    );
    return true;
  } catch {
    return false;
  }
}

/**
 * 从 S3 访问 URL 中提取相对路径（不含 path 前缀），用于删除。
 */
export function extractS3RemotePath(
  url: string,
  domain: string,
  pathPrefix: string
): string {
  const cleanDomain = domain.replace(/\/+$/, "");
  const cleanPath = pathPrefix.replace(/^\/+|\/+$/g, "");
  const prefix = cleanPath ? `${cleanDomain}/${cleanPath}/` : `${cleanDomain}/`;
  if (url.startsWith(prefix)) {
    return url.slice(prefix.length);
  }
  try {
    const u = new URL(url);
    let pathname = u.pathname.replace(/^\/+/, "");
    if (cleanPath && pathname.startsWith(`${cleanPath}/`)) {
      pathname = pathname.slice(cleanPath.length + 1);
    }
    return pathname;
  } catch {
    return "";
  }
}

/**
 * 测试 S3 连接：上传测试文件后立即删除。
 */
export async function testS3Connection(): Promise<{ url: string }> {
  const ready = await isS3Ready();
  if (!ready) {
    throw new Error(
      "S3 未启用或配置不完整（需要启用 + Bucket + AccessKey + SecretKey + 访问域名）"
    );
  }

  const remotePath = `test/conn-${Date.now()}.txt`;
  const url = await uploadToS3(
    Buffer.from("s3-connection-test"),
    remotePath,
    "text/plain"
  );
  try {
    await deleteFromS3(remotePath);
  } catch {
    // 测试文件清理失败不阻塞连接测试
  }
  return { url };
}
