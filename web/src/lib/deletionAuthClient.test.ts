import { AuthClient, InMemoryStorage } from "@convex-dev/auth/browser";
import { expect, test } from "vitest";

const session = (userId: string) => ({ userId, accessToken: userId, refreshToken: `refresh-${userId}`, accessTokenExpiresAt: 9e15, refreshTokenExpiresAt: 9e15 });

function sharedClient(disk: InMemoryStorage, revoked: string[], signOut?: (token: string) => Promise<void>) {
  return new AuthClient({ mode: "spa", storage: disk, storageNamespace: "deletion-cross-tab", authApi: {
    refreshSession: async () => ({ kind: "noSession" }),
    signOut: async token => { revoked.push(token); await signOut?.(token); },
  } });
}

test("a stale tab cannot revoke or remove the newer session already in shared storage", async () => {
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  const first = sharedClient(disk, revoked);
  await first.setSession(session("A"));
  await first.init();
  const second = sharedClient(disk, revoked);
  await second.init();
  await second.setSession(session("B"));
  // No storage event reaches the first client, as when another tab's event is delayed.
  expect(first.getAccessToken()).toBe("A");
  await first.signOut("A");
  expect(revoked).toEqual([]);
  const restarted = sharedClient(disk, revoked);
  await restarted.init();
  expect(restarted.getAccessToken()).toBe("B");
  first.dispose(); second.dispose(); restarted.dispose();
});

test("a newer cross-tab sign-in during revocation survives even before its storage event", async () => {
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  let entered!: () => void, release!: () => void;
  const started = new Promise<void>(resolve => { entered = resolve; });
  const held = new Promise<void>(resolve => { release = resolve; });
  const first = sharedClient(disk, revoked, async () => { entered(); await held; });
  await first.setSession(session("A"));
  await first.init();
  const second = sharedClient(disk, revoked);
  await second.init();
  const pending = first.signOut("A");
  await started;
  await second.setSession(session("B"));
  expect(first.getAccessToken()).toBe("A");
  release();
  await pending;
  expect(revoked).toEqual(["refresh-A"]);
  const restarted = sharedClient(disk, revoked);
  await restarted.init();
  expect(restarted.getAccessToken()).toBe("B");
  first.dispose(); second.dispose(); restarted.dispose();
});

test("an old deletion sign-out cannot revoke or clear the newly signed-in account", async () => {
  const disk = new InMemoryStorage();
  const revoked: string[] = [];
  let release!: () => void;
  let entered!: () => void;
  const started = new Promise<void>(resolve => { entered = resolve; });
  const gate = new Promise<void>(resolve => { release = resolve; });
  const client = new AuthClient({ mode: "spa", storage: disk, storageNamespace: "deletion-regression", authApi: {
    refreshSession: async () => ({ kind: "noSession" }),
    signOut: async token => { revoked.push(token); entered(); await gate; },
  } });
  await client.setSession(session("A"));
  const oldSignOut = client.signOut("A");
  await started;
  await client.setSession(session("B"));
  release();
  await oldSignOut;
  expect(client.getAccessToken()).toBe("B");
  await client.signOut("A");
  expect(revoked).toEqual(["refresh-A"]);
  expect(client.getAccessToken()).toBe("B");
  const relaunched = new AuthClient({ mode: "spa", storage: disk, storageNamespace: "deletion-regression", authApi: {
    refreshSession: async () => ({ kind: "noSession" }), signOut: async () => {},
  } });
  await relaunched.init();
  expect(relaunched.getAccessToken()).toBe("B");
  relaunched.dispose();
});
