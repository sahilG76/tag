import { S3ServiceException } from "@aws-sdk/client-s3";
import { describe, expect, it } from "vitest";
import {
  isMissingObjectError,
  loadBucketConfig,
  PHOTO_CACHE_CONTROL,
  S3PhotoStore,
} from "../src/photos.js";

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

function s3Error(name: string, httpStatusCode: number) {
  return new S3ServiceException({ name, $fault: "client", $metadata: { httpStatusCode } });
}

describe("isMissingObjectError", () => {
  it.each([
    ["NotFound", 404],
    ["NoSuchKey", 404],
    ["Forbidden", 403],
    ["AccessDenied", 403],
    ["NoSuchKey", 400],
  ])("treats %s (%i) as missing", (name, status) => {
    expect(isMissingObjectError(s3Error(name, status))).toBe(true);
  });

  it.each([
    ["InternalError", 500],
    ["SlowDown", 503],
  ])("rethrows %s (%i)", (name, status) => {
    expect(isMissingObjectError(s3Error(name, status))).toBe(false);
  });

  it("rethrows errors that aren't from S3", () => {
    expect(isMissingObjectError(new Error("socket hang up"))).toBe(false);
  });
});
