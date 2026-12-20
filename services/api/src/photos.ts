import {
  DeleteObjectCommand,
  HeadObjectCommand,
  ListObjectsV2Command,
  PutObjectCommand,
  S3Client,
  S3ServiceException,
} from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";
import { z } from "zod";

/** Cache lifetime stored with every profile photo. Keys never change, so it is a year and immutable. */
export const PHOTO_CACHE_CONTROL = "public, max-age=31536000, immutable";

/** The upload a client makes straight to the bucket. */
export interface PresignedUpload {
  url: string;
  /** Headers the client must send exactly as given, because they are signed. */
  headers: Record<string, string>;
}

/** Where profile photos are stored: the `images` bucket. */
export interface PhotoStore {
  /**
   * Signs a `PUT` of one object.
   *
   * @param key - The object key.
   * @param contentType - The image's MIME type, signed so the client can't change it.
   * @param contentLength - The exact size in bytes, signed so the client can't upload more.
   * @param expiresInSeconds - How long the URL works.
   * @returns The URL and the headers to send with it.
   */
  presignUpload(
    key: string,
    contentType: string,
    contentLength: number,
    expiresInSeconds: number,
  ): Promise<PresignedUpload>;
  /**
   * Whether an object is stored under a key.
   *
   * @param key - The object key.
   * @returns True when the object exists.
   */
  exists(key: string): Promise<boolean>;
  /**
   * Deletes every object whose key starts with a prefix, such as all of one user's photos.
   *
   * @param prefix - The key prefix, ending in `/`.
   * @returns How many objects were deleted.
   */
  deletePrefix(prefix: string): Promise<number>;
}

const optional = z.preprocess((value) => (value === "" ? undefined : value), z.string().optional());

const bucketEnvSchema = z.object({
  IMAGES_BUCKET: optional,
  IMAGES_ENDPOINT: optional,
  IMAGES_REGION: optional,
  IMAGES_ACCESS_KEY_ID: optional,
  IMAGES_SECRET_ACCESS_KEY: optional,
});

/** Credentials for the `images` bucket, from the variables Railway provides for it. */
export interface BucketConfig {
  bucket: string;
  endpoint: string;
  region: string;
  accessKeyId: string;
  secretAccessKey: string;
}

/**
 * Reads the `images` bucket settings from `IMAGES_*` variables. Empty values count as unset.
 *
 * @param source - The raw environment, usually `process.env`.
 * @returns The settings, or null unless all five variables are set.
 */
export function loadBucketConfig(source: NodeJS.ProcessEnv): BucketConfig | null {
  const env = bucketEnvSchema.parse(source);
  if (
    !env.IMAGES_BUCKET ||
    !env.IMAGES_ENDPOINT ||
    !env.IMAGES_REGION ||
    !env.IMAGES_ACCESS_KEY_ID ||
    !env.IMAGES_SECRET_ACCESS_KEY
  ) {
    return null;
  }
  return {
    bucket: env.IMAGES_BUCKET,
    endpoint: env.IMAGES_ENDPOINT,
    region: env.IMAGES_REGION,
    accessKeyId: env.IMAGES_ACCESS_KEY_ID,
    secretAccessKey: env.IMAGES_SECRET_ACCESS_KEY,
  };
}

/** A {@link PhotoStore} on an S3-compatible bucket, such as Railway Object Storage. */
export class S3PhotoStore implements PhotoStore {
  readonly #bucket: string;
  readonly #client: S3Client;

  /**
   * @param config - The bucket and its credentials.
   */
  constructor(config: BucketConfig) {
    this.#bucket = config.bucket;
    this.#client = new S3Client({
      endpoint: config.endpoint,
      region: config.region,
      credentials: { accessKeyId: config.accessKeyId, secretAccessKey: config.secretAccessKey },
      forcePathStyle: false,
      requestChecksumCalculation: "WHEN_REQUIRED",
      responseChecksumValidation: "WHEN_REQUIRED",
    });
  }

  async presignUpload(
    key: string,
    contentType: string,
    contentLength: number,
    expiresInSeconds: number,
  ): Promise<PresignedUpload> {
    const command = new PutObjectCommand({
      Bucket: this.#bucket,
      Key: key,
      ContentType: contentType,
      ContentLength: contentLength,
      CacheControl: PHOTO_CACHE_CONTROL,
    });
    const url = await getSignedUrl(this.#client, command, {
      expiresIn: expiresInSeconds,
      signableHeaders: new Set(["content-type", "content-length", "cache-control"]),
    });
    return {
      url,
      headers: {
        "Content-Type": contentType,
        "Content-Length": String(contentLength),
        "Cache-Control": PHOTO_CACHE_CONTROL,
      },
    };
  }

  async exists(key: string): Promise<boolean> {
    try {
      await this.#client.send(new HeadObjectCommand({ Bucket: this.#bucket, Key: key }));
      return true;
    } catch (error) {
      if (isMissingObjectError(error)) return false;
      throw error;
    }
  }

  async deletePrefix(prefix: string): Promise<number> {
    let deleted = 0;
    let continuationToken: string | undefined;
    do {
      const page = await this.#client.send(
        new ListObjectsV2Command({
          Bucket: this.#bucket,
          Prefix: prefix,
          ContinuationToken: continuationToken,
        }),
      );
      for (const { Key } of page.Contents ?? []) {
        if (!Key) continue;
        await this.#client.send(new DeleteObjectCommand({ Bucket: this.#bucket, Key }));
        deleted += 1;
      }
      continuationToken = page.IsTruncated ? page.NextContinuationToken : undefined;
    } while (continuationToken);
    return deleted;
  }
}

const MISSING_OBJECT_NAMES = new Set(["NotFound", "NoSuchKey"]);
const MISSING_OBJECT_STATUSES = new Set([403, 404]);

/**
 * Whether a bucket error means there is no object to read. S3 answers a `HEAD` of a missing key
 * with `404 NotFound`, or `403` when the key may not list the bucket; some servers say `NoSuchKey`.
 *
 * @param error - What the S3 client threw.
 * @returns True when the object should be treated as missing.
 */
export function isMissingObjectError(error: unknown): boolean {
  if (!(error instanceof S3ServiceException)) return false;
  return (
    MISSING_OBJECT_NAMES.has(error.name) ||
    MISSING_OBJECT_STATUSES.has(error.$metadata.httpStatusCode ?? 0)
  );
}
