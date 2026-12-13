import { z } from "@hono/zod-openapi";
import { sql } from "kysely";
import type { Db } from "../db.js";
import { createRouter, defineRoute } from "./define-route.js";

const HealthSchema = z
  .object({
    status: z.enum(["ok", "degraded"]).openapi({ description: "Overall API health." }),
    db: z.enum(["ok", "error"]).openapi({ description: "Whether Postgres answered a query." }),
  })
  .openapi("Health");

const healthRoute = defineRoute({
  method: "get",
  path: "/health",
  operationId: "getHealth",
  tags: ["health"],
  summary: "Report API and database health",
  responses: {
    200: {
      description: "The API and its database are up.",
      content: { "application/json": { schema: HealthSchema } },
    },
    503: {
      description: "The API is up but its database is not answering.",
      content: { "application/json": { schema: HealthSchema } },
    },
  },
});

/**
 * Routes for `GET /v1/health`.
 *
 * @param db - The database to probe with `SELECT 1`.
 * @returns A router to mount under `/v1`.
 */
export function healthRoutes(db: Db) {
  return createRouter().openapi(healthRoute, async (c) => {
    try {
      await sql`select 1`.execute(db);
      return c.json({ status: "ok" as const, db: "ok" as const }, 200);
    } catch (error) {
      console.error("health check database error", error);
      return c.json({ status: "degraded" as const, db: "error" as const }, 503);
    }
  });
}
