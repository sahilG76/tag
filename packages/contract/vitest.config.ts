import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    include: ["test/**/*.test.ts"],
    env: {
      API_URL: process.env.API_URL ?? "http://localhost:3000",
    },
  },
});
