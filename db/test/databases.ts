import { execFile } from "node:child_process";
import { randomBytes } from "node:crypto";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import pg from "pg";
import { requireDatabaseUrl } from "../seed/env.js";

const run = promisify(execFile);
const packageDir = fileURLToPath(new URL("..", import.meta.url));

export interface ScratchDatabase {
  url: string;
  client: pg.Client;
  drop: () => Promise<void>;
}

async function admin<T>(work: (client: pg.Client) => Promise<T>): Promise<T> {
  const client = new pg.Client({ connectionString: requireDatabaseUrl(process.env) });
  await client.connect();
  try {
    return await work(client);
  } finally {
    await client.end();
  }
}

export async function migratedDatabase(): Promise<ScratchDatabase> {
  const name = `tag_scratch_${randomBytes(6).toString("hex")}`;
  await admin((client) => client.query(`create database ${name}`));
  const url = new URL(requireDatabaseUrl(process.env));
  url.pathname = `/${name}`;
  await run("pnpm", ["run", "--silent", "migrate"], {
    cwd: packageDir,
    env: { ...process.env, DATABASE_URL: url.toString() },
  });
  const client = new pg.Client({ connectionString: url.toString() });
  await client.connect();
  return {
    url: url.toString(),
    client,
    drop: async () => {
      await client.end();
      await admin((adminClient) => adminClient.query(`drop database ${name} with (force)`));
    },
  };
}

export async function count(client: pg.Client, table: string): Promise<number> {
  const result = await client.query<{ count: number }>(
    `select count(*)::int as count from ${client.escapeIdentifier(table)}`,
  );
  return result.rows[0]?.count ?? 0;
}
