import { stringify } from "yaml";
import { createApp } from "./app.js";
import { createOfflineDb } from "./db.js";

const header = "# Generated from services/api by `pnpm openapi:generate`. Do not edit by hand.\n";

/**
 * Renders the API's OpenAPI 3.1 document as YAML, the content of
 * `packages/contract/openapi.yaml`.
 *
 * @returns The OpenAPI document as a YAML string.
 */
export function renderOpenApiYaml(): string {
  const app = createApp({ db: createOfflineDb(), minAppVersion: "0.0.0", devRoutes: true });
  const document = app.getOpenAPI31Document({
    openapi: "3.1.0",
    info: { title: "Tag API", version: "1.0.0" },
  });
  return header + stringify(document, { sortMapEntries: true });
}
