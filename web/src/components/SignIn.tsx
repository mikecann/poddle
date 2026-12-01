import { useAuthActions } from "@convex-dev/auth/react";
import { useSignInWithApple } from "@convex-dev/auth/methods/apple/react";
import { useOauth, type OauthFlowError } from "@convex-dev/auth/methods/oauth/react";
import { useSignInWithGoogle } from "@convex-dev/auth/methods/google/react";
import { useMutation } from "convex/react";
import { useEffect, useState, type FormEvent } from "react";
import { api } from "../../../convex/_generated/api";
import { testSignInEnabled } from "../lib/convexUrl";
import { AppleLogo, GoogleLogo } from "./Icons";

// Sign in with Apple or Google through Convex Auth v2's web flow: the button
// goes to the provider, which comes back to this page with a code that the
// oauth() client (registered by ConvexAuthProvider) redeems on load.

function flowMessage(error: OauthFlowError | null): { title: string; body: string } | null {
  if (!error) return null;
  switch (error.error) {
    case "REJECTED": {
      const code = (error.data as { code?: string } | undefined)?.code;
      if (code === "inviteOnly") {
        return {
          title: "Poddle is invite-only for now",
          body: "It's just a handful of us on it at the moment, so that account isn't on the list yet. If you think it should be, give me a shout.",
        };
      }
      return { title: "Couldn't sign you in", body: (error.data as { message?: string } | undefined)?.message ?? "The server said no." };
    }
    case "ACCESS_DENIED":
      return { title: "Sign-in cancelled", body: "No worries, try again whenever you like." };
    case "EXPIRED":
    case "INVALID_FLOW":
      return { title: "That sign-in timed out", body: "Give it another go." };
    case "OTHER_ERROR":
      return { title: "Couldn't sign you in", body: "Something went wrong on the way back from the sign-in page. Give it another go." };
  }
}

export function SignIn({ returnTo = "/me" }: { returnTo?: string }) {
  const apple = useSignInWithApple(api.auth);
  const google = useSignInWithGoogle(api.auth);
  const { flowError } = useOauth();
  const [startError, setStartError] = useState<string | null>(null);
  const [starting, setStarting] = useState<"apple" | "google" | null>(null);
  const message = flowMessage(flowError);
  const redirectTo = new URL(returnTo, window.location.origin).toString();

  // Back from the provider's page can restore this one from the browser's
  // back/forward cache with a button still busy, so start over.
  useEffect(() => {
    const reset = (event: PageTransitionEvent) => {
      if (event.persisted) setStarting(null);
    };
    window.addEventListener("pageshow", reset);
    return () => window.removeEventListener("pageshow", reset);
  }, []);

  // Both buttons stay busy from the click until the page leaves for the
  // provider, so a slow start can't be pressed twice or look like nothing happened.
  const start = async (provider: "apple" | "google", signIn: typeof apple.signIn) => {
    setStartError(null);
    setStarting(provider);
    const result = await signIn({ redirectTo }).catch(() => null);
    if (result?.status === "redirect") return;
    setStarting(null);
    setStartError("Couldn't start signing in. Check your connection and try again.");
  };

  return (
    <div className="signin">
      {message && (
        <div className={`notice ${flowError?.error === "REJECTED" ? "invite" : ""}`} role="alert">
          <b>{message.title}</b>
          <p>{message.body}</p>
        </div>
      )}
      <button className="btn lg apple" disabled={starting !== null} aria-busy={starting === "apple"} onClick={() => void start("apple", apple.signIn)}>
        <AppleLogo /> {starting === "apple" ? "Opening Apple…" : "Sign in with Apple"}
      </button>
      <button className="btn lg google" disabled={starting !== null} aria-busy={starting === "google"} onClick={() => void start("google", google.signIn)}>
        <GoogleLogo /> {starting === "google" ? "Opening Google…" : "Sign in with Google"}
      </button>
      {startError && <p className="error">{startError}</p>}
      {testSignInEnabled && <TestSignIn />}
    </div>
  );
}

/** Dev builds only: sign in as someone without Apple or Google (auth:signInForTesting). */
function TestSignIn() {
  const signInForTesting = useMutation(api.auth.signInForTesting);
  const { setSession } = useAuthActions();
  const [email, setEmail] = useState("mike.cann@gmail.com");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (busy) return;
    setError(null);
    setBusy(true);
    try {
      const result = await signInForTesting({ email });
      await setSession(result.tokens);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  };
  return (
    <form className="testsignin" onSubmit={(e) => void submit(e)}>
      <label className="cap" htmlFor="test-email">Test sign-in (dev only)</label>
      <div>
        <input id="test-email" type="email" value={email} onChange={(e) => setEmail(e.target.value)} />
        <button className="btn" type="submit" disabled={busy}>Sign in</button>
      </div>
      {error && <p className="error">{error}</p>}
    </form>
  );
}
