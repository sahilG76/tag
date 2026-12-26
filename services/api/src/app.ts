import { OpenAPIHono } from "@hono/zod-openapi";
import { cors } from "hono/cors";
import { type AppleConfig, AUTH_BASE_PATH, type Auth } from "./auth/auth.js";
import type { Db } from "./db.js";
import { appVersion } from "./middleware/app-version.js";
import type { PhotoStore } from "./photos.js";
import type { RefreshProduct } from "./product-refresh.js";
import { FixedWindowLimiter } from "./rate-limit.js";
import { boardRoutes } from "./routes/boards.js";
import { BEARER_AUTH } from "./routes/define-route.js";
import { devProductRoutes } from "./routes/dev-products.js";
import { exploreRoutes } from "./routes/explore.js";
import { feedRoutes } from "./routes/feed.js";
import { friendRequestRoutes } from "./routes/friend-requests.js";
import { friendRoutes } from "./routes/friends.js";
import { healthRoutes } from "./routes/health.js";
import { inviteRoutes } from "./routes/invites.js";
import { meRoutes } from "./routes/me.js";
import { outRoutes } from "./routes/out.js";
import { productRoutes } from "./routes/products.js";
import { profileSearchRoutes } from "./routes/profile-search.js";
import { searchRoutes } from "./routes/search.js";
import { tagRoutes } from "./routes/tags.js";
import { tasteRoutes } from "./routes/taste.js";
import { userProfileRoutes } from "./routes/user-profile.js";
import { userSearchRoutes } from "./routes/user-search.js";
import { usernameRoutes } from "./routes/usernames.js";
import { CatalogWords, loadWordList } from "./spelling.js";

const USERNAME_CHECKS_PER_MINUTE = 60;
const SEARCHES_PER_MINUTE = 120;
const SUGGESTIONS_PER_MINUTE = 60;
const PROFILE_SEARCHES_PER_MINUTE = 120;
const USER_SEARCHES_PER_MINUTE = 60;
const USER_PROFILES_PER_MINUTE = 60;
const FRIEND_REQUESTS_PER_HOUR = 30;
const INVITES_PER_MINUTE = 30;
const INVITE_LOOKUPS_PER_MINUTE = 60;
const EXPLORE_PAGES_PER_MINUTE = 60;
const IMPRESSION_BATCHES_PER_MINUTE = 60;
const WORD_LIST_LIFETIME_MS = 10 * 60_000;

/** Dependencies the API is built from. */
export interface AppDeps {
  db: Db;
  auth: Auth;
  /** Sign in with Apple settings, for storing Apple's refresh token. */
  apple: AppleConfig;
  /** Web origins allowed to call the API with cookies. */
  webOrigins: string[];
  minAppVersion: string;
  /** Whether to mount developer-only routes such as `/v1/dev/products`, and `/v1/products/{id}` until sessions exist. */
  devRoutes: boolean;
  /** Where profile photos are uploaded. Without one, `POST /v1/me/photo` answers `503`. */
  photos?: PhotoStore | null;
  /** Asks the pipeline to refresh a product when Tag detail opens. Without one, a refresh job is only queued. */
  refreshProduct?: RefreshProduct | null;
  /** Limits username availability checks per user. Defaults to 60 a minute. */
  usernameLimiter?: FixedWindowLimiter;
  /** Limits searches and search counts per user. Defaults to 120 a minute. */
  searchLimiter?: FixedWindowLimiter;
  /** Limits search suggestions per user. Defaults to 60 a minute. */
  suggestionsLimiter?: FixedWindowLimiter;
  /** Limits searches of the viewer's own boards and Tags per user. Defaults to 120 a minute. */
  profileSearchLimiter?: FixedWindowLimiter;
  /** Limits user searches per user. Defaults to 60 a minute. */
  userSearchLimiter?: FixedWindowLimiter;
  /** Limits profiles opened per user. Defaults to 60 a minute. */
  userProfileLimiter?: FixedWindowLimiter;
  /** Limits friend requests sent per user. Defaults to 30 an hour. */
  friendRequestLimiter?: FixedWindowLimiter;
  /** Limits requests for your own invite code per user. Defaults to 30 a minute. */
  inviteLimiter?: FixedWindowLimiter;
  /** Limits public invite lookups per client address. Defaults to 60 a minute. */
  inviteLookupLimiter?: FixedWindowLimiter;
  /** Limits Explore pages per user. Defaults to 60 a minute. */
  exploreLimiter?: FixedWindowLimiter;
  /** Limits batches of viewed cards per user. Defaults to 60 a minute. */
  impressionsLimiter?: FixedWindowLimiter;
}

