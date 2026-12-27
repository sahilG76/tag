import { readFile } from "node:fs/promises";
import { promisify } from "node:util";
import { gunzip } from "node:zlib";
import { GetObjectCommand, NoSuchKey, S3Client } from "@aws-sdk/client-s3";
import type pg from "pg";
import type { CatalogCopySettings } from "./env.js";

const fileKey = "latest.json.gz";

/** The load itself, shared with the pipeline's daily `load_catalog_copy` job. */
const loadSql = new URL(
  "../../services/pipeline/src/tag_pipeline/load_catalog_copy.sql",
  import.meta.url,
);

/**
 * Downloads the catalog copy production saves every night.
 *
 * @param settings - The `catalog-copy` bucket and its read-only key.
 * @returns The gzipped file, or `null` when none has been saved yet.
 */
export async function downloadCatalogCopy(settings: CatalogCopySettings): Promise<Buffer | null> {
  const client = new S3Client({
    endpoint: settings.endpoint,
    region: settings.region,
    credentials: {
      accessKeyId: settings.accessKeyId,
      secretAccessKey: settings.secretAccessKey,
    },
    forcePathStyle: false,
    requestChecksumCalculation: "WHEN_REQUIRED",
    responseChecksumValidation: "WHEN_REQUIRED",
  });
  try {
    const file = await client.send(
      new GetObjectCommand({ Bucket: settings.bucket, Key: fileKey }),
      { abortSignal: AbortSignal.timeout(60_000) },
    );
    return file.Body ? Buffer.from(await file.Body.transformToByteArray()) : null;
  } catch (error) {
    if (error instanceof NoSuchKey) return null;
    throw error;
  } finally {
    client.destroy();
  }
}

/**
 * Loads a catalog copy. Products are updated in place by id, so Tags and boards keep pointing at them, and no
 * user table is written. A product gone from the copy is deleted, or only unlisted when someone tagged it.
 * Columns that exist on only one side are skipped. The caller owns the transaction.
 *
 * @param target - A connection to the database to load into.
 * @param copy - The gzipped file.
 * @throws Error when the database has import history, as production does, or the copy can't be loaded.
 */
export async function loadCatalogCopy(target: pg.ClientBase, copy: Buffer): Promise<void> {
  const text = (await promisify(gunzip)(copy)).toString("utf8");
  await target.query(
    "create temporary table catalog_copy_lines (line json not null) on commit drop",
  );
  for (const line of text.split("\n"))
    if (line) await target.query("insert into catalog_copy_lines (line) values ($1)", [line]);
  await target.query(await readFile(loadSql, "utf8"));
}
