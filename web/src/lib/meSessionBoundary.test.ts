// @vitest-environment jsdom
import { AuthClient, InMemoryStorage } from "@convex-dev/auth/browser";
import { ConvexError } from "convex/values";
import { getFunctionName } from "convex/server";
import { UnsecuredJWT } from "jose";
import { act, createElement, StrictMode, type ReactNode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { SIGN_OUT_RETRY_MS } from "../components/SessionBoundary";
import { MePage } from "../pages/MePage";

const fixture = vi.hoisted(() => ({
  client: undefined as AuthClient | undefined,
  signOut: vi.fn<(expected?: string) => Promise<void>>(),
  deleted: false,
  /** The server has stopped saying who A is, as it does once the account's deleted. */
  unknown: false,
}));

vi.mock("@convex-dev/auth/react", async () => {
  const { useSyncExternalStore } = await import("react");
  return {
    useAuthActions: () => ({ signOut: fixture.signOut }),
    useAuthToken: () => useSyncExternalStore(fixture.client!.subscribe, fixture.client!.getSnapshot).token,
  };
});
vi.mock("convex/react", async () => {
  const { useSyncExternalStore } = await import("react");
  return {
    useConvexAuth: () => useSyncExternalStore(fixture.client!.subscribe, fixture.client!.getSnapshot),
    useQuery: (query: Parameters<typeof getFunctionName>[0]) => {
      const path = getFunctionName(query);
      const token = fixture.client!.getAccessToken();
      const owner = token ? JSON.parse(atob(token.split(".")[1]!)).sub as string : null;
      if (path === "users:me") return owner && !fixture.unknown ? { userId: owner, name: owner, email: `${owner}@poddle.test` } : null;
      if (fixture.deleted && owner === "A") throw new ConvexError({ code: "accountDeleted" });
      if (path === "stats:totals") return undefined;
      return [];
    },
  };
});
vi.mock("../components/Layout", () => ({
  Layout: ({ children }: { children: ReactNode }) => createElement("main", null, children),
  Loading: () => createElement("p", null, "Loading"),
  EmptyListening: ({ children }: { children: ReactNode }) => createElement("p", null, children),
}));
vi.mock("../components/ChefAdminPanel", () => ({ ChefAdminPanel: () => createElement("input", { "aria-label": "Draft request", defaultValue: "" }) }));
vi.mock("../components/DeleteAccount", () => ({
  DeleteAccount: ({ onLeaving }: { onLeaving: (leaving: boolean) => void }) =>
    createElement("button", { onClick: () => onLeaving(true) }, "Delete my account"),
}));
vi.mock("../components/SignIn", () => ({ SignIn: () => createElement("p", null, "Sign in form") }));

let root: Root | undefined;
let container: HTMLDivElement;
const clients: AuthClient[] = [];
const environment = globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean };
beforeEach(() => {
  environment.IS_REACT_ACT_ENVIRONMENT = true;
  vi.clearAllMocks();
  fixture.deleted = false;
  fixture.unknown = false;
  page = () => createElement(MePage);
  container = document.createElement("div");
  document.body.append(container);
});
afterEach(async () => {
  await act(async () => { root?.unmount(); });
  root = undefined;
  clients.splice(0).forEach(client => client.dispose());
  fixture.client = undefined;
  container.remove();
  vi.restoreAllMocks();
  delete environment.IS_REACT_ACT_ENVIRONMENT;
});

function session(userId: string, version = 1) {
  return { userId, accessToken: new UnsecuredJWT({ version }).setSubject(userId).encode(), refreshToken: `refresh-${userId}-${version}`, accessTokenExpiresAt: 9e15, refreshTokenExpiresAt: 9e15 };
}

function client(disk: InMemoryStorage, revoke: (token: string) => Promise<void>) {
  const value = new AuthClient({ mode: "spa", storage: disk, storageNamespace: "mounted-me-boundary", authApi: {
    refreshSession: async () => ({ kind: "noSession" }), signOut: revoke,
  } });
  clients.push(value);
  return value;
}

