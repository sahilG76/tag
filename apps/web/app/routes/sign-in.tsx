import { useMutation } from "@tanstack/react-query";
import { useSearchParams } from "react-router";
import { signInWithGoogle } from "../auth";
import { Welcome } from "../welcome";

/** Page title. */
export function meta() {
  return [{ title: "Sign in · Tag" }];
}

/** Sign in: Continue with Google. */
export default function SignIn() {
  const [params] = useSearchParams();
  const signIn = useMutation({ mutationFn: signInWithGoogle });
  const failed = signIn.isError || (signIn.isIdle && params.has("error"));
  return (
    <Welcome>
      <button
        className="button"
        type="button"
        disabled={signIn.isPending || signIn.isSuccess}
        onClick={() => signIn.mutate()}
      >
        Continue with Google
      </button>
      {failed && (
        <p className="error" role="alert">
          Couldn't sign in. Try again.
        </p>
      )}
    </Welcome>
  );
}