/**
 * Builds the API application: Better Auth under `/api/auth` and every other route under `/v1`.
 *
 * @param deps - The database, sign-in, allowed web origins, the minimum accepted app version, whether to mount developer-only routes, the photo store, the product refresher and the rate limiters.
 * @returns The Hono app, ready to serve or to generate OpenAPI from.
 */
export function createApp({
  db,
  auth,
  apple,
  webOrigins,
  minAppVersion,
  devRoutes,
  photos = null,
  refreshProduct = null,
  usernameLimiter = new FixedWindowLimiter(USERNAME_CHECKS_PER_MINUTE, 60_000),
  searchLimiter = new FixedWindowLimiter(SEARCHES_PER_MINUTE, 60_000),
  suggestionsLimiter = new FixedWindowLimiter(SUGGESTIONS_PER_MINUTE, 60_000),
  profileSearchLimiter = new FixedWindowLimiter(PROFILE_SEARCHES_PER_MINUTE, 60_000),
  userSearchLimiter = new FixedWindowLimiter(USER_SEARCHES_PER_MINUTE, 60_000),
  userProfileLimiter = new FixedWindowLimiter(USER_PROFILES_PER_MINUTE, 60_000),
  friendRequestLimiter = new FixedWindowLimiter(FRIEND_REQUESTS_PER_HOUR, 3_600_000),
  inviteLimiter = new FixedWindowLimiter(INVITES_PER_MINUTE, 60_000),
  inviteLookupLimiter = new FixedWindowLimiter(INVITE_LOOKUPS_PER_MINUTE, 60_000),
  exploreLimiter = new FixedWindowLimiter(EXPLORE_PAGES_PER_MINUTE, 60_000),
  impressionsLimiter = new FixedWindowLimiter(IMPRESSION_BATCHES_PER_MINUTE, 60_000),
}: AppDeps) {
  const words = new CatalogWords(() => loadWordList(db), WORD_LIST_LIFETIME_MS);
  const v1 = new OpenAPIHono();
  v1.openAPIRegistry.registerComponent("securitySchemes", BEARER_AUTH, {
    type: "http",
    scheme: "bearer",
    description:
      "The `set-auth-token` header from `POST /api/auth/sign-in/social`. Web sends the session cookie instead.",
  });
  v1.use("*", appVersion(minAppVersion));
  v1.route("/", healthRoutes(db));
  v1.route("/", meRoutes({ db, auth, apple, photos }));
  v1.route("/", usernameRoutes({ db, auth, limiter: usernameLimiter }));
  v1.route("/", outRoutes({ db, auth }));
  v1.route("/", tasteRoutes({ db, auth }));
  v1.route("/", searchRoutes({ db, auth, words, limiter: searchLimiter, suggestionsLimiter }));
  v1.route("/", profileSearchRoutes({ db, auth, words, limiter: profileSearchLimiter }));
  v1.route("/", exploreRoutes({ db, auth, limiter: exploreLimiter, impressionsLimiter }));
  v1.route("/", feedRoutes({ db, auth }));
  v1.route("/", friendRoutes({ db, auth }));
  v1.route("/", friendRequestRoutes({ db, auth, limiter: friendRequestLimiter }));
  v1.route(
    "/",
    inviteRoutes({ db, auth, limiter: inviteLimiter, lookupLimiter: inviteLookupLimiter }),
  );
  v1.route("/", userSearchRoutes({ db, auth, limiter: userSearchLimiter }));
  v1.route("/", userProfileRoutes({ db, auth, limiter: userProfileLimiter }));
  v1.route("/", tagRoutes({ db, auth }));
  v1.route("/", boardRoutes({ db, auth }));
  if (devRoutes) {
    v1.route("/", devProductRoutes({ db, auth }));
    v1.route("/", productRoutes({ db, auth, refreshProduct }));
  }

  const app = new OpenAPIHono();
  if (webOrigins.length > 0) {
    app.use(
      "*",
      cors({
        origin: webOrigins,
        credentials: true,
        allowHeaders: ["Content-Type", "Authorization", "X-App-Version"],
        exposeHeaders: ["set-auth-token"],
      }),
    );
  }
  app.on(["GET", "POST"], `${AUTH_BASE_PATH}/*`, (c) => auth.handler(c.req.raw));
  return app.route("/v1", v1);
}
