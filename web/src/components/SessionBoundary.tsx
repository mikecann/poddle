import { captureException } from "@sentry/react";
import { Component, type ReactNode } from "react";
import { isSignedOutError } from "../lib/sessionErrors";
import { Loading } from "./Layout";

// /me's live queries throw when the server no longer recognises the tab's
// session (the account was deleted in another tab, or its data reset) while the
// browser still holds tokens for it. Without this the throw unmounted the whole
// page and left it blank. A signed-out error signs the tab out, so it falls back
// to the sign-in form; anything else gets a message instead of an empty page.

// The sign-out is bound to the session that threw. If that session's token was
// refreshed meanwhile, the sign-out leaves it alone; `retryKey` (the current token)
// changing then renders the page again, so a still-deleted account throws again and
// signs out with its new token, and a working one simply carries on. Another tab's
// refresh can reach this tab as two storage events (access token, then refresh token)
// with only the first rendered, so a sign-out that left the session alone also tries
// again a moment later rather than waiting for a render that may not come.

/** How long after a sign-out that changed nothing the page renders again. */
export const SIGN_OUT_RETRY_MS = 1_000;

type Props = { onSignedOut: () => void | Promise<void>; retryKey?: string | null; children: ReactNode };

export class SessionBoundary extends Component<Props, { error: unknown }> {
  state = { error: null as unknown };

  static getDerivedStateFromError(error: unknown) {
    return { error };
  }

  private retry: ReturnType<typeof setTimeout> | undefined;
  private unmounted = false;
  /** Bumped by every catch and retry, so a sign-out from an earlier attempt can't schedule one. */
  private attempt = 0;

  componentDidMount() {
    // StrictMode (dev) unmounts and remounts the same instance once.
    this.unmounted = false;
  }

  componentDidUpdate(previous: Props) {
    if (this.state.error !== null && previous.retryKey !== this.props.retryKey) this.tryAgain();
  }

  componentWillUnmount() {
    this.unmounted = true;
    clearTimeout(this.retry);
    this.retry = undefined;
  }

  private tryAgain = () => {
    this.attempt++;
    clearTimeout(this.retry);
    this.retry = undefined;
    this.setState({ error: null });
  };

  componentDidCatch(error: unknown) {
    const attempt = ++this.attempt;
    if (isSignedOutError(error)) {
      // A sign-out that worked unmounts this boundary, which cancels the retry.
      void Promise.resolve(this.props.onSignedOut()).catch(() => {}).finally(() => {
        if (this.unmounted || attempt !== this.attempt || !isSignedOutError(this.state.error)) return;
        clearTimeout(this.retry);
        this.retry = setTimeout(this.tryAgain, SIGN_OUT_RETRY_MS);
      });
    }
    // Anything else is a real failure someone saw (a no-op unless Sentry started, lib/sentry.ts).
    else captureException(error);
  }

  render() {
    const { error } = this.state;
    if (error === null) return this.props.children;
    if (isSignedOutError(error)) return <Loading />;
    return (
      <div className="notice" role="alert">
        <b>Couldn't load your listening</b>
        Something went wrong talking to Poddle. <button className="linkbtn" onClick={() => location.reload()}>Reload the page</button>
      </div>
    );
  }
}
