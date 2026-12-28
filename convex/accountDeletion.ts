import { v } from "convex/values";
import { components, internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { internalQuery, type MutationCtx, type QueryCtx } from "./_generated/server";
import { feedStateFor } from "./feeds";
import { accountDeletion, asMutationCtx, importBatch, importShow, machines, type MachineCtx } from "./machines";
import { safeDeleteStoredFile, sweepOwnedUploads, sweepUploadTickets } from "./uploads";
import { hasSubscribers, inAnyLibrary } from "./lib/library";

// Deleting an account (users:deleteAccount). The person is signed out at once
// (their user row becomes a tombstone, see lib/identity.ts), and their rows go
// here, in the background: a few hundred per step, each step scheduling the
// next. Progress lives in `accountDeletions`, so an interrupted run picks up
// where it left off (`resumeStalled`, hourly), and running a step twice only
// finds less to delete. Shared catalogue data (shows, episodes, notes) stays.

/** Rows deleted per step. Small rows, so well inside a mutation's limits. */
export const BATCH = 500;
/** Steps that haven't run for this long are restarted by the cron. */
export { DELETION_STALL_MS as STALL_MS } from "./lifecycles/accountDeletion";
import { DELETION_STALL_MS as STALL_MS } from "./lifecycles/accountDeletion";

type Ctx = MutationCtx;
type UserId = Id<"users">;
/** Deletes up to `budget` of the person's rows in one stage. Returns how many it deleted. */
type Sweep = (ctx: Ctx, userId: UserId, budget: number, machineCtx: MachineCtx) => Promise<number>;

/**
 * Every personal table, by an index that starts with `userId`. Keep this in
 * step with schema.ts: tests/accountDeletion.test.ts checks that every table
 * with a `userId` field is here.
 */
export const PERSONAL_INDEX = {
  subscriptions: "by_user_podcast",
  queueItems: "by_user_orderKey",
  episodeStates: "by_user_episode",
  podcastSettings: "by_user_podcast",
  globalSettings: "by_user_updatedAt",
  listeningSessions: "by_user_sessionId",
  libraryEvents: "by_user_eventId",
  devices: "by_user_updatedAt",
  syncWakes: "by_user",
  deletions: "by_user_updatedAt",
  statsDays: "by_user_day",
  statsMonths: "by_user_month",
  statsShowDays: "by_user_day_podcast",
  statsShowMonths: "by_user_month_podcast",
  episodeTotals: "by_user_episode",
  statsEpisodeYears: "by_user_year_episode",
  statsShowTotals: "by_user_podcast",
  statsShowYears: "by_user_year_podcast",
  statsAllTime: "by_user",
  importBatches: "by_user_startedAt",
  exaKeys: "by_user",
  suggestions: "by_user",
  uploadTickets: "by_user",
  uploadClaims: "by_user",
  ownedUploads: "by_user",
} as const;
type PersonalTable = keyof typeof PERSONAL_INDEX;

/** The first `n` of someone's rows in a personal table. */
async function firstRows(ctx: QueryCtx, table: PersonalTable, userId: UserId, n: number): Promise<Doc<PersonalTable>[]> {
  // The index name and its leading `userId` field come from PERSONAL_INDEX, which
  // Convex's types can't check through a table-name variable.
  const query = ctx.db.query(table) as unknown as {
    withIndex(index: string, range: (q: { eq(field: "userId", value: UserId): unknown }) => unknown): {
      take(n: number): Promise<Doc<PersonalTable>[]>;
    };
  };
  return await query.withIndex(PERSONAL_INDEX[table], (q) => q.eq("userId", userId)).take(n);
}

/** Deletes up to `budget` of their rows in `table`. */
const plain = (table: PersonalTable): Sweep => async (ctx, userId, budget) => {
  const rows = await firstRows(ctx, table, userId, budget);
  for (const row of rows) await ctx.db.delete(row._id);
  return rows.length;
};

/**
 * The stages, in order. Subscriptions go first, so feed fan-out stops adding
 * rows for them; Chef's rows live in its component.
 */
const SWEEPS: Record<PersonalTable | "chefRequests" | "chefTraces" | "authCredentials" | "chefUploads", Sweep> = {
  authCredentials: async (ctx, userId, budget) => await ctx.runMutation(components.auth.accountDeletion.purgeUser, { userId, limit: budget }),
  uploadTickets: sweepUploadTickets,
  uploadClaims: plain("uploadClaims"),
  ownedUploads: sweepOwnedUploads,
  chefUploads: async (ctx, userId, budget) => await ctx.runMutation(components.feedback.attachments.removeOwnedUploads, { userId, limit: budget }),
  subscriptions: async (ctx, userId, budget) => {
    const rows = await ctx.db
      .query("subscriptions")
      .withIndex("by_user_podcast", (q) => q.eq("userId", userId))
      .take(budget);
    for (const row of rows) {
      await ctx.db.delete("subscriptions", row._id);
      // Nobody else subscribes: stop polling the feed.
      if (row.subscribed && !(await hasSubscribers(ctx, row.podcastId))) {
        const state = await feedStateFor(ctx, row.podcastId);
        if (state?.active) await ctx.db.patch("feedStates", state._id, { active: false });
      }
      // Their "private" switch was all that kept the show off the website.
      if (row.isPrivate && !(await inAnyLibrary(ctx, row.podcastId))) {
        const show = await ctx.db.get("podcasts", row.podcastId);
        if (show && !show.isPrivate) await ctx.db.patch("podcasts", show._id, { isPrivate: true });
      }
    }
    return rows.length;
  },
  queueItems: plain("queueItems"),
  episodeStates: plain("episodeStates"),
  podcastSettings: plain("podcastSettings"),
  globalSettings: plain("globalSettings"),
  listeningSessions: plain("listeningSessions"),
  libraryEvents: plain("libraryEvents"),
  devices: plain("devices"),
  syncWakes: plain("syncWakes"),
  deletions: plain("deletions"),
  statsDays: plain("statsDays"),
  statsMonths: plain("statsMonths"),
  statsShowDays: plain("statsShowDays"),
  statsShowMonths: plain("statsShowMonths"),
  episodeTotals: plain("episodeTotals"),
  statsEpisodeYears: plain("statsEpisodeYears"),
  statsShowTotals: plain("statsShowTotals"),
  statsShowYears: plain("statsShowYears"),
  statsAllTime: plain("statsAllTime"),
  exaKeys: plain("exaKeys"),
  suggestions: plain("suggestions"),
  // Each import batch's scratch rows (keyed by batch, not person) go before it.
  importBatches: async (ctx, userId, budget, machineCtx) => {
    let deleted = 0;
    while (deleted < budget) {
      const batch = await ctx.db
        .query("importBatches")
        .withIndex("by_user_startedAt", (q) => q.eq("userId", userId))
        .first();
      if (!batch) break;
      if (batch.state.kind === "parsing" || batch.state.kind === "fetching") {
        await importBatch.send(machineCtx, batch._id, { type: "CANCEL" });
      }
      const left = budget - deleted;
      const scratch: { _id: Id<"importItems"> | Id<"importQueue"> | Id<"importUpNext"> }[] = await ctx.db
        .query("importItems")
        .withIndex("by_batch_podcast", (q) => q.eq("batchId", batch._id))
        .take(left);
      if (scratch.length < left) {
        scratch.push(
          ...(await ctx.db.query("importQueue").withIndex("by_batch_state", (q) => q.eq("batchId", batch._id)).take(left - scratch.length)),
        );
      }
      if (scratch.length < left) {
        scratch.push(
          ...(await ctx.db.query("importUpNext").withIndex("by_batch", (q) => q.eq("batchId", batch._id)).take(left - scratch.length)),
        );
      }
      for (const row of scratch) {
        if (ctx.db.normalizeId("importQueue", row._id)) await importShow.purge(machineCtx, row._id as Id<"importQueue">, { force: true });
        else await ctx.db.delete(row._id);
      }
      deleted += scratch.length;
      if (deleted >= budget) break;
      // An import step that finds its batch gone stops (overcastImport.ts).
      if (batch.storageId) await safeDeleteStoredFile(ctx, batch.storageId);
      await importBatch.purge(machineCtx, batch._id);
      deleted++;
    }
    return deleted;
  },
  // Chef: their feature requests, with screenshots, voice notes, votes on
  // them, the dev log and notifications (the feedback component's items.remove).
  // Counts requests, not their rows; each one is a handful.
  chefRequests: async (ctx, userId, budget) => {
    let deleted = 0;
    while (deleted < budget) {
      const items = await ctx.runQuery(components.feedback.items.listByCreator, {
        userId,
        limit: 1,
      });
      if (items.length === 0) break;
      for (const item of items) {
        const snapshots = await ctx.runMutation(components.feedback.items.purgeSnapshots, { itemId: item._id, limit: budget - deleted });
        deleted += snapshots;
        if (deleted >= budget) return deleted;
        await ctx.runMutation(components.feedback.items.remove, { itemId: item._id });
        deleted++;
        if (deleted >= budget) return deleted;
      }
    }
    return deleted;
  },
  // Chef: what they left on other people's requests (votes, with the request's
  // totals adjusted, and notifications), then their Chef role row.
  chefTraces: async (ctx, userId, budget) =>
    await ctx.runMutation(components.feedback.users.removeAccountTraces, { userId, limit: budget }),
};

/** The order the stages run in. */
export const STAGES = Object.keys(SWEEPS) as (keyof typeof SWEEPS)[];

/**
 * Starts (or restarts) deleting someone's data. Idempotent: an unfinished
 * deletion is picked up again rather than started twice.
 */
export async function startDeletion(ctx: Ctx, userId: UserId, requestId?: string, newRetirement = false): Promise<Id<"accountDeletions">> {
  return await ctx.runMutation(internal.accountDeletion.request, { userId, requestId, newRetirement });
}

/** Only users:deleteAccount calls this after fencing and scrubbing the identity. */
export const request = machines.internalMutation({
  args: { userId: v.id("users"), requestId: v.optional(v.string()), newRetirement: v.optional(v.boolean()) },
  returns: v.id("accountDeletions"),
  handler: async (ctx, { userId, requestId, newRetirement }) => {
    if ((await ctx.db.get("users", userId))?.deletedAt === undefined) throw new Error("Deletion requires a permanently retired user");
    const existing = await ctx.db.query("accountDeletions").withIndex("by_user", q => q.eq("userId", userId)).order("desc").first();
    if (existing && !(newRetirement && existing.state.kind === "done")) {
      if (requestId) await bindRequest(asMutationCtx(ctx), requestId, existing._id);
      if (existing.state.kind === "stalled") await accountDeletion.send(ctx, existing._id, { type: "RETRY" });
      else if (existing.state.kind !== "done") await accountDeletion.send(ctx, existing._id, { type: "RESUME" });
      return existing._id;
    }
    const now = Date.now();
    const created = await accountDeletion.create(ctx, {
      userId, requestId, requestedAt: now, stage: STAGES[0]!, passes: 0, deletedRows: 0, lastStepAt: now,
    }, { type: "REQUEST" });
    if (created.status !== "done") throw new Error(created.reasons.join(" "));
    if (requestId) await bindRequest(asMutationCtx(ctx), requestId, created.id);
    await ctx.scheduler.runAfter(0, internal.accountDeletion.step, { deletionId: created.id });
    return created.id;
  },
});

/** Older widen receipts kept one capability inline; new clients may each add their own. */
export async function receiptForRequest(ctx: QueryCtx, requestId: string) {
  const link = await ctx.db.query("deletionRequests").withIndex("by_requestId", q => q.eq("requestId", requestId)).unique();
  if (link) return await ctx.db.get("accountDeletions", link.deletionId);
  return await ctx.db.query("accountDeletions").withIndex("by_requestId", q => q.eq("requestId", requestId)).unique();
}

async function bindRequest(ctx: Ctx, requestId: string, deletionId: Id<"accountDeletions">) {
  const receipt = await receiptForRequest(ctx, requestId);
  if (receipt && receipt._id !== deletionId) throw new Error("Use a fresh random deletion request id");
  const link = await ctx.db.query("deletionRequests").withIndex("by_requestId", q => q.eq("requestId", requestId)).unique();
  if (!link) await ctx.db.insert("deletionRequests", { requestId, deletionId });
}

/** Whether anything of theirs is left, in any stage. */
async function anythingLeft(ctx: Ctx, userId: UserId): Promise<boolean> {
  for (const table of Object.keys(PERSONAL_INDEX) as PersonalTable[]) {
    if ((await firstRows(ctx, table, userId, 1)).length > 0) return true;
  }
  if (await ctx.runQuery(components.auth.accountDeletion.hasUser, { userId })) return true;
  if (await ctx.runQuery(components.feedback.attachments.ownedUploadCount, { userId, limit: 1 })) return true;
  const chef = await ctx.runQuery(components.feedback.items.listByCreator, { userId, limit: 1 });
  if (chef.length > 0) return true;
  return await ctx.runQuery(components.feedback.users.hasAccountTraces, { userId });
}

/** One step: up to BATCH rows, across as many stages as that reaches, then the next step. */
export const step = machines.internalMutation({
  args: { deletionId: v.id("accountDeletions") },
  returns: v.null(),
  handler: async (machineCtx, { deletionId }) => {
    const ctx = asMutationCtx(machineCtx);
    const deletion = await ctx.db.get("accountDeletions", deletionId);
    if (!deletion || deletion.state.kind === "done" || deletion.state.kind === "stalled") return null;
    const user = await ctx.db.get("users", deletion.userId);
    if (!user || user.deletedAt === undefined) throw new Error("Deletion requires a permanently retired user");
    if (deletion.state.kind === "fenced") await accountDeletion.send(machineCtx, deletionId, { type: "BEGIN" });
    if (deletion.state.kind !== "verifying") {
      let stageIndex = Math.max(0, STAGES.indexOf(deletion.stage as (typeof STAGES)[number]));
      let budget = BATCH;
      let deleted = 0;
      while (budget > 0 && stageIndex < STAGES.length) {
        const stage = STAGES[stageIndex]!;
        // Request/snapshot documents can be large. Keep their read budget small,
        // including repeated parent reads inside the component's remove function.
        const most = stage === "chefRequests" ? Math.min(budget, 4) : budget;
        const n = await SWEEPS[stage](ctx, deletion.userId, most, machineCtx);
        deleted += n; budget -= n;
        if (n >= most) break;
        stageIndex++;
      }
      await ctx.db.patch("accountDeletions", deletionId, { deletedRows: deletion.deletedRows + deleted, lastStepAt: Date.now() });
      if (stageIndex < STAGES.length) {
        await ctx.db.patch("accountDeletions", deletionId, { stage: STAGES[stageIndex]! });
        await accountDeletion.send(machineCtx, deletionId, { type: "PROGRESS" });
        return null;
      }
      await ctx.db.patch("accountDeletions", deletionId, { passes: deletion.passes + 1 });
      await accountDeletion.send(machineCtx, deletionId, { type: "SWEPT" });
    }
    await accountDeletion.send(machineCtx, deletionId, { type: await anythingLeft(ctx, deletion.userId) ? "DIRTY" : "CLEAN" });
    return null;
  },
});

/** Cron, hourly: restarts deletions whose chain of steps stopped (a deploy, an error). */
export const resumeStalled = machines.internalMutation({
  args: {},
  returns: v.number(),
  handler: async (ctx) => {
    const stalled = await ctx.db
      .query("accountDeletions")
      .withIndex("by_finishedAt_lastStepAt", (q) => q.eq("finishedAt", undefined).lt("lastStepAt", Date.now() - STALL_MS))
      .take(50);
    for (const d of stalled) {
      if (d.state.kind === "stalled") await accountDeletion.send(ctx, d._id, { type: "RETRY" });
      else if (d.state.kind !== "done") await accountDeletion.send(ctx, d._id, { type: "RESUME" });
      await ctx.db.patch("accountDeletions", d._id, { lastStepAt: Date.now() });
    }
    return stalled.length;
  },
});

/**
 * How many rows someone has left in each personal table (capped at 1000 each),
 * plus their Chef requests and latest deletion, for checking a deletion by hand:
 * `npx convex run accountDeletion:remaining '{"userId":"…"}'`.
 */
export const remaining = internalQuery({
  args: { userId: v.id("users") },
  returns: v.object({
    counts: v.record(v.string(), v.number()),
    deletion: v.union(v.null(), v.object({ stage: v.string(), deletedRows: v.number(), finished: v.boolean() })),
  }),
  handler: async (ctx, { userId }) => {
    const counts: Record<string, number> = {};
    for (const table of Object.keys(PERSONAL_INDEX) as PersonalTable[]) {
      counts[table] = (await firstRows(ctx, table, userId, 1000)).length;
    }
    counts.chefUploads = await ctx.runQuery(components.feedback.attachments.ownedUploadCount, { userId, limit: 1000 });
    counts.authCredentials = Number(await ctx.runQuery(components.auth.accountDeletion.hasUser, { userId }));
    counts.chefRequests = (await ctx.runQuery(components.feedback.items.listByCreator, { userId, limit: 100 })).length;
    counts.chefTraces = Number(await ctx.runQuery(components.feedback.users.hasAccountTraces, { userId }));
    const latest = await ctx.db
      .query("accountDeletions")
      .withIndex("by_user", (q) => q.eq("userId", userId))
      .order("desc")
      .first();
    return {
      counts,
      deletion: latest && { stage: latest.stage, deletedRows: latest.deletedRows, finished: latest.finishedAt !== undefined },
    };
  },
});
