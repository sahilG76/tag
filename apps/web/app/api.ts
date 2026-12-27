import { createApiClient, createApiHooks } from "@tag/contract";

/** TanStack Query hooks for the API, called on the web app's own origin so the session cookie is first-party. */
export const api = createApiHooks(createApiClient({ baseUrl: "/" }));
