async function post(path: string, body: Record<string, string>): Promise<unknown> {
  const response = await fetch(`/api/auth/${path}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  if (!response.ok) throw new Error(`${path} answered ${response.status}`);
  return response.json();
}

/**
 * Starts Google sign-in and leaves the page for Google. The callback sets the session cookie and
 * returns to Landing, or to Sign in with an `error` when it fails.
 *
 * @throws Error when the API refuses to start, such as when Google isn't configured.
 */
export async function signInWithGoogle(): Promise<void> {
  const result = await post("sign-in/social", {
    provider: "google",
    callbackURL: "/",
    errorCallbackURL: "/sign-in",
  });
  if (!isRedirect(result)) throw new Error("sign-in/social returned no redirect");
  window.location.assign(result.url);
}

/**
 * Ends the session and clears its cookie.
 *
 * @throws Error when the API doesn't confirm it.
 */
export async function signOut(): Promise<void> {
  await post("sign-out", {});
}

function isRedirect(value: unknown): value is { url: string } {
  return (
    typeof value === "object" && value !== null && "url" in value && typeof value.url === "string"
  );
}
