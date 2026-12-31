import { bucket, database, defineRailway, github, preserve, project, ref, service } from "railway/iac";

const repo = github("sahilG76/tag", { branch: "main" });

const placeholderBuild = (watchPatterns: string[]) => ({
  builder: "DOCKERFILE" as const,
  dockerfilePath: "/.railway/placeholder.Dockerfile",
  watchPatterns: [...watchPatterns, "/.railway/placeholder.Dockerfile"],
});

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

  const catalogCopy = bucket("catalog-copy", { region: "iad" });

  const backups = bucket("backups", { region: "iad" });

  const catalogCopyReader = {
    CATALOG_COPY_READ_BUCKET: preserve(),
    CATALOG_COPY_READ_ENDPOINT: preserve(),
    CATALOG_COPY_READ_REGION: preserve(),
    CATALOG_COPY_READ_ACCESS_KEY_ID: preserve(),
    CATALOG_COPY_READ_SECRET_ACCESS_KEY: preserve(),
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
      ...catalogCopyReader,
    },
  });

  const web = service("web", {
    source: repo,
    build: placeholderBuild(["/apps/web/**", "/packages/**"]),
    healthcheck: "/health",
    healthcheckTimeout: 60,
    deploy: { restartPolicyType: "ON_FAILURE", restartPolicyMaxRetries: 5 },
    replicas: { iad: 1 },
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
      RELABEL_TO_VERSION: preserve(),
      PRODUCTION_ENVIRONMENT_ID: productionEnvironmentId,
      CATALOG_COPY_BUCKET: ref(catalogCopy, "BUCKET"),
      CATALOG_COPY_ENDPOINT: ref(catalogCopy, "ENDPOINT"),
      CATALOG_COPY_REGION: ref(catalogCopy, "REGION"),
      CATALOG_COPY_ACCESS_KEY_ID: ref(catalogCopy, "ACCESS_KEY_ID"),
      CATALOG_COPY_SECRET_ACCESS_KEY: ref(catalogCopy, "SECRET_ACCESS_KEY"),
      BACKUPS_BUCKET: ref(backups, "BUCKET"),
      BACKUPS_ENDPOINT: ref(backups, "ENDPOINT"),
      BACKUPS_REGION: ref(backups, "REGION"),
      BACKUPS_ACCESS_KEY_ID: ref(backups, "ACCESS_KEY_ID"),
      BACKUPS_SECRET_ACCESS_KEY: ref(backups, "SECRET_ACCESS_KEY"),
      ...catalogCopyReader,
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
    env: { DATABASE_URL: db.env.DATABASE_URL, PRODUCTION_ENVIRONMENT_ID: productionEnvironmentId },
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
      RELABEL_TO_VERSION: "${{pipeline-worker.RELABEL_TO_VERSION}}",
      PRODUCTION_ENVIRONMENT_ID: productionEnvironmentId,
    },
  });

  return project("tag", {
    variables: { managed: true },
    resources: [db, images, catalogCopy, backups, api, web, pipelineWorker, img, pipelineCron, admin],
  });
});
