// @vitest-environment jsdom
import { AuthClient, InMemoryStorage } from "@convex-dev/auth/browser";
import { UnsecuredJWT } from "jose";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { DeletionRecovery } from "../components/DeletionRecovery";
import { beginDeletion, confirmDeletion, deletionRequests } from "./deletionRecovery";

const fixture = vi.hoisted(() => ({
  client: undefined as AuthClient | undefined,
  signOut: vi.fn<(expected?: string) => Promise<void>>(),
  navigate: vi.fn(),
  status: "deleted" as "deleted" | "active",
  /** Stands in for the server's answer to a question, when a test needs to hold or count it. */
  answer: undefined as (() => Promise<unknown>) | undefined,
}));

vi.mock("@convex-dev/auth/react", async () => {
  const { useSyncExternalStore } = await import("react");
  return {
    useAuthActions: () => ({ signOut: fixture.signOut }),
    useAuthToken: () => {
      const client = fixture.client!;
      return useSyncExternalStore(client.subscribe, client.getSnapshot).token;
    },
  };
});
vi.mock("convex/react", async () => {
  const { useSyncExternalStore } = await import("react");
  return {
    useConvexAuth: () => {
      const client = fixture.client!;
      const state = useSyncExternalStore(client.subscribe, client.getSnapshot);
      return { isLoading: state.isLoading, isAuthenticated: state.isAuthenticated };
    },
  };
});
vi.mock("convex/browser", () => ({
  ConvexHttpClient: class {
    setAuth() {}
    async query() { return fixture.answer ? await fixture.answer() : { status: fixture.status }; }
  },
}));
vi.mock("./convexUrl", () => ({ convexUrl: () => "https://deletion-test.convex.cloud" }));
vi.mock("./router", () => ({ navigate: fixture.navigate }));

let root: Root | undefined;
let container: HTMLDivElement;
const environment = globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean };
beforeEach(() => {
  environment.IS_REACT_ACT_ENVIRONMENT = true;
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval"] });
  vi.clearAllMocks();
  sessionStorage.clear();
  fixture.status = "deleted";
  fixture.answer = undefined;
  container = document.createElement("div");
  document.body.append(container);
});
afterEach(async () => {
  await act(async () => { root?.unmount(); });
  root = undefined;
  fixture.client?.dispose();
  fixture.client = undefined;
  container.remove();
  vi.useRealTimers();
  delete environment.IS_REACT_ACT_ENVIRONMENT;
});

function session(userId: string, version: number) {
  return {
    userId,
    accessToken: new UnsecuredJWT({ version }).setSubject(userId).encode(),
    refreshToken: `refresh-${userId}-${version}`,
    accessTokenExpiresAt: 9e15, refreshTokenExpiresAt: 9e15,
  };
}

async function heldRecovery(rawUserId: string) {
  const revoked: string[] = [];
  const client = new AuthClient({ mode: "spa", storage: new InMemoryStorage(), storageNamespace: "component-recovery", authApi: {
    refreshSession: async () => ({ kind: "noSession" }),
    signOut: async token => { revoked.push(token); },
  } });
  const original = session(rawUserId, 1);
  await client.setSession(original);
  await client.init();
  fixture.client = client;
  const request = beginDeletion(sessionStorage, "A", "a".repeat(64));
  confirmDeletion(sessionStorage, request, "A");
  let entered!: () => void;
  let release!: () => void;
  let finished!: () => void;
  const started = new Promise<void>(resolve => { entered = resolve; });
  const held = new Promise<void>(resolve => { release = resolve; });
  const firstFinished = new Promise<void>(resolve => { finished = resolve; });
  fixture.signOut.mockImplementation(async expected => {
    if (fixture.signOut.mock.calls.length === 1) {
      entered();
      await held;
      await client.signOut(expected);
      finished();
    } else await client.signOut(expected);
  });
  root = createRoot(container);
  await act(async () => { root!.render(createElement(DeletionRecovery)); });
  await started;
  return { client, original, revoked, release, firstFinished };
}

