import { afterAll, beforeAll, describe, expect, it, vi } from "vitest";
import { mockProviders, type ProviderMock, testApp } from "./auth.js";
import { testDb } from "./db.js";

const sourceId = "01900000-0000-7000-8000-0000000fe101";
const productId = "01900000-0000-7000-8000-0000000fe001";
const unlistedId = "01900000-0000-7000-8000-0000000fe002";
const httpId = "01900000-0000-7000-8000-0000000fe003";
const scriptId = "01900000-0000-7000-8000-0000000fe004";
const missingId = "01900000-0000-7000-8000-0000000fefff";
const productIds = [productId, unlistedId, httpId, scriptId, missingId];

describe("GET /v1/out/{productId}", () => {
  const db = testDb();
  let mock: ProviderMock;
  let app: ReturnType<typeof testApp>["app"];
  const emails: string[] = [];

  const clicksFor = (id: string) =>
    db
      .selectFrom("clicks")
      .select(["user_id", "surface"])
      .where("product_id", "=", id)
      .orderBy("at")
      .execute();

  beforeAll(async () => {
    mock = await mockProviders();
    app = testApp(db, mock).app;
    await db
      .insertInto("sources")
      .values({ id: sourceId, kind: "shopify", name: "Out Test", domain: "out.example" })
      .execute();
    const product = (id: string, url: string, listed = true) => ({
      id,
      source_id: sourceId,
      external_id: id,
      title: "Waxed Tote",
      store_name: "Out Test",
      url,
      currency: "USD",
      listed,
    });
    await db
      .insertInto("products")
      .values([
        product(productId, "https://out.example/products/tote?variant=1"),
        product(unlistedId, "https://out.example/products/old", false),
        product(httpId, "http://out.example/products/plain"),
        product(scriptId, "javascript:alert(1)"),
      ])
      .execute();
  });

  afterAll(async () => {
    await db.deleteFrom("clicks").where("product_id", "in", productIds).execute();
    await db.deleteFrom("products").where("source_id", "=", sourceId).execute();
    await db.deleteFrom("sources").where("id", "=", sourceId).execute();
    if (emails.length > 0) await db.deleteFrom("user").where("email", "in", emails).execute();
    mock.restore();
    await db.destroy();
  });

  it("redirects to the store URL and logs a signed-out click with its surface", async () => {
    const res = await app.request(`/v1/out/${productId}?s=detail`);

    expect(res.status).toBe(302);
    expect(res.headers.get("location")).toBe("https://out.example/products/tote?variant=1");
    expect(await clicksFor(productId)).toEqual([{ user_id: null, surface: "detail" }]);
  });

  it("logs the signed-in user from a bearer token", async () => {
    const email = "out.click@privaterelay.appleid.com";
    emails.push(email);
    const signIn = await app.request("/api/auth/sign-in/social", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        provider: "apple",
        idToken: { token: await mock.appleIdToken({ email }) },
      }),
    });
    const bearer = signIn.headers.get("set-auth-token");
    const user = await db
      .selectFrom("user")
      .select("id")
      .where("email", "=", email)
      .executeTakeFirstOrThrow();

    const res = await app.request(`/v1/out/${unlistedId}?s=explore`, {
      headers: { authorization: `Bearer ${bearer}` },
    });

    expect(res.status).toBe(302);
    expect(res.headers.get("location")).toBe("https://out.example/products/old");
    expect(await clicksFor(unlistedId)).toEqual([{ user_id: user.id, surface: "explore" }]);
  });

  it.each([
    ["a missing surface", ""],
    ["an unrecognized surface", "?s=homepage"],
  ])("logs %s as unknown", async (_, query) => {
    await db.deleteFrom("clicks").where("product_id", "=", productId).execute();

    const res = await app.request(`/v1/out/${productId}${query}`);

    expect(res.status).toBe(302);
    expect(await clicksFor(productId)).toEqual([{ user_id: null, surface: "unknown" }]);
  });

  it("logs a signed-out click for an invalid bearer token", async () => {
    await db.deleteFrom("clicks").where("product_id", "=", productId).execute();

    const res = await app.request(`/v1/out/${productId}?s=feed`, {
      headers: { authorization: "Bearer not-a-token" },
    });

    expect(res.status).toBe(302);
    expect(await clicksFor(productId)).toEqual([{ user_id: null, surface: "feed" }]);
  });

  it("still redirects when logging the click fails", async () => {
    await db.deleteFrom("clicks").where("product_id", "=", productId).execute();
    const failure = Object.assign(new Error("connection lost"), { code: "57P01" });
    const insertInto = vi.spyOn(db, "insertInto").mockImplementationOnce(() => {
      throw failure;
    });
    const consoleError = vi.spyOn(console, "error").mockImplementation(() => {});

    const res = await app.request(`/v1/out/${productId}?s=search`);

    expect(res.status).toBe(302);
    expect(res.headers.get("location")).toBe("https://out.example/products/tote?variant=1");
    expect(consoleError).toHaveBeenCalledWith("out click not logged", {
      productId,
      surface: "search",
      name: "Error",
      code: "57P01",
    });
    insertInto.mockRestore();
    consoleError.mockRestore();
    expect(await clicksFor(productId)).toEqual([]);
  });

  it.each([
    ["an unknown id", missingId],
    ["a stored http URL", httpId],
    ["a stored non-web URL", scriptId],
  ])("answers 404 without logging for %s", async (_, id) => {
    const res = await app.request(`/v1/out/${id}?s=detail`);

    expect(res.status).toBe(404);
    expect(res.headers.get("location")).toBeNull();
    expect(await res.json()).toEqual({ error: "not_found" });
    expect(await clicksFor(id)).toEqual([]);
  });

  it("answers 400 for an id that is not a UUID", async () => {
    const res = await app.request("/v1/out/not-a-uuid");

    expect(res.status).toBe(400);
    expect(await res.json()).toMatchObject({ error: "invalid_request" });
  });
});
