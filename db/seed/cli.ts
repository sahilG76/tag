import pg from "pg";
import { isPrEnvironment, requireDatabaseUrl } from "./env.js";
import { seed } from "./seed.js";

const environment = process.env.RAILWAY_ENVIRONMENT_NAME;

if (process.argv.includes("--only-pr-environment") && !isPrEnvironment(environment)) {
  console.log(`seed: skipped, ${environment ?? "this environment"} is not a PR environment`);
  process.exit(0);
}

const databaseUrl = requireDatabaseUrl(process.env);
const catalogSourceUrl = process.env.CATALOG_SOURCE_URL || undefined;
if (catalogSourceUrl === databaseUrl) {
  throw new Error("CATALOG_SOURCE_URL must not be the database being seeded");
}

const target = new pg.Client({ connectionString: databaseUrl });
const source = catalogSourceUrl ? new pg.Client({ connectionString: catalogSourceUrl }) : undefined;
await target.connect();
await source?.connect();
try {
  if (!source) console.log("seed: CATALOG_SOURCE_URL is not set, so no catalog is copied");
  const report = await seed(target, source);
  console.log(`seed: catalog ${report.catalog}`);
  if (report.copied) console.log(`seed: copied ${JSON.stringify(report.copied)}`);
  console.log(`seed: row counts ${JSON.stringify(report.counts)}`);
} finally {
  await source?.end();
  await target.end();
}
