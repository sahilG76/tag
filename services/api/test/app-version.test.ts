import { afterAll, describe, expect, it } from "vitest";
import { createApp } from "../src/app.js";
import { APP_VERSION_HEADER } from "../src/middleware/app-version.js";
import { testDb } from "./db.js";

describe("X-App-Version middleware", () => {
  const db = testDb();
  const app = createApp({ db, minAppVersion: "1.2.0", devRoutes: false });
  const health = (version?: string) =>
    app.request("/v1/health", {
      headers: version === undefined ? {} : { [APP_VERSION_HEADER]: version },
    });

  afterAll(async () => {
    await db.destroy();
  });

  it("answers 426 with the minimum version below it", async () => {
    const res = await health("1.1.9");

    expect(res.status).toBe(426);
    expect(await res.json()).toEqual({ error: "upgrade_required", minVersion: "1.2.0" });
  });

  it("treats a two-part version like the iOS bundle version", async () => {
    expect((await health("1.1")).status).toBe(426);
    expect((await health("1.2")).status).toBe(200);
  });

  it.each(["1.2.0", "1.10.0", "2.0.0"])("lets %s through", async (version) => {
    expect((await health(version)).status).toBe(200);
  });

  it("lets requests without the header through", async () => {
    expect((await health()).status).toBe(200);
  });

  it.each(["banana", "42", "build-7", "iOS 17.4", "1.2.3.4", "v1.2.0", "1.2.0-beta"])(
    "answers 400 to the malformed header %s",
    async (version) => {
      const res = await health(version);

      expect(res.status).toBe(400);
      expect(await res.json()).toEqual({ error: "invalid_app_version" });
    },
  );

  it("refuses to start with an invalid minimum", () => {
    expect(() => createApp({ db, minAppVersion: "latest", devRoutes: false })).toThrow(
      /MIN_APP_VERSION/,
    );
  });
});
