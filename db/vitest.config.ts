import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    include: ["test/**/*.test.ts"],
    testTimeout: 30000,
    hookTimeout: 60000,
    env: {
      DATABASE_URL:
        process.env.DATABASE_URL ?? "postgres://localhost:5432/tag_test?sslmode=disable",
    },
  },
});
