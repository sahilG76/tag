import { index, type RouteConfig, route } from "@react-router/dev/routes";

export default [
  index("routes/landing.tsx"),
  route("sign-in", "routes/sign-in.tsx"),
  route("health", "routes/health.ts"),
  route("api/auth/*", "routes/api-proxy.ts", { id: "auth-proxy" }),
  route("v1/*", "routes/api-proxy.ts", { id: "api-proxy" }),
] satisfies RouteConfig;
