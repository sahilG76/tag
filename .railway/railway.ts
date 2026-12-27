import { bucket, database, defineRailway, github, preserve, project, ref, service } from "railway/iac";

const repo = github("sahilG76/tag", { branch: "main" });

const pipelineFiles = ["/services/pipeline/**"];

const pipelineBuild = {
  builder: "DOCKERFILE" as const,
  dockerfilePath: "/services/pipeline/Dockerfile",
  watchPatterns: pipelineFiles,
};

const productionEnvironmentId = "dfbdede9-683c-4a14-841c-b9f69ce80bf6";

export default defineRailway(() => {
  const db = database("postgres", "postgres", {
    image: "ghcr.io/railwayapp-templates/postgres-ssl:18",
    output: "DATABASE_URL",
    defaultMountPath: "/var/lib/postgresql/data",
    region: "iad",
    volume: { region: "iad", sizeMB: 5000, allowOnlineResize: true },
  });

  const images = bucket("images", { region: "iad" });

  const imagesBucket = {
    IMAGES_BUCKET: ref(images, "BUCKET"),
    IMAGES_ENDPOINT: ref(images, "ENDPOINT"),
    IMAGES_REGION: ref(images, "REGION"),
  };

  const api = service("api", {
    source: repo,
    build: {
      builder: "RAILPACK",
      buildCommand: "pnpm --filter @tag/api build",
      watchPatterns: ["/services/api/**", "/packages/**", "/db/**", ...pipelineFiles, "/package.json", "/pnpm-lock.yaml", "/pnpm-workspace.yaml"],
    },
    preDeploy: "pnpm --filter @tag/db release",
    start: "pnpm --filter @tag/api start",
    healthcheck: "/v1/health",
    healthcheckTimeout: 60,
    deploy: { restartPolicyType: "ON_FAILURE", restartPolicyMaxRetries: 5 },
    replicas: { iad: 1 },
    env: {
      DATABASE_URL: db.env.DATABASE_URL,
      PORT: "8080",
      MIN_APP_VERSION: preserve(),
      CATALOG_SOURCE_URL: preserve(),
      PRODUCTION_ENVIRONMENT_ID: productionEnvironmentId,
      DEV_ROUTES_IN_PRODUCTION: preserve(),
      BETTER_AUTH_SECRET: { value: "${{secret(48)}}", preserveExisting: true },
      BETTER_AUTH_URL: preserve(),
      WEB_ORIGINS: preserve(),
      APPLE_BUNDLE_ID: preserve(),
      APPLE_SERVICE_ID: preserve(),
      APPLE_TEAM_ID: preserve(),
      APPLE_KEY_ID: preserve(),
      APPLE_PRIVATE_KEY: preserve(),
      GOOGLE_IOS_CLIENT_ID: preserve(),
      GOOGLE_WEB_CLIENT_ID: preserve(),
      GOOGLE_WEB_CLIENT_SECRET: preserve(),
      PIPELINE_URL: "http://${{pipeline-worker.RAILWAY_PRIVATE_DOMAIN}}:${{pipeline-worker.PORT}}",
      ...imagesBucket,
      IMAGES_ACCESS_KEY_ID: ref(images, "ACCESS_KEY_ID"),
      IMAGES_SECRET_ACCESS_KEY: ref(images, "SECRET_ACCESS_KEY"),
    },
  });

  const web = service("web", {
    source: repo,
    build: {
      builder: "RAILPACK",
      buildCommand: "pnpm --filter @tag/web build",
      watchPatterns: ["/apps/web/**", "/packages/**", "/package.json", "/pnpm-lock.yaml", "/pnpm-workspace.yaml"],
    },
    start: "pnpm --filter @tag/web start",
    healthcheck: "/health",
    healthcheckTimeout: 60,
    deploy: { restartPolicyType: "ON_FAILURE", restartPolicyMaxRetries: 5 },
    replicas: { iad: 1 },
    env: {
      PORT: "8080",
      VITE_SENTRY_DSN: preserve(),
      VITE_SENTRY_ENVIRONMENT: "${{RAILWAY_ENVIRONMENT_NAME}}",
      VITE_APP_STORE_URL: preserve(),
    },
  });

  const pipelineWorker = service("pipeline-worker", {
    source: repo,
    build: pipelineBuild,
    start: "tag-pipeline-worker",
    healthcheck: "/health",
    healthcheckTimeout: 60,
    deploy: { restartPolicyType: "ON_FAILURE", restartPolicyMaxRetries: 5 },
    replicas: { iad: 1 },
    env: {
      DATABASE_URL: db.env.DATABASE_URL,
      PORT: "8080",
      ...imagesBucket,
      IMAGES_ACCESS_KEY_ID: ref(images, "ACCESS_KEY_ID"),
      IMAGES_SECRET_ACCESS_KEY: ref(images, "SECRET_ACCESS_KEY"),
      ANTHROPIC_API_KEY: preserve(),
    },
  });

  const img = service("img", {
    source: repo,
    build: pipelineBuild,
    start: "tag-pipeline-img",
    healthcheck: "/health",
    healthcheckTimeout: 60,
    deploy: { restartPolicyType: "ON_FAILURE", restartPolicyMaxRetries: 5 },
    replicas: { iad: 1 },
    env: {
      PORT: "8080",
      ...imagesBucket,
      IMAGES_ACCESS_KEY_ID: ref(images, "READ_ONLY_ACCESS_KEY_ID"),
      IMAGES_SECRET_ACCESS_KEY: ref(images, "READ_ONLY_SECRET_ACCESS_KEY"),
    },
  });

  const pipelineCron = service("pipeline-cron", {
    source: repo,
    build: pipelineBuild,
    start: "tag-pipeline-cron",
    deploy: { cronSchedule: "0 7 * * *", restartPolicyType: "NEVER" },
    replicas: { iad: 1 },
    env: { DATABASE_URL: db.env.DATABASE_URL },
  });

  const admin = service("admin", {
    source: repo,
    build: pipelineBuild,
    start: "tag-pipeline-admin",
    healthcheck: "/_stcore/health",
    healthcheckTimeout: 60,
    deploy: { restartPolicyType: "ON_FAILURE", restartPolicyMaxRetries: 5 },
    replicas: { iad: 1 },
    env: {
      DATABASE_URL: db.env.DATABASE_URL,
      PORT: "8080",
      GOOGLE_CLIENT_ID: preserve(),
      GOOGLE_CLIENT_SECRET: preserve(),
      ADMIN_ALLOWED_EMAILS: preserve(),
    },
  });

  return project("tag", {
    variables: { managed: true },
    resources: [db, images, api, web, pipelineWorker, img, pipelineCron, admin],
  });
});
