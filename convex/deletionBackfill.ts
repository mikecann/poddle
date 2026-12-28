import { v } from "convex/values";
import { internalMutation } from "./_generated/server";

/**
 * Gives account deletions from before `state` existed the state they were in, a page at a time.
 * Run it with `{"cursor":null}`, then with each returned `cursor` until `done`. Safe to repeat.
 */
export const backfill = internalMutation({
  args: { cursor: v.union(v.string(), v.null()) },
  returns: v.object({ cursor: v.string(), done: v.boolean(), filled: v.number() }),
  handler: async (ctx, { cursor }) => {
    const page = await ctx.db.query("accountDeletions").paginate({ cursor, numItems: 200 });
    let filled = 0;
    for (const row of page.page) {
      if (row.state && row.stateTimers) continue;
      await ctx.db.patch("accountDeletions", row._id, {
        state: row.state ?? { kind: row.finishedAt === undefined ? "sweeping" : "done" },
        stateTimers: row.stateTimers ?? [],
      });
      filled++;
    }
    return { cursor: page.continueCursor, done: page.isDone, filled };
  },
});