let page = () => createElement(MePage);

async function showDashboard(first: AuthClient) {
  fixture.client = first;
  fixture.signOut.mockImplementation(expected => first.signOut(expected));
  root = createRoot(container);
  await act(async () => { root!.render(page()); });
  expect(container.textContent).toContain("Signed in as A@poddle.test");
}

async function deletionError() {
  // React reports caught errors to the console as well as the boundary.
  vi.spyOn(console, "error").mockImplementation(() => {});
  fixture.deleted = true;
  await act(async () => { root!.render(page()); });
}

test("the mounted session boundary cannot revoke B when its storage event is late", async () => {
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  const first = client(disk, async token => { revoked.push(token); });
  const a = session("A");
  await first.setSession(a); await first.init();
  await showDashboard(first);
  const second = client(disk, async token => { revoked.push(token); });
  await second.init();
  const b = session("B");
  await second.setSession(b);
  expect(first.getAccessToken()).toBe(a.accessToken);
  await deletionError();
  expect(fixture.signOut).toHaveBeenCalledWith(a.accessToken);
  expect(revoked).toEqual([]);
  const reopened = client(disk, async () => {});
  await reopened.init();
  expect(reopened.getAccessToken()).toBe(b.accessToken);
  // Once the delayed storage event reaches React, the old error cannot hide B.
  await act(async () => { await first.setSession(b); });
  expect(container.textContent).toContain("Signed in as B@poddle.test");
});

test("the mounted session boundary preserves B signed in during A's revocation", async () => {
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  let entered!: () => void, release!: () => void;
  const started = new Promise<void>(resolve => { entered = resolve; });
  const held = new Promise<void>(resolve => { release = resolve; });
  const first = client(disk, async token => { revoked.push(token); entered(); await held; });
  const a = session("A");
  await first.setSession(a); await first.init();
  await showDashboard(first);
  await deletionError(); await started;
  const second = client(disk, async token => { revoked.push(token); });
  await second.init();
  const b = session("B");
  await second.setSession(b);
  await act(async () => { release(); await fixture.signOut.mock.results[0]!.value; });
  expect(fixture.signOut).toHaveBeenCalledWith(a.accessToken);
  expect(revoked).toEqual([a.refreshToken]);
  const reopened = client(disk, async () => {});
  await reopened.init();
  expect(reopened.getAccessToken()).toBe(b.accessToken);
});

test("ordinary token rotation keeps an open draft mounted", async () => {
  const first = client(new InMemoryStorage(), async () => {});
  await first.setSession(session("A")); await first.init();
  await showDashboard(first);
  const draft = container.querySelector("input")!;
  draft.value = "Keep my draft";
  await act(async () => { await first.setSession(session("A", 2)); });
  expect(container.querySelector("input")).toBe(draft);
  expect(draft.value).toBe("Keep my draft");
  expect(fixture.signOut).not.toHaveBeenCalled();
});

test("the visible Sign out button is also bound to its own session", async () => {
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  const first = client(disk, async token => { revoked.push(token); });
  const a = session("A");
  await first.setSession(a); await first.init();
  await showDashboard(first);
  const second = client(disk, async token => { revoked.push(token); });
  await second.init();
  const b = session("B");
  await second.setSession(b);
  await act(async () => { container.querySelector("button")!.click(); });
  expect(fixture.signOut).toHaveBeenCalledWith(a.accessToken);
  expect(revoked).toEqual([]);
  const reopened = client(disk, async () => {});
  await reopened.init();
  expect(reopened.getAccessToken()).toBe(b.accessToken);
});

