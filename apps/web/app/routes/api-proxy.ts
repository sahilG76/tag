import { forwardToApi } from "../api-proxy.server";
import type { Route } from "./+types/api-proxy";

/** Passes reads on to the API. */
export function loader({ request }: Route.LoaderArgs) {
  return forwardToApi(request);
}

/** Passes writes on to the API. */
export function action({ request }: Route.ActionArgs) {
  return forwardToApi(request);
}
