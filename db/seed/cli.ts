import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import pg from "pg";
import { downloadCatalogCopy } from "./catalog.js";
import { catalogCopySettings, deploySeedDecision, requireDatabaseUrl } from "./env.js";
import { seed } from "./seed.js";

const localSettings = join(homedir(), ".config/tag/catalog-copy.env");

if (process.argv.includes("--on-deploy") || process.env.RAILWAY_ENVIRONMENT_ID) {
  const decision = deploySeedDecision(process.env);
  if (!decision.seed) {
    console.log(`seed: skipped, ${decision.reason}`);
    process.exit(0);
  }
} else if (existsSync(localSettings)) {
  process.loadEnvFile(localSettings);
}

async function latestCopy(): Promise<Buffer | null> {
  const found = catalogCopySettings(process.env);
  if ("missing" in found) {
    console.log(`seed: no catalog copy, missing ${found.missing.join(", ")}`);
    return null;
  }
  try {
    const copy = await downloadCatalogCopy(found.settings);
    if (!copy) console.log("seed: no catalog copy has been saved yet");
    return copy;
  } catch (error) {
    console.error(`seed: the catalog copy didn't download: ${error}`);
    return null;
  }
}

const target = new pg.Client({ connectionString: requireDatabaseUrl(process.env) });
await target.connect();
try {
  const started = performance.now();
  const report = await seed(target, await latestCopy());
  if (report.copyError) console.error(`seed: the catalog copy didn't load: ${report.copyError}`);
  if (!report.people) console.log("seed: people have signed in, so no fixture people were added");
  console.log(`seed: catalog ${report.catalog}`);
  console.log(`seed: row counts ${JSON.stringify(report.counts)}`);
  console.log(`seed: took ${((performance.now() - started) / 1000).toFixed(1)} s`);
} finally {
  await target.end();
}
