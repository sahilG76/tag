import pg from "pg";
import { deploySeedDecision, requireDatabaseUrl } from "./env.js";
import { seed } from "./seed.js";

if (process.argv.includes("--on-deploy")) {
  const decision = deploySeedDecision(process.env);
  if (!decision.seed) {
    console.log(`seed: skipped, ${decision.reason}`);
    process.exit(0);
  }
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
