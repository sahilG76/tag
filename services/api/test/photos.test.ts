import { describe, expect, it } from "vitest";
import { loadBucketConfig, PHOTO_CACHE_CONTROL, S3PhotoStore } from "../src/photos.js";

const env = {
  IMAGES_BUCKET: "images-test",
  IMAGES_ENDPOINT: "https://storage.example.test",
  IMAGES_REGION: "auto",
  IMAGES_ACCESS_KEY_ID: "test-access-key",
  IMAGES_SECRET_ACCESS_KEY: "test-secret-key",
};

describe("loadBucketConfig", () => {
  it("reads all five variables", () => {
    expect(loadBucketConfig(env)).toEqual({
      bucket: "images-test",
      endpoint: "https://storage.example.test",
      region: "auto",
      accessKeyId: "test-access-key",
      secretAccessKey: "test-secret-key",
    });
  });

  it.each(Object.keys(env))("is null without %s", (name) => {
    expect(loadBucketConfig({ ...env, [name]: "" })).toBeNull();
  });
});

describe("S3PhotoStore.presignUpload", () => {
  it("signs a virtual-hosted PUT that pins the type, size and cache lifetime", async () => {
    const config = loadBucketConfig(env);
    if (!config) throw new Error("bucket config missing");
    const store = new S3PhotoStore(config);

    const upload = await store.presignUpload("u/user-1/abc.jpg", "image/jpeg", 4096, 600);

    const url = new URL(upload.url);
    expect(url.host).toBe("images-test.storage.example.test");
    expect(url.pathname).toBe("/u/user-1/abc.jpg");
    expect(url.searchParams.get("X-Amz-Expires")).toBe("600");
    expect(url.searchParams.get("X-Amz-SignedHeaders")?.split(";").sort()).toEqual([
      "cache-control",
      "content-length",
      "content-type",
      "host",
    ]);
    expect(url.searchParams.get("X-Amz-Credential")).toMatch(/^test-access-key\//);
    expect(upload.headers).toEqual({
      "Content-Type": "image/jpeg",
      "Content-Length": "4096",
      "Cache-Control": PHOTO_CACHE_CONTROL,
    });
  });
});
