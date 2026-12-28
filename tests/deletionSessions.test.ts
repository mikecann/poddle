import { createFunctionHandle } from "convex/server";
import feedbackTest from "@convex-dev/feedback/test";
import { exportJWK, generateKeyPair } from "jose";
import { afterEach, beforeAll, describe, expect, test, vi } from "vitest";
import { api, components, internal } from "../convex/_generated/api";
import { setup } from "./helpers";

let signingKey: string;
let jwks: string;
beforeAll(async () => {
  const pair = await generateKeyPair("RS256", { extractable: true });
  const der = Buffer.from(await crypto.subtle.exportKey("pkcs8", pair.privateKey as CryptoKey)).toString("base64");
  signingKey = Buffer.from(`-----BEGIN PRIVATE KEY-----\n${der}\n-----END PRIVATE KEY-----`).toString("base64");
  jwks = JSON.stringify({ keys: [{ ...await exportJWK(pair.publicKey), kid: "test" }] });
});
afterEach(() => { vi.useRealTimers(); vi.unstubAllEnvs(); });
function world() {
  vi.useFakeTimers();
  vi.stubEnv("AUTH_PRIVATE_KEY", signingKey);
  vi.stubEnv("AUTH_JWKS", jwks);
  vi.stubEnv("PODDLE_OPEN_SIGNUP", "1");
  const t = setup();
  feedbackTest.register(t.raw);
  return t;
}
async function signIn(t: ReturnType<typeof world>, providerName: "apple" | "google") {
  const profile = { id: providerName + "-id", email: "returning@poddle.test", emailVerified: true, name: "Listener" };
  const claims = { providerName, providerAccountId: profile.id, profile };
  return await t.run(async ctx => {
    const createUserHandle = providerName === "apple" ? await createFunctionHandle(internal.users.createUserApple) : await createFunctionHandle(internal.users.createUserGoogle);
    const onSignInHandle = providerName === "apple" ? await createFunctionHandle(internal.users.onSignInApple) : await createFunctionHandle(internal.users.onSignInGoogle);
    const existing = await ctx.runQuery(components.auth.public.getUserIdByAccount, { provider: providerName, providerAccountId: profile.id });
    if (existing) return await ctx.runMutation(components.auth.public.signIn, { claims, onSignInHandle, issuer: process.env.CONVEX_SITE_URL! });
    return await ctx.runMutation(components.auth.public.signUp, { claims, createUserHandle, onSignInHandle, issuer: process.env.CONVEX_SITE_URL! });
  });
}

