import {
  type BrowserOptions,
  breadcrumbsIntegration,
  consoleIntegration,
  init,
  setUser,
} from "@sentry/react-router";
import { scrubBreadcrumb, scrubEvent } from "./telemetry-scrubber";

/**
 * What Sentry reports: errors only, scrubbed before they are sent. Clicks and console output are
 * not recorded, since both can hold names.
 *
 * @param dsn - The Sentry project's DSN.
 * @param environment - The environment errors are filed under.
 * @returns The options Sentry starts with.
 */
export function monitoringOptions(dsn: string, environment: string): BrowserOptions {
  return {
    dsn,
    environment,
    integrations: [breadcrumbsIntegration({ dom: false }), consoleIntegration({ levels: [] })],
    dataCollection: {
      cookies: false,
      httpHeaders: false,
      httpBodies: [],
      urlQueryParams: false,
      stackFrameVariables: false,
    },
    beforeBreadcrumb: scrubBreadcrumb,
    beforeSend: scrubEvent,
  };
}

/** Starts Sentry. Does nothing when `VITE_SENTRY_DSN` is unset. */
export function startMonitoring(): void {
  const dsn = import.meta.env.VITE_SENTRY_DSN;
  if (!dsn) return;
  init(monitoringOptions(dsn, import.meta.env.VITE_SENTRY_ENVIRONMENT || "development"));
}

/**
 * Files later errors under a user, by id only.
 *
 * @param id - The signed-in user's id, or null once signed out.
 */
export function identifyUser(id: string | null): void {
  setUser(id === null ? null : { id });
}
