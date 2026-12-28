import { components, internal } from "./_generated/api";
import type { Id } from "./_generated/dataModel";
import type { QueryCtx } from "./_generated/server";
import { v } from "convex/values";
import { accountDeletion, asMutationCtx, machines } from "./machines";

/** After the widen backfill and switch, arm watchdogs on unfinished migrated jobs. */
export const armTimers = machines.internalMutation({
  args: { cursor: v.union(v.string(), v.null()) },
  handler: async (ctx, { cursor }) => {
    const page = await ctx.db.query("accountDeletions").paginate({ cursor, numItems: 200 });
    for (const row of page.page) {
      if (row.state.kind === "done" || row.state.kind === "stalled" || row.stateTimers.length) continue;
      await accountDeletion.armTimers(ctx, row._id);
    }
    return { cursor: page.continueCursor, done: page.isDone };
  },
});

const latestDeletion = async (ctx: QueryCtx, userId: Id<"users">) =>
  await ctx.db.query("accountDeletions").withIndex("by_user", q => q.eq("userId", userId)).order("desc").first();

/** Old completed deletions retained auth credentials and were never verified under these rules.
 * Someone who deleted and then came back keeps their account (their next deletion starts a fresh
 * job), but signs out everywhere they were signed in before that deletion: the old rules kept
 * those sessions, and the account's id. */
export const reverifyLegacy = machines.internalMutation({
  args: { cursor: v.union(v.string(), v.null()) },
  handler: async (ctx, { cursor }) => {
    const page = await ctx.db.query("users").paginate({ cursor, numItems: 100 });
    let sessionRows = 500;
    for (const user of page.page) {
      const owner = user.mergedInto ? await ctx.db.get("users", user.mergedInto) : null;
      const latest = await latestDeletion(asMutationCtx(ctx), user._id);
      if (user.deletedAt === undefined && owner?.deletedAt !== undefined) {
        await ctx.db.patch("users", user._id, { deletedAt: owner.deletedAt, name: undefined, email: undefined, emailVerified: undefined, picture: undefined });
      } else if (user.deletedAt === undefined) {
        const ownerDeletion = owner && await latestDeletion(asMutationCtx(ctx), owner._id);
        const before = Math.max(latest?.requestedAt ?? 0, ownerDeletion?.requestedAt ?? 0);
        if (before) sessionRows -= await ctx.runMutation(components.auth.accountDeletion.endSessionsBefore, { userId: user._id, before, limit: sessionRows });
        // Enough for one transaction: the same page again carries on from here.
        if (sessionRows <= 0) return { cursor, done: false };
        continue;
      }
      if (!latest || latest.state.kind === "done" && latest.state.verifiedAt === undefined) {
        await ctx.runMutation(internal.accountDeletion.request, { userId: user._id, newRetirement: true });
      }
    }
    return { cursor: page.continueCursor, done: page.isDone };
  },
});

/** Deletions verified before the chefTraces stage existed left votes, notifications and
 * Chef answers on other people's requests. Restart cleanup for each such tombstone; the new
 * job runs every stage again and only verifies once those are gone. Safe to repeat. */
export const sweepChefTraces = machines.internalMutation({
  args: { cursor: v.union(v.string(), v.null()) },
  handler: async (ctx, { cursor }) => {
    const page = await ctx.db.query("users").paginate({ cursor, numItems: 100 });
    for (const user of page.page) {
      if (user.deletedAt === undefined) continue;
      const latest = await ctx.db.query("accountDeletions").withIndex("by_user", q => q.eq("userId", user._id)).order("desc").first();
      if (latest?.state.kind !== "done") continue;
      if (!(await ctx.runQuery(components.feedback.users.hasAccountTraces, { userId: user._id }))) continue;
      await ctx.runMutation(internal.accountDeletion.request, { userId: user._id, newRetirement: true });
    }
    return { cursor: page.continueCursor, done: page.isDone };
  },
});
