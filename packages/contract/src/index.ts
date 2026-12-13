import createFetchClient, { type ClientOptions } from "openapi-fetch";
import createQueryHooks from "openapi-react-query";
import type { components, operations, paths } from "../generated/schema.js";

export type { components, operations, paths };

/** A response or request body schema from the API, by its OpenAPI name. */
export type Schema<Name extends keyof components["schemas"]> = components["schemas"][Name];

/** Typed fetch client for every route in `openapi.yaml`. */
export type ApiClient = ReturnType<typeof createFetchClient<paths>>;

/**
 * Creates a typed fetch client for the Tag API.
 *
 * @param options - openapi-fetch options; `baseUrl` is the API origin, e.g. `https://api.example.com`.
 * @returns A client whose `GET`, `POST`, … methods are typed from the generated contract.
 * @example
 * const api = createApiClient({ baseUrl: "http://localhost:3000" });
 * const { data } = await api.GET("/v1/health");
 */
export function createApiClient(options: ClientOptions): ApiClient {
  return createFetchClient<paths>(options);
}

/**
 * Wraps an {@link ApiClient} in TanStack Query hooks (`useQuery`, `useMutation`, `queryOptions`).
 *
 * @param client - The client from {@link createApiClient}.
 * @returns Hooks typed from the generated contract.
 */
export function createApiHooks(client: ApiClient) {
  return createQueryHooks(client);
}