describe("permanent retirement of account credentials", () => {
  test.each(["apple", "google"] as const)("%s: old sessions cannot read/write/refresh after recreation and token expiry", async provider => {
    const t = world();
    const a = await signIn(t, provider);
    const b = await signIn(t, provider);
    const oldPeer = t.raw.withIdentity({ subject: b.userId });
    const deleting = t.raw.withIdentity({ subject: a.userId });
    const requestId = "a".repeat(64);
    const receipt = await deleting.mutation(api.users.deleteAccount, { requestId });
    expect(await oldPeer.query(api.users.accountStatus, {})).toEqual({ status: "deleted", deletionId: receipt.deletionId });
    expect(await t.raw.mutation(api.auth.refreshSession, { refreshToken: b.refreshToken })).toEqual({ kind: "noSession" });
    // No signed-in access is needed to reconcile a lost response after JWT expiry.
    vi.advanceTimersByTime(65_000);
    expect(await t.raw.query(api.users.deletionReceipt, { requestId })).toEqual({ status: "deleted", deletionId: receipt.deletionId, userId: a.userId });
    const fresh = await signIn(t, provider);
    expect(fresh.userId).not.toBe(a.userId);
    const active = t.raw.withIdentity({ subject: fresh.userId });
    await active.mutation(api.settings.updateGlobal, { patch: { skipForwardSeconds: 73 }, at: Date.now() });
    expect(await oldPeer.query(api.users.me, {})).toBeNull();
    await expect(oldPeer.query(api.settings.getGlobal, {})).rejects.toThrow(/accountDeleted/);
    await expect(oldPeer.mutation(api.settings.updateGlobal, { patch: { skipForwardSeconds: 91 }, at: Date.now() })).rejects.toThrow(/accountDeleted/);
    expect(await t.raw.mutation(api.auth.refreshSession, { refreshToken: a.refreshToken })).toEqual({ kind: "noSession" });
    expect(await deleting.mutation(api.users.deleteAccount, { requestId })).toEqual(receipt);
    expect((await active.query(api.settings.getGlobal, {})).skipForwardSeconds).toBe(73);
  });

  test.each([["apple", "google"], ["google", "apple"]] as const)("delete via %s, return via %s then original provider: one fresh account", async (original, other) => {
    const t = world();
    const old = await signIn(t, original);
    await t.raw.withIdentity({ subject: old.userId }).mutation(api.users.deleteAccount, {});
    const otherLogin = await signIn(t, other);
    const originalLogin = await signIn(t, original);
    expect(originalLogin.userId).toBe(otherLogin.userId);
    expect(originalLogin.userId).not.toBe(old.userId);
    const activeRows = await t.run(async ctx => (await ctx.db.query("users").collect()).filter(u => u.email === "returning@poddle.test" && u.deletedAt === undefined));
    expect(activeRows).toHaveLength(1);
    expect(await t.raw.mutation(api.auth.refreshSession, { refreshToken: old.refreshToken })).toEqual({ kind: "noSession" });
  });

  test("deletion receipt capability cannot be reused to delete another user", async () => {
    const t = world();
    const first = await t.userId();
    const requestId = "b".repeat(64);
    await t.raw.withIdentity({ subject: first }).mutation(api.users.deleteAccount, { requestId });
    const second = t.as("other@poddle.test");
    await expect(second.mutation(api.users.deleteAccount, { requestId })).rejects.toThrow(/badRequestId/);
    expect(await second.query(api.users.me, {})).not.toBeNull();
    expect(await t.raw.query(api.users.deletionReceipt, { requestId: "c".repeat(64) })).toBeNull();
  });

  test("a queued deletion cannot retire the next signed-in account", async () => {
    const t = world();
    const owner = await t.userId();
    const other = t.as("other@poddle.test");
    await expect(other.mutation(api.users.deleteAccount, { expectedUserId: owner, requestId: "9".repeat(64) })).rejects.toThrow(/accountChanged/);
    expect(await other.query(api.users.me, {})).not.toBeNull();
    expect(await t.query(api.users.me, {})).not.toBeNull();
    expect(await t.run(ctx => ctx.db.query("accountDeletions").collect())).toEqual([]);
  });
  test("merged provider aliases stay retired and their pre-existing rows are swept", async () => {
    const t = world();
    const owner = await t.userId();
    const alias = await t.run(async ctx => {
      const alias = await ctx.db.insert("users", { mergedInto: owner, email: "alias@poddle.test" });
      await ctx.db.insert("globalSettings", { userId: alias, fieldTimes: {}, updatedAt: 1 });
      return alias;
    });
    const caller = t.raw.withIdentity({ subject: alias });
    const requestId = "d".repeat(64);
    const first = await caller.mutation(api.users.deleteAccount, { requestId });
    expect(await caller.mutation(api.users.deleteAccount, { requestId })).toEqual(first);
    expect(await caller.query(api.users.me, {})).toBeNull();
    expect(await caller.query(api.users.accountStatus, {})).toEqual({ status: "deleted", deletionId: expect.any(String) });
    const jobs = await t.run(ctx => ctx.db.query("accountDeletions").collect());
    expect(jobs.map(j => j.userId).sort()).toEqual([alias, owner].sort());
    for (const job of jobs) await t.raw.mutation(internal.accountDeletion.step, { deletionId: job._id });
    expect(await t.run(ctx => ctx.db.query("globalSettings").collect())).toEqual([]);
    const fresh = await signIn(t, "apple");
    expect([owner, alias]).not.toContain(fresh.userId);
    expect(await caller.query(api.users.me, {})).toBeNull();
  });

  test.each([false, true])("every deleting device can reconcile its own capability (old client first=%s)", async oldClient => {
    const t = world();
    const requestId = "e".repeat(64);
    const first = await t.mutation(api.users.deleteAccount, oldClient ? {} : { requestId });
    const secondId = "f".repeat(64);
    const thirdId = "1".repeat(64);
    expect(await t.mutation(api.users.deleteAccount, { requestId: secondId })).toEqual(first);
    expect(await t.mutation(api.users.deleteAccount, { requestId: thirdId })).toEqual(first);
    vi.advanceTimersByTime(65_000);
    for (const id of [secondId, thirdId, ...(oldClient ? [] : [requestId])]) {
      expect(await t.raw.query(api.users.deletionReceipt, { requestId: id })).toMatchObject({ deletionId: first.deletionId, status: "deleted" });
    }
  });

  test("a legacy account revived before rollout starts a new deletion job", async () => {
    const t = world();
    const userId = await t.userId();
    const historical = await t.run(ctx => ctx.db.insert("accountDeletions", {
      userId, state: { kind: "done" }, stateTimers: [], requestedAt: 1, stage: "done", passes: 1,
      deletedRows: 7, lastStepAt: 1, finishedAt: 1,
    }));
    await t.mutation(api.settings.updateGlobal, { patch: { skipForwardSeconds: 77 }, at: Date.now() });
    const { deletionId } = await t.mutation(api.users.deleteAccount, { requestId: "2".repeat(64) });
    expect(deletionId).not.toBe(historical);
    await t.raw.mutation(internal.accountDeletion.step, { deletionId });
    expect(await t.run(ctx => ctx.db.query("globalSettings").collect())).toEqual([]);
    const latest = await t.run(ctx => ctx.db.get(deletionId));
    expect(latest?.state).toMatchObject({ kind: "done", verifiedAt: expect.any(Number) });
    expect(await t.mutation(api.users.deleteAccount, { requestId: "3".repeat(64) })).toEqual({ deletionId });
    expect((await t.raw.query(api.users.deletionReceipt, { requestId: "3".repeat(64) }))?.deletionId).toBe(deletionId);
  });

  test.each(["apple", "google"] as const)("migration re-verifies old completed %s deletions and retires their real auth bindings", async provider => {
    const t = world();
    const old = await signIn(t, provider);
    const oldId = await t.run(async ctx => ctx.db.normalizeId("users", old.userId));
    if (!oldId) throw new Error("Missing fixture user");
    const historical = await t.run(async ctx => {
      await ctx.db.patch(oldId, { deletedAt: Date.now(), email: undefined, emailVerified: undefined, name: undefined });
      return await ctx.db.insert("accountDeletions", {
        userId: oldId, state: { kind: "done" }, stateTimers: [], requestedAt: 1, stage: "done", passes: 1,
        deletedRows: 17, lastStepAt: 1, finishedAt: 1,
      });
    });
    await expect(signIn(t, provider)).rejects.toThrow(/accountDeleting/);
    await t.raw.mutation(internal.deletionBackfill.reverifyLegacy, { cursor: null });
    const repair = await t.run(ctx => ctx.db.query("accountDeletions").withIndex("by_user", q => q.eq("userId", oldId)).order("desc").first());
    expect(repair?._id).not.toBe(historical);
    await t.raw.mutation(internal.accountDeletion.step, { deletionId: repair!._id });
    const jobsBeforeRepeat = await t.run(ctx => ctx.db.query("accountDeletions").collect());
    await t.raw.mutation(internal.deletionBackfill.reverifyLegacy, { cursor: null });
    expect(await t.run(ctx => ctx.db.query("accountDeletions").collect())).toEqual(jobsBeforeRepeat);
    expect(await t.raw.mutation(api.auth.refreshSession, { refreshToken: old.refreshToken })).toEqual({ kind: "noSession" });
    const fresh = await signIn(t, provider);
    const other = await signIn(t, provider === "apple" ? "google" : "apple");
    expect(fresh.userId).not.toBe(old.userId);
    expect(other.userId).toBe(fresh.userId);
  });

  test("someone who deleted and came back before the rollout keeps their account, not the phones from before", async () => {
    const t = world();
    const oldPhone = await signIn(t, "apple");
    const oldTablet = await signIn(t, "google");
    const { userId, alias } = await t.run(async ctx => {
      const userId = ctx.db.normalizeId("users", oldPhone.userId)!;
      return { userId, alias: await ctx.db.insert("users", { mergedInto: userId }) };
    });
    expect(oldTablet.userId).toBe(userId);
    const aliasSession = await t.run(ctx => createFunctionHandle(internal.users.onSignInApple).then(onSignInHandle => createFunctionHandle(internal.users.createUserApple).then(createUserHandle =>
      ctx.runMutation(components.auth.public.signUp, { claims: { providerName: "apple", providerAccountId: "merged-apple", profile: { id: "merged-apple", email: "returning@poddle.test", emailVerified: true } }, createUserHandle, onSignInHandle, issuer: process.env.CONVEX_SITE_URL! }))));
    expect(aliasSession.userId).toBe(userId);
    vi.advanceTimersByTime(60_000);
    // The old version finished the deletion, then gave the same id back when they signed in again.
    await t.run(ctx => ctx.db.insert("accountDeletions", {
      userId, state: { kind: "done" }, stateTimers: [], requestedAt: Date.now(), stage: "done", passes: 1, deletedRows: 7, lastStepAt: Date.now(), finishedAt: Date.now(),
    }));
    vi.advanceTimersByTime(60_000);
    const back = await signIn(t, "apple");
    expect(back.userId).toBe(userId);
    const staying = await t.run(async ctx => {
      const onSignInHandle = await createFunctionHandle(internal.users.onSignInApple);
      const createUserHandle = await createFunctionHandle(internal.users.createUserApple);
      const profile = { id: "staying-apple", email: "staying@poddle.test", emailVerified: true };
      return await ctx.runMutation(components.auth.public.signUp, { claims: { providerName: "apple", providerAccountId: profile.id, profile }, createUserHandle, onSignInHandle, issuer: process.env.CONVEX_SITE_URL! });
    });

    expect(await t.raw.mutation(internal.deletionBackfill.reverifyLegacy, { cursor: null })).toMatchObject({ done: true });
    for (const old of [oldPhone, oldTablet, aliasSession]) {
      expect(await t.raw.mutation(api.auth.refreshSession, { refreshToken: old.refreshToken })).toEqual({ kind: "noSession" });
    }
    for (const kept of [back, staying]) {
      expect(await t.raw.mutation(api.auth.refreshSession, { refreshToken: kept.refreshToken })).toMatchObject({ kind: "rotated" });
    }
    expect((await signIn(t, "apple")).userId).toBe(userId);
    expect(await t.raw.query(api.users.isDeleted, { userId })).toBe(false);
    expect(await t.raw.query(api.users.isDeleted, { userId: alias })).toBe(false);
  });

  test("ending the sessions from before a deletion takes a page at a time and leaves later ones", async () => {
    const t = world();
    const first = await signIn(t, "apple");
    await signIn(t, "apple");
    await signIn(t, "apple");
    vi.advanceTimersByTime(1_000);
    const before = Date.now();
    vi.advanceTimersByTime(1_000);
    const later = await signIn(t, "apple");
    const removed: number[] = [];
    do removed.push(await t.raw.mutation(components.auth.accountDeletion.endSessionsBefore, { userId: first.userId, before, limit: 4 })); while (removed.at(-1) === 4);
    // Three sessions, each with one refresh token.
    expect(removed).toEqual([4, 2]);
    expect(await t.raw.mutation(api.auth.refreshSession, { refreshToken: later.refreshToken })).toMatchObject({ kind: "rotated" });
  });

  test("a phone with no working session can ask whether an account it holds was deleted", async () => {
    const t = world();
    const old = await signIn(t, "apple");
    const alias = await t.run(ctx => ctx.db.insert("users", { mergedInto: ctx.db.normalizeId("users", old.userId)! }));
    const staying = await t.as("staying@poddle.test").userId();
    const ask = (userId: string) => t.raw.query(api.users.isDeleted, { userId });
    expect(await ask(old.userId)).toBe(false);
    const { deletionId } = await t.raw.withIdentity({ subject: old.userId }).mutation(api.users.deleteAccount, {});
    // Straight away, once the deletion's finished, and after they've signed up again.
    expect([await ask(old.userId), await ask(alias)]).toEqual([true, true]);
    await t.raw.mutation(internal.accountDeletion.step, { deletionId });
    const fresh = await signIn(t, "apple");
    expect([await ask(old.userId), await ask(alias)]).toEqual([true, true]);
    for (const id of [fresh.userId, staying, "not an id", ""]) expect(await ask(id)).toBe(false);
    expect((await t.raw.withIdentity({ subject: alias }).query(api.users.accountStatus, {}))?.deletionId).toBe(deletionId);
  });

  test("a legacy unscrubbed alias of a retired owner cannot sign in, restore profile data, or write", async () => {
    const t = world();
    const owner = await t.userId();
    const alias = await t.run(async ctx => {
      await ctx.db.patch(owner, { deletedAt: 1, email: undefined, emailVerified: undefined });
      return await ctx.db.insert("users", { mergedInto: owner });
    });
    const peer = t.raw.withIdentity({ subject: alias });
    await expect(peer.query(api.settings.getGlobal, {})).rejects.toThrow(/accountDeleted/);
    await expect(t.raw.mutation(internal.users.onSignInApple, { userId: alias, provider: {
      name: "apple", accountId: "legacy-alias", profile: { id: "legacy-alias", email: "retained@poddle.test", emailVerified: true, name: "Must not return" },
    } })).rejects.toThrow(/accountDeleting/);
    expect((await t.run(ctx => ctx.db.get(alias)))?.email).toBeUndefined();
    await t.raw.mutation(internal.deletionBackfill.reverifyLegacy, { cursor: null });
    expect((await t.run(ctx => ctx.db.get(alias)))?.deletedAt).toBe(1);
    const jobs = await t.run(ctx => ctx.db.query("accountDeletions").collect());
    expect(jobs.map(job => job.userId).sort()).toEqual([owner, alias].sort());
  });

});