test.each(["A", "alias-of-A"])("a replacement token for deleted %s keeps its receipt until it's signed out too", async rawUserId => {
  const recovery = await heldRecovery(rawUserId);
  const replacement = session(rawUserId, 2);
  await act(async () => { await recovery.client.setSession(replacement); });
  expect(deletionRequests(sessionStorage)).toHaveLength(1);
  expect(fixture.navigate).not.toHaveBeenCalled();
  await act(async () => { recovery.release(); await recovery.firstFinished; });
  await act(async () => { await vi.advanceTimersByTimeAsync(0); });
  expect(fixture.signOut.mock.calls.map(([token]) => token)).toEqual([recovery.original.accessToken, replacement.accessToken]);
  expect(recovery.revoked).toEqual([replacement.refreshToken]);
  expect(recovery.client.getAccessToken()).toBeNull();
  expect(deletionRequests(sessionStorage)).toEqual([]);
  expect(fixture.navigate).toHaveBeenCalledWith("/?deleted=1", { replace: true });
});

async function signedInRecovery() {
  const client = new AuthClient({ mode: "spa", storage: new InMemoryStorage(), storageNamespace: "component-polling", authApi: {
    refreshSession: async () => ({ kind: "noSession" }), signOut: async () => {},
  } });
  await client.setSession(session("A", 1));
  await client.init();
  fixture.client = client;
  fixture.signOut.mockImplementation(expected => client.signOut(expected));
  root = createRoot(container);
  await act(async () => { root!.render(createElement(DeletionRecovery)); });
}

test("a request nobody answered stops being polled after five minutes, and is still checked on focus", async () => {
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval", "Date"] });
  let asked = 0;
  fixture.answer = async () => { asked++; return null; };
  beginDeletion(sessionStorage, "A", "a".repeat(64));
  await signedInRecovery();
  await act(async () => { await vi.advanceTimersByTimeAsync(4 * 60_000); });
  expect(asked).toBeGreaterThan(40);
  await act(async () => { await vi.advanceTimersByTimeAsync(2 * 60_000); });
  asked = 0;
  await act(async () => { await vi.advanceTimersByTimeAsync(60 * 60_000); });
  expect(asked).toBe(0);
  fixture.answer = async () => ({ status: "deleted", userId: "A" });
  await act(async () => { window.dispatchEvent(new Event("focus")); await vi.advanceTimersByTimeAsync(0); });
  expect(fixture.navigate).toHaveBeenCalledWith("/?deleted=1", { replace: true });
  expect(deletionRequests(sessionStorage)).toEqual([]);
});

test("a deletion confirmed while an older check is waiting is picked up as soon as it ends", async () => {
  let release!: (answer: null) => void;
  fixture.answer = () => new Promise(resolve => { release = resolve; });
  beginDeletion(sessionStorage, "someone-else", "b".repeat(64));
  await signedInRecovery();
  const request = beginDeletion(sessionStorage, "A", "a".repeat(64));
  confirmDeletion(sessionStorage, request, "A");
  window.dispatchEvent(new Event("poddle:deletion"));
  expect(fixture.signOut).not.toHaveBeenCalled();
  fixture.answer = async () => null;
  await act(async () => { release(null); });
  // No five-second wait: the clock hasn't moved.
  await act(async () => {});
  expect(fixture.client!.getAccessToken()).toBeNull();
  expect(fixture.navigate).toHaveBeenCalledWith("/?deleted=1", { replace: true });
});

test("a different active account survives the same held sign-out and receipt retry", async () => {
  const recovery = await heldRecovery("A");
  const b = session("B", 1);
  fixture.status = "active";
  await act(async () => { await recovery.client.setSession(b); });
  await act(async () => { recovery.release(); await recovery.firstFinished; });
  await act(async () => { await vi.advanceTimersByTimeAsync(5_000); });
  expect(recovery.client.getAccessToken()).toBe(b.accessToken);
  expect(recovery.revoked).toEqual([]);
  expect(fixture.signOut).toHaveBeenCalledTimes(1);
  expect(deletionRequests(sessionStorage)).toEqual([]);
  expect(fixture.navigate).not.toHaveBeenCalled();
});
