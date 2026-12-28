import feedbackTest from "@convex-dev/feedback/test";
import { afterEach, describe, expect, test, vi } from "vitest";
import { api, internal } from "../convex/_generated/api";
import { encryptKey } from "../convex/suggestionsActions";
import { PERSONAL_INDEX } from "../convex/accountDeletion";
import { setup } from "./helpers";
import { seedShow } from "./seed";

function world() {
  vi.useFakeTimers();
  const t = setup("leaving@poddle.test");
  feedbackTest.register(t.raw);
  vi.stubEnv("PODDLE_OPEN_SIGNUP", "1");
  return t;
}
async function finish(t: ReturnType<typeof world>, deletionId: string) {
  for (let i = 0; i < 100; i++) {
    const job = await t.run(ctx => ctx.db.get(deletionId as never));
    if (job && "finishedAt" in job && job.finishedAt !== undefined) return;
    await t.raw.mutation(internal.accountDeletion.step, { deletionId: deletionId as never });
  }
  throw new Error("Deletion did not finish");
}
afterEach(() => { vi.useRealTimers(); vi.unstubAllEnvs(); vi.unstubAllGlobals(); });

describe("deletion fences late personal writers", () => {
  test.each([99, 100, 101, 250])("bulk played pages cannot recreate personal rows after deletion (%s episodes)", async count => {
    const t = world();
    const userId = await t.userId();
    const { podcastId } = await seedShow(t, count);
    const args = { userId, podcastId, at: Date.now(), cursor: null };
    await t.raw.mutation(internal.podcasts.markAllPlayedBatch, args);
    const jobs = await t.run(ctx => ctx.db.system.query("_scheduled_functions").collect());
    const continuations = jobs.filter(j => j.name === "podcasts:markAllPlayedBatch").map(j => j.args[0]);
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    for (const continuation of continuations) await t.raw.mutation(internal.podcasts.markAllPlayedBatch, continuation as typeof args);
    await t.raw.mutation(internal.podcasts.markAllPlayedBatch, args); // first-page replay too
    const freshId = await t.raw.mutation(internal.users.createUserApple, { provider: {
      name: "apple", accountId: "apple-return", profile: { id: "apple-return", email: t.email, emailVerified: true },
    } });
    expect(freshId).not.toBe(userId);
    for (const continuation of continuations) await t.raw.mutation(internal.podcasts.markAllPlayedBatch, continuation as typeof args);
    await t.run(async ctx => {
      for (const table of Object.keys(PERSONAL_INDEX) as (keyof typeof PERSONAL_INDEX)[]) {
        expect((await ctx.db.query(table).collect()).filter(r => r.userId === userId), table).toHaveLength(0);
      }
    });
  });

  test("late recommendation transactions and daily work cannot recreate deleted data", async () => {
    const t = world();
    const userId = await t.userId();
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    await t.raw.mutation(internal.suggestions.saveKey, { userId, ciphertext: "old key", ending: "old1" });
    expect(await t.raw.mutation(internal.suggestions.startRefresh, { userId })).toBeNull();
    expect(await t.raw.mutation(internal.suggestions.refreshDue, {})).toBe(0);
    await t.run(async ctx => {
      expect(await ctx.db.query("exaKeys").collect()).toEqual([]);
      expect(await ctx.db.query("suggestions").collect()).toEqual([]);
    });
  });
  test("asking to delete again doesn't start a second chain of steps while the first is running", async () => {
    const t = world();
    const userId = await t.userId();
    const steps = async () => (await t.run(ctx => ctx.db.system.query("_scheduled_functions").collect()))
      .filter(job => job.name.startsWith("accountDeletion") && job.state.kind === "pending").length;
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    expect(await steps()).toBe(1);
    await t.mutation(api.users.deleteAccount, { requestId: "4".repeat(64) });
    await t.raw.mutation(internal.accountDeletion.request, { userId });
    expect(await steps()).toBe(1);
    // It does restart one whose steps have stopped.
    await t.run(async ctx => { for (const job of await ctx.db.system.query("_scheduled_functions").collect()) await ctx.scheduler.cancel(job._id); });
    vi.setSystemTime(Date.now() + 61_000);
    await t.raw.mutation(internal.accountDeletion.request, { userId });
    expect(await steps()).toBe(1);
    // Restarted once, however many times it's asked for before that step has run.
    await t.raw.mutation(internal.accountDeletion.request, { userId });
    expect(await steps()).toBe(1);
    await finish(t, deletionId);
  });

  test("dirty verification stalls instead of claiming success, and retries from the first store", async () => {
    const t = world();
    const userId = await t.userId();
    const { podcastId } = await seedShow(t, 1);
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    // Model a fifth pass with a late row behind the cursor.
    await t.run(async ctx => {
      await ctx.db.patch(deletionId, { stage: "suggestions", passes: 4 });
      expect(await ctx.db.query("subscriptions").withIndex("by_user_podcast", q => q.eq("userId", userId).eq("podcastId", podcastId)).first()).not.toBeNull();
    });
    await t.raw.mutation(internal.accountDeletion.step, { deletionId });
    const stalled = await t.run(ctx => ctx.db.get(deletionId));
    expect(stalled?.state.kind).toBe("stalled");
    expect(stalled?.finishedAt).toBeUndefined();
    vi.advanceTimersByTime(10 * 60_000 + 1);
    expect(await t.raw.mutation(internal.accountDeletion.resumeStalled, {})).toBe(1);
    await finish(t, deletionId);
    expect((await t.run(ctx => ctx.db.get(deletionId)))?.state.kind).toBe("done");
  });

  test("a held recommendation response cannot start another request or affect a fresh account", async () => {
    const t = world();
    const userId = await t.userId();
    vi.stubEnv("PODDLE_KEY_SECRET", "synthetic-regression-key-secret");
    await seedShow(t, 1, { title: "Synthetic A" });
    await seedShow(t, 1, { title: "Synthetic B" });
    await t.raw.mutation(internal.suggestions.saveKey, { userId, ciphertext: encryptKey("synthetic-exa-key-012345"), ending: "2345" });
    const row = await t.run(ctx => ctx.db.query("suggestions").first());
    let release!: () => void;
    const gate = new Promise<void>(resolve => { release = resolve; });
    let entered!: () => void;
    const firstRequest = new Promise<void>(resolve => { entered = resolve; });
    let requests = 0;
    vi.stubGlobal("fetch", vi.fn(async () => {
      if (++requests === 1) { entered(); await gate; }
      return Response.json({ results: [] });
    }));
    const running = t.raw.action(internal.suggestionsActions.refreshFor, { userId, refreshId: row!.refreshId });
    await firstRequest;
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    const freshId = await t.raw.mutation(internal.users.createUserApple, { provider: {
      name: "apple", accountId: "fresh-apple", profile: { id: "fresh-apple", email: t.email, emailVerified: true },
    } });
    await t.raw.mutation(internal.suggestions.saveKey, { userId: freshId, ciphertext: "fresh ciphertext", ending: "new1" });
    const fresh = await t.run(ctx => ctx.db.query("suggestions").withIndex("by_user", q => q.eq("userId", freshId)).first());
    release();
    await running;
    expect(requests).toBe(1);
    expect(await t.run(ctx => ctx.db.query("suggestions").withIndex("by_user", q => q.eq("userId", freshId)).first())).toEqual(fresh);
    expect(await t.raw.query(internal.suggestions.encryptedKey, { userId })).toBeNull();
  });

});
