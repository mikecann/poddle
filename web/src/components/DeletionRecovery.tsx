import { useAuthActions, useAuthToken } from "@convex-dev/auth/react";
import { ConvexHttpClient } from "convex/browser";
import { useConvexAuth } from "convex/react";
import { useEffect, useRef } from "react";
import { api } from "../../../convex/_generated/api";
import { convexUrl } from "../lib/convexUrl";
import { confirmDeletion, deletionRequests, deletionSessionUserId, finishDeletion, receiptEndsSession } from "../lib/deletionRecovery";
import { navigate } from "../lib/router";

const POLL_MS = 5_000;
/** How long an unanswered request is polled for. It was probably never sent, so after this it's only
 *  checked when the tab opens, comes to the front or gets back online. */
const POLL_FOR_MS = 5 * 60_000;

/** Stays mounted outside personal-query boundaries, even after the old session expires. */
export function DeletionRecovery() {
  const { signOut } = useAuthActions();
  const { isAuthenticated, isLoading } = useConvexAuth();
  const token = useAuthToken();
  const identity = useRef<{ loading: boolean; userId: string | null; token: string | null }>({ loading: true, userId: null, token: null });
  useEffect(() => {
    const userId = deletionSessionUserId(token);
    identity.current = { loading: isLoading || isAuthenticated && userId === null, userId, token };
    window.dispatchEvent(new Event("poddle:deletion"));
  }, [isLoading, isAuthenticated, token]);

  useEffect(() => {
    // Receipt capabilities work without attaching an expired or newly signed-in session.
    const http = new ConvexHttpClient(convexUrl());
    let stopped = false;
    let checking = false;
    let again = false;
    const check = async (polling = false) => {
      checking = true;
      again = false;
      try {
        for (let request of deletionRequests(sessionStorage)) {
          if (request.kind === "requested") {
            if (polling && Date.now() - request.at > POLL_FOR_MS) continue;
            const receipt = await http.query(api.users.deletionReceipt, { requestId: request.requestId });
            if (stopped) return;
            if (!receipt || !confirmDeletion(sessionStorage, request, receipt.userId)) continue;
            request = { ...request, kind: "confirmed" };
          }
          if (stopped || identity.current.loading) continue;
          const session = identity.current;
          if (!receiptEndsSession(request, session.userId)) {
            // A provider alias has a different raw JWT subject from the canonical
            // receipt owner. Only its own authenticated status may end that session.
            const currentSession = new ConvexHttpClient(convexUrl());
            if (!session.token) continue;
            currentSession.setAuth(session.token);
            const status = await currentSession.query(api.users.accountStatus, {});
            if (stopped) return;
            if (identity.current.loading || identity.current.token !== session.token) continue;
            if (!receiptEndsSession(request, session.userId, status?.status)) {
              finishDeletion(sessionStorage, request.requestId);
              continue;
            }
          }
          if (session.token) await signOut(session.token);
          if (stopped) return;
          const current = identity.current;
          // Auth state reaches React after signOut resolves. Keep the receipt until
          // that render, including when the token guard preserved a newer session.
          if (current.loading || session.token && current.token === session.token) continue;
          // Reconcile the replacement on the next pass: it can be another token
          // for the deleted owner, or an active account whose own status preserves it.
          if (current.userId !== null) continue;
          finishDeletion(sessionStorage, request.requestId);
          navigate("/?deleted=1", { replace: true });
          return;
        }
      } catch {
        // Keep uncertain and confirmed requests for the next connection, focus or reload.
      } finally {
        checking = false;
        if (again && !stopped) void check();
      }
    };
    // The session or a request can change part-way through a check, which then needs another look.
    const retry = () => { if (checking) again = true; else void check(); };
    retry();
    window.addEventListener("poddle:deletion", retry);
    window.addEventListener("online", retry);
    window.addEventListener("focus", retry);
    const timer = window.setInterval(() => { if (!checking) void check(true); }, POLL_MS);
    return () => {
      stopped = true;
      window.clearInterval(timer);
      window.removeEventListener("poddle:deletion", retry);
      window.removeEventListener("online", retry);
      window.removeEventListener("focus", retry);
    };
  }, [signOut]);
  return null;
}
