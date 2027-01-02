import type { Schema } from "@tag/contract";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { useEffect } from "react";
import { Link } from "react-router";
import { api } from "../api";
import { signOut } from "../auth";
import { identifyUser } from "../monitoring.client";
import { Welcome } from "../welcome";

/** Page title and description. */
export function meta() {
  return [
    { title: "Tag" },
    {
      name: "description",
      content:
        "Collect products from any store into boards. Share them with friends, not strangers.",
    },
  ];
}

/** Landing: what Tag is, and who is signed in. */
export default function Landing() {
  const me = api.useQuery("get", "/v1/me", {}, { retry: false });
  return (
    <Welcome>
      {me.data ? (
        <SignedIn me={me.data} />
      ) : (
        <Link className="button button-primary" to="/sign-in">
          Sign in
        </Link>
      )}
    </Welcome>
  );
}

function SignedIn({ me }: { me: Schema<"Me"> }) {
  const queryClient = useQueryClient();
  const signingOut = useMutation({
    mutationFn: signOut,
    onSuccess: () => {
      identifyUser(null);
      return queryClient.resetQueries();
    },
  });
  useEffect(() => identifyUser(me.id), [me.id]);
  return (
    <>
      <p>Signed in as {me.name}</p>
      <button
        className="button"
        type="button"
        disabled={signingOut.isPending}
        onClick={() => signingOut.mutate()}
      >
        Sign out
      </button>
      {signingOut.isError && (
        <p className="error" role="alert">
          Couldn't sign out. Try again.
        </p>
      )}
    </>
  );
}
