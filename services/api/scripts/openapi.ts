import { readFile, writeFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { renderOpenApiYaml } from "../src/openapi.js";

const specPath = fileURLToPath(new URL("../../../packages/contract/openapi.yaml", import.meta.url));
const check = process.argv.includes("--check");
const generated = renderOpenApiYaml();

if (check) {
  const committed = await readFile(specPath, "utf8").catch(() => "");
  if (committed !== generated) {
    console.error(
      "packages/contract/openapi.yaml is out of date. Run `pnpm openapi:generate` and commit the result.",
    );
    process.exit(1);
  }
  console.log("packages/contract/openapi.yaml is up to date.");
} else {
  await writeFile(specPath, generated);
  console.log(`Wrote ${specPath}`);
}