test("the Sign out button tries again when a token refresh got in first", async () => {
  const revoked: string[] = [];
  const first = client(new InMemoryStorage(), async token => { revoked.push(token); });
  await first.setSession(session("A")); await first.init();
  await showDashboard(first);
  // The guard leaves a session alone while its token is changing.
  fixture.signOut.mockImplementationOnce(async () => {});
  await act(async () => { container.querySelector("button")!.click(); });
  expect(container.querySelector("button")!.textContent).toBe("Signing out…");
  expect(revoked).toEqual([]);
  const refreshed = session("A", 2);
  await act(async () => { await first.setSession(refreshed); });
  expect(revoked).toEqual([refreshed.refreshToken]);
  expect(container.textContent).toContain("Sign in form");
});

test("a deleted tab whose token was refreshed meanwhile still signs out once the new token arrives", async () => {
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  const first = client(disk, async token => { revoked.push(token); });
  const a = session("A");
  await first.setSession(a); await first.init();
  await showDashboard(first);
  // Another tab refreshes A's session; this tab hasn't seen the storage event yet.
  const second = client(disk, async () => {});
  await second.init();
  const refreshed = session("A", 2);
  await second.setSession(refreshed);
  await deletionError();
  expect(fixture.signOut).toHaveBeenLastCalledWith(a.accessToken);
  expect(revoked).toEqual([]);
  expect(container.textContent).toContain("Loading");
  // The refreshed token reaches this tab: the page tries again and signs that session out.
  await act(async () => { await first.setSession(refreshed); });
  await act(async () => { await fixture.signOut.mock.results.at(-1)!.value; });
  expect(fixture.signOut).toHaveBeenLastCalledWith(refreshed.accessToken);
  expect(revoked).toEqual([refreshed.refreshToken]);
  expect(container.textContent).toContain("Sign in form");
});

test("the page keeps saying it's deleting once the server has let go of the account", async () => {
  const first = client(new InMemoryStorage(), async () => {});
  await first.setSession(session("A")); await first.init();
  await showDashboard(first);
  const remove = Array.from(container.querySelectorAll("button")).find(b => b.textContent === "Delete my account")!;
  await act(async () => { remove.click(); });
  fixture.unknown = true;
  await act(async () => { root!.render(page()); });
  expect(container.contains(remove)).toBe(true);
});

test("a deletion started for A doesn't hide B's page after B signs in", async () => {
  const first = client(new InMemoryStorage(), async () => {});
  await first.setSession(session("A")); await first.init();
  await showDashboard(first);
  const remove = Array.from(container.querySelectorAll("button")).find(b => b.textContent === "Delete my account")!;
  await act(async () => { remove.click(); });
  expect(container.textContent).not.toContain("Signed in as A@poddle.test");
  await act(async () => { await first.setSession(session("B")); });
  expect(container.textContent).toContain("Signed in as B@poddle.test");
});

test.each([false, true])("a sign-out that matched nothing tries again, for a refresh token that arrived without a render (StrictMode: %s)", async strict => {
  // The site runs under StrictMode (main.tsx), which remounts each component once in development.
  if (strict) page = () => createElement(StrictMode, null, createElement(MePage));
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  const first = client(disk, async token => { revoked.push(token); });
  const a = session("A");
  await first.setSession(a); await first.init();
  await showDashboard(first);
  // The first sign-out finds the session mid-update and leaves it alone, as the guard does
  // when this tab has the new access token but not yet the new refresh token.
  fixture.signOut.mockImplementationOnce(async () => {});
  await deletionError();
  expect(revoked).toEqual([]);
  expect(container.textContent).toContain("Loading");
  // The retry comes after SIGN_OUT_RETRY_MS, with no new token or render to prompt it.
  await vi.waitFor(async () => {
    await act(async () => {}); // Lets React render what the retry's timer scheduled.
    expect(fixture.signOut).toHaveBeenCalledTimes(2);
  }, { timeout: SIGN_OUT_RETRY_MS * 5 });
  await act(async () => { await fixture.signOut.mock.results.at(-1)!.value; });
  expect(revoked).toEqual([a.refreshToken]);
  expect(container.textContent).toContain("Sign in form");
});
