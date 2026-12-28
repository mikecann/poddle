// @vitest-environment jsdom
import { AuthClient, InMemoryStorage } from "@convex-dev/auth/browser";
import { UnsecuredJWT } from "jose";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { App } from "../App";
import { beginDeletion, deletionRequests } from "./deletionRecovery";
import { navigate } from "./router";

const fixture = vi.hoisted(() => ({
  client: undefined as AuthClient | undefined,
  signOut: vi.fn<(expected?: string) => Promise<void>>(),
  deleteAccount: vi.fn(),
  receipt: false,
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
    useMutation: () => fixture.deleteAccount,
  };
});
vi.mock("convex/browser", () => ({
  ConvexHttpClient: class {
    setAuth() {}
    async query() { return fixture.receipt ? { userId: "A", status: "deleted" } : null; }
  },
}));
vi.mock("./convexUrl", () => ({ convexUrl: () => "https://deletion-test.convex.cloud" }));
vi.mock("../pages/MePage", async () => {
  const { DeleteAccount } = await import("../components/DeleteAccount");
  return { MePage: () => createElement(DeleteAccount, { userId: "A" as never, onLeaving: () => {} }) };
});
vi.mock("../pages/HomePage", () => ({ HomePage: ({ deleted }: { deleted: boolean }) => createElement("h1", null, deleted ? "Your account's deleted" : "Poddle home") }));
vi.mock("../pages/EpisodePage", () => ({ EpisodePage: () => null }));
vi.mock("../pages/ShowPage", () => ({ ShowPage: () => null }));
vi.mock("../pages/PrivacyPage", () => ({ PrivacyPage: () => null }));
vi.mock("../pages/SupportPage", () => ({ SupportPage: () => null }));

let root: Root | undefined;
let container: HTMLDivElement;
const environment = globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean };
beforeEach(async () => {
  environment.IS_REACT_ACT_ENVIRONMENT = true;
  vi.useFakeTimers({ toFake: ["setTimeout", "clearTimeout", "setInterval", "clearInterval"] });
  vi.clearAllMocks();
  vi.spyOn(window, "scrollTo").mockImplementation(() => {});
  sessionStorage.clear();
  history.replaceState(null, "", "/me");
  fixture.receipt = false;
  container = document.createElement("div");
  document.body.append(container);
  const client = new AuthClient({ mode: "spa", storage: new InMemoryStorage(), storageNamespace: "app-recovery", authApi: {
    refreshSession: async () => ({ kind: "noSession" }), signOut: async () => {},
  } });
  await client.setSession({ userId: "A", accessToken: new UnsecuredJWT({}).setSubject("A").encode(), refreshToken: "refresh-A", accessTokenExpiresAt: 9e15, refreshTokenExpiresAt: 9e15 });
  await client.init();
  fixture.client = client;
  fixture.signOut.mockImplementation(expected => client.signOut(expected));
});
afterEach(async () => {
  await act(async () => { root?.unmount(); });
  root = undefined;
  fixture.client?.dispose();
  fixture.client = undefined;
  container.remove();
  vi.restoreAllMocks();
  vi.useRealTimers();
  delete environment.IS_REACT_ACT_ENVIRONMENT;
});

async function renderApp() {
  root = createRoot(container);
  await act(async () => { root!.render(createElement(App)); });
}

async function click(label: string) {
  const button = Array.from(container.querySelectorAll("button")).find(b => b.textContent === label)!;
  expect(button).toBeDefined();
  await act(async () => { button.click(); });
}

async function recovered() {
  await act(async () => { await vi.advanceTimersByTimeAsync(5_000); });
  expect(fixture.signOut).toHaveBeenCalled();
  expect(fixture.client!.getAccessToken()).toBeNull();
  expect(deletionRequests(sessionStorage)).toEqual([]);
  expect(location.pathname + location.search).toBe("/?deleted=1");
  expect(container.textContent).toContain("Your account's deleted");
}

test("leaving /me before the deletion reply still signs out from the home page", async () => {
  let resolve!: () => void;
  fixture.deleteAccount.mockImplementation(() => new Promise<void>(done => { resolve = done; }));
  await renderApp();
  await click("Delete account"); await click("Continue"); await click("Delete my account");
  expect(deletionRequests(sessionStorage)).toHaveLength(1);
  await act(async () => { navigate("/"); });
  expect(container.textContent).toContain("Poddle home");
  await act(async () => { resolve(); });
  await recovered();
});

test.each(["/", "/s/a-show", "/e/an-episode", "/privacy"])("reload on %s reconciles an uncertain deletion", async path => {
  beginDeletion(sessionStorage, "A", "a".repeat(64));
  fixture.receipt = true;
  history.replaceState(null, "", path);
  await renderApp();
  await recovered();
});
