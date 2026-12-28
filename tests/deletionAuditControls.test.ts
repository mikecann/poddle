import feedbackTest from "@convex-dev/feedback/test";
import { afterEach, describe, expect, test, vi } from "vitest";
import { api, components, internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { PERSONAL_INDEX, STALL_MS, startDeletion } from "../convex/accountDeletion";
import { setup, type T } from "./helpers";
import { seedShow } from "./seed";

// Preserved controls from the 22 November account-deletion audit. All users,
// imports and feed deliveries are synthetic; no scheduled network work runs.
function world() {
  vi.useFakeTimers();
  vi.setSystemTime(new Date("2026-11-22T04:00:00Z"));
  vi.stubEnv("CONVEX_SITE_URL", "http://127.0.0.1:3451");
  vi.stubEnv("CONVEX_CLOUD_URL", "http://127.0.0.1:3450");
  vi.stubEnv("PODDLE_E2E", "1");
  vi.stubGlobal("fetch", vi.fn(() => { throw new Error("Deletion controls forbid external fetches"); }));
  const t = setup("leaving@poddle.test");
  feedbackTest.register(t.raw);
  return t;
}

afterEach(() => {
  vi.clearAllTimers();
  vi.useRealTimers();
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

async function finish(t: T, deletionId: Id<"accountDeletions">) {
  for (let i = 0; i < 100; i++) {
    const deletion = await t.run(ctx => ctx.db.get(deletionId));
    if (deletion?.finishedAt !== undefined) return deletion;
    await t.raw.mutation(internal.accountDeletion.step, { deletionId });
  }
  throw new Error("Deletion did not finish");
}

async function expectNoPersonalRows(t: T) {
  const userId = await t.userId();
  await t.run(async ctx => {
    for (const table of Object.keys(PERSONAL_INDEX) as (keyof typeof PERSONAL_INDEX)[]) {
      expect((await ctx.db.query(table).collect()).filter(row => row.userId === userId), table).toEqual([]);
    }
  });
}

async function batch(t: T) {
  const storageId = await t.run(ctx => ctx.storage.store(new Blob(["<opml><body/></opml>"])));
  return await t.raw.mutation(internal.overcastImport.createBatch, { userId: await t.userId(), assumedSpeed: 2, storageId });
}

const feed = (i = 1) => ({
  overcastId: i, title: `Synthetic ${i}`, feedUrl: `https://feed-${i}.poddle.test/rss`, subscribed: true, notifications: true,
  episodes: [{ overcastId: i, title: `Private history ${i}`, played: true, userDeleted: false }],
});
const begin = (t: T, batchId: Id<"importBatches">) => t.raw.mutation(internal.overcastImport.beginFetching, {
  batchId, playlists: [], upNextPlan: { leadingEpisodeIds: [], priorityPodcastIds: [], newestFirst: true },
});

describe("account deletion with in-flight imports and shared feeds", () => {
  test.each([499, 500, 501, 1000, 1001])("removes every scratch stage across the %i-row page boundary", async n => {
    const t = world();
    const { podcastId, episodeIds } = await seedShow(t, 1);
    const batchId = await batch(t);
    await t.run(async ctx => {
      for (let i = 0; i < n; i++) {
        await ctx.db.insert("importItems", { batchId, podcastId, title: "Synthetic", overcastId: i, played: false, userDeleted: false });
        await ctx.db.insert("importQueue", { batchId, podcastId, state: { kind: "waiting", notBefore: 0, busyCount: 0 } });
        await ctx.db.insert("importUpNext", { batchId, podcastId, episodeId: episodeIds[0]!, at: i });
      }
    });
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    const deletion = await finish(t, deletionId);
    expect(deletion.deletedRows).toBe(n * 3 + 2); // subscription + each scratch stage + batch
    for (const table of ["importItems", "importQueue", "importUpNext", "importBatches"] as const) {
      expect(await t.run(ctx => ctx.db.query(table).collect()), table).toEqual([]);
    }
    await expectNoPersonalRows(t);
  });

  test("saved parsing and fetching timer deliveries cannot restart a purged import", async () => {
    const t = world();
    const parsing = await batch(t);
    const fetching = await batch(t);
    await begin(t, fetching);
    const timers = await t.run(async ctx => {
      const batches = [await ctx.db.get(parsing), await ctx.db.get(fetching)];
      return await Promise.all(batches.flatMap(row => row?.stateTimers ?? []).map(async timer => ({
        ...timer, args: (await ctx.db.system.get(timer.job))!.args[0],
      })));
    });
    expect(timers.map(timer => timer.event).sort()).toEqual(["CHECK", "READ_STALLED"]);
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    for (const timer of timers) {
      // A stale delivery is harmless even if it was already in flight when cancelled.
      vi.setSystemTime(timer.dueAt);
      expect(await t.raw.mutation(internal.machines.deliver, timer.args as never)).toMatchObject({ status: "skipped" });
    }
    await expectNoPersonalRows(t);
    const history = await t.raw.query(components.stateMachines.lib.list, {
      machine: "importBatch", subject: parsing, paginationOpts: { cursor: null, numItems: 100 },
    });
    expect(history.page.length).toBeGreaterThan(0); // only opaque machine history is retained
  });

  test("parse chunks delivered during or after the sweep leave no personal rows", async () => {
    const t = world();
    const batchId = await batch(t);
    const userId = await t.userId();
    await t.run(async ctx => {
      for (let i = 0; i < 500; i++) {
        await ctx.db.insert("libraryEvents", { userId, eventId: `e${i}`, type: "completed", at: i, updatedAt: i });
      }
    });
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await t.raw.mutation(internal.accountDeletion.step, { deletionId });
    await t.raw.mutation(internal.overcastImport.stageFeeds, { batchId, feeds: [feed()] });
    await finish(t, deletionId);
    await t.raw.mutation(internal.overcastImport.stageFeeds, { batchId, feeds: [feed(2)] });
    await expectNoPersonalRows(t);
    expect((await t.run(ctx => ctx.db.query("feedStates").collect())).every(row => !row.active)).toBe(true);
  });

  test("late import fetch reports, matching and worker restarts are harmless after deletion", async () => {
    const t = world();
    const batchId = await batch(t);
    await t.raw.mutation(internal.overcastImport.stageFeeds, { batchId, feeds: [feed()] });
    await begin(t, batchId);
    const claim = await t.raw.mutation(internal.overcastImport.claimFetches, { batchId, count: 6, worker: 1 });
    const row = claim.rows[0]!;
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    await t.raw.mutation(internal.overcastImport.feedFetched, { batchId, rowId: row.rowId, claimedAt: row.claimedAt, ok: true });
    await t.raw.mutation(internal.overcastImport.feedBusy, { batchId, rowId: row.rowId, claimedAt: row.claimedAt });
    expect(await t.raw.mutation(internal.overcastImport.matchPodcast, { batchId, rowId: row.rowId })).toBe(true);
    await t.raw.action(internal.importActions.processBatch, { batchId, worker: 1 });
    await expectNoPersonalRows(t);
  });

  test("a paused shared feed fetch still serves the staying subscriber", async () => {
    const t = world();
    const staying = t.as("staying@poddle.test");
    const { podcastId } = await seedShow(t, 1);
    const stayingId = await staying.userId();
    await t.run(ctx => ctx.db.insert("subscriptions", {
      userId: stayingId, podcastId, subscribed: true, subscriptionUpdatedAt: 1, addedAt: 1, updatedAt: 1,
    }));
    const lease = (await t.raw.mutation(internal.feeds.claimFetch, { podcastId }))!.lease;
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    await t.raw.mutation(internal.feeds.ingestEpisodes, {
      podcastId, lease, mode: "normal", isFirstChunk: true,
      episodes: [{ title: "New synthetic", guid: "new", enclosureUrl: "https://media.poddle.test/new.mp3", transcripts: [], pubDate: Date.now() }],
    });
    await t.raw.mutation(internal.feeds.recordFetch, { podcastId, lease, status: 200, changed: true });
    await expectNoPersonalRows(t);
    expect(await staying.query(api.queue.upNext, {})).toHaveLength(1);
    expect((await t.run(ctx => ctx.db.query("feedStates").first()))?.active).toBe(true);
  });

  test("a sole subscriber's late feed fetch only keeps shared catalogue data", async () => {
    const t = world();
    const { podcastId } = await seedShow(t, 1);
    const lease = (await t.raw.mutation(internal.feeds.claimFetch, { podcastId }))!.lease;
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    await t.raw.mutation(internal.feeds.ingestEpisodes, {
      podcastId, lease, mode: "normal", isFirstChunk: true,
      episodes: [{ title: "Late synthetic", guid: "late", enclosureUrl: "https://media.poddle.test/late.mp3", transcripts: [], pubDate: Date.now() }],
    });
    await t.raw.mutation(internal.feeds.recordFetch, { podcastId, lease, status: 200, changed: true });
    await expectNoPersonalRows(t);
    expect((await t.run(ctx => ctx.db.query("feedStates").first()))?.active).toBe(false);
    expect(await t.run(ctx => ctx.db.query("episodes").collect())).toHaveLength(2);
  });

  test("another person's active import is preserved and can finish", async () => {
    const t = world();
    const staying = t.as("staying@poddle.test");
    const leavingBatch = await batch(t);
    await t.raw.mutation(internal.overcastImport.stageFeeds, { batchId: leavingBatch, feeds: [feed(10)] });
    const stayingBatch = await batch(staying);
    await staying.raw.mutation(internal.overcastImport.stageFeeds, { batchId: stayingBatch, feeds: [feed(20)] });
    await begin(staying, stayingBatch);
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    expect(await t.run(ctx => ctx.db.query("importItems").collect())).toHaveLength(1);
    const claim = await staying.raw.mutation(internal.overcastImport.claimFetches, { batchId: stayingBatch, count: 6, worker: 1 });
    const row = claim.rows[0]!;
    await staying.raw.mutation(internal.overcastImport.feedFetched, { batchId: stayingBatch, rowId: row.rowId, claimedAt: row.claimedAt, ok: false });
    await staying.raw.mutation(internal.overcastImport.matchPodcast, { batchId: stayingBatch, rowId: row.rowId });
    expect(await staying.raw.mutation(internal.overcastImport.finishBatch, { batchId: stayingBatch })).toBe(true);
    expect((await t.run(ctx => ctx.db.get(stayingBatch)))?.state.kind).toBe("done");
    await expectNoPersonalRows(t);
  });

  test("a page of stalled deletions cannot starve the next account", async () => {
    const t = world();
    await t.run(async ctx => {
      for (let i = 0; i < 51; i++) {
        const userId = await ctx.db.insert("users", { deletedAt: 1 });
        const deletionId = await startDeletion(ctx, userId);
        await ctx.db.patch(deletionId, { lastStepAt: Date.now() - STALL_MS - 1 });
      }
    });
    expect(await t.raw.mutation(internal.accountDeletion.resumeStalled, {})).toBe(50);
    expect(await t.raw.mutation(internal.accountDeletion.resumeStalled, {})).toBe(1);
    expect(await t.raw.mutation(internal.accountDeletion.resumeStalled, {})).toBe(0);
  });

  test("late suggestion results and timeouts cannot restore deleted rows or push targets", async () => {
    const t = world();
    const userId = await t.userId();
    const refreshId = (await t.raw.mutation(internal.suggestions.startRefresh, { userId }))!;
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finish(t, deletionId);
    await t.raw.mutation(internal.suggestions.finishRefresh, { userId, refreshId, picks: [] });
    await t.raw.mutation(internal.suggestions.expireRefresh, { userId, refreshId });
    await expectNoPersonalRows(t);
    expect(await t.raw.query(internal.devices.pushTargets, { userId })).toEqual([]);
  });
  test("imports stop at the account fence before the sweep reaches their batches", async () => {
    const t = world();
    const parsing = await batch(t);
    const fetching = await batch(t);
    await t.raw.mutation(internal.overcastImport.stageFeeds, { batchId: fetching, feeds: [feed(31), feed(32)] });
    await begin(t, fetching);
    const claim = await t.raw.mutation(internal.overcastImport.claimFetches, { batchId: fetching, count: 2, worker: 1 });
    const first = claim.rows[0]!;
    const second = claim.rows[1]!;
    await t.raw.mutation(internal.overcastImport.feedFetched, { batchId: fetching, rowId: first.rowId, claimedAt: first.claimedAt, ok: false });
    const before = await t.run(async ctx => ({
      queue: await ctx.db.query("importQueue").collect(), items: await ctx.db.query("importItems").collect(),
      subscriptions: await ctx.db.query("subscriptions").collect(), batch: await ctx.db.get(fetching),
    }));
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    expect(await t.raw.query(internal.overcastImport.getBatch, { batchId: fetching })).toBeNull();
    expect(await t.raw.mutation(internal.overcastImport.claimFetches, { batchId: fetching, count: 2, worker: 1 })).toEqual({ stale: true, rows: [] });
    expect(await t.raw.mutation(internal.overcastImport.claimMatches, { batchId: fetching, count: 2 })).toEqual([]);
    await t.raw.mutation(internal.overcastImport.stageFeeds, { batchId: parsing, feeds: [feed(33)] });
    await t.raw.mutation(internal.overcastImport.feedFetched, { batchId: fetching, rowId: second.rowId, claimedAt: second.claimedAt, ok: false });
    await t.raw.mutation(internal.overcastImport.feedBusy, { batchId: fetching, rowId: second.rowId, claimedAt: second.claimedAt });
    expect(await t.raw.mutation(internal.overcastImport.matchPodcast, { batchId: fetching, rowId: first.rowId })).toBe(true);
    const after = await t.run(async ctx => ({
      queue: await ctx.db.query("importQueue").collect(), items: await ctx.db.query("importItems").collect(),
      subscriptions: await ctx.db.query("subscriptions").collect(), batch: await ctx.db.get(fetching),
    }));
    expect(after).toEqual(before);
    await finish(t, deletionId);
    await expectNoPersonalRows(t);
  });

  test("feed fan-out and queued pushes skip a retired owner before subscriptions or devices are swept", async () => {
    const t = world();
    const userId = await t.userId();
    const { podcastId } = await seedShow(t, 1);
    await t.mutation(api.devices.register, { deviceId: "old-device", name: "Old phone", platform: "iOS", apnsToken: "synthetic-token" });
    const lease = (await t.raw.mutation(internal.feeds.claimFetch, { podcastId }))!.lease;
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    expect(await t.run(ctx => ctx.db.query("devices").collect())).toHaveLength(1);
    expect(await t.raw.query(internal.devices.pushTargets, { userId })).toEqual([]);
    const result = await t.raw.mutation(internal.feeds.ingestEpisodes, {
      podcastId, lease, mode: "normal", isFirstChunk: true,
      episodes: [{ title: "Late", guid: "late-before-sweep", enclosureUrl: "https://media.poddle.test/late.mp3", transcripts: [], pubDate: Date.now() }],
    });
    expect(result.created).toBe(1);
    expect(result.ruled).toEqual([]);
    await t.run(async ctx => {
      for (const table of ["queueItems", "episodeStates", "deletions", "syncWakes"] as const) expect(await ctx.db.query(table).collect()).toEqual([]);
    });
    await finish(t, deletionId);
  });

});
