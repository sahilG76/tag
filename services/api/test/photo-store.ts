import type { PhotoStore, PresignedUpload } from "../src/photos.js";

/** A {@link PhotoStore} in memory: `stored` holds the keys of uploaded objects. */
export class FakePhotoStore implements PhotoStore {
  readonly stored = new Set<string>();
  readonly presigned: { key: string; contentType: string; contentLength: number }[] = [];
  /** When set, `deletePrefix` throws it. */
  deleteError: Error | undefined;

  async presignUpload(
    key: string,
    contentType: string,
    contentLength: number,
  ): Promise<PresignedUpload> {
    this.presigned.push({ key, contentType, contentLength });
    return {
      url: `https://bucket.test/${key}?X-Amz-Signature=fake`,
      headers: { "Content-Type": contentType, "Content-Length": String(contentLength) },
    };
  }

  async exists(key: string): Promise<boolean> {
    return this.stored.has(key);
  }

  async deletePrefix(prefix: string): Promise<number> {
    if (this.deleteError) throw this.deleteError;
    const keys = [...this.stored].filter((key) => key.startsWith(prefix));
    for (const key of keys) this.stored.delete(key);
    return keys.length;
  }
}
