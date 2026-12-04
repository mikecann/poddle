import { v } from "convex/values";
import { userMutation, userQuery } from "./lib/auth";
import { datedAt } from "./lib/ingest";
import { addToQueue, clearQueue, moveInQueue, orderedQueue, removeFromQueue } from "./lib/queue";
import { sortQueueEntries } from "./lib/queueOrder";
import { showCache } from "./lib/library";
import { episodeRows } from "./lib/rows";
import { resolveGlobalSettings } from "./lib/settings";
import { globalSettingsDoc } from "./lib/settingsDb";
import { clientAt, requireEpisode, setInbox } from "./lib/state";
import { vEpisodeRow, vQueueItemDoc } from "./lib/validators";

// Up Next. The first item is what's playing. Order keys are computed here, not
// on the client, so concurrent moves from two devices can't collide.

/** The queue in play order, each item joined with its episode, state and show. */
export const upNext = userQuery({
  args: {},
  returns: v.array(v.object({ item: vQueueItemDoc, row: vEpisodeRow })),
  handler: async (ctx) => {
    const items = await orderedQueue(ctx);
    const show = showCache(ctx);
    const global = resolveGlobalSettings(await globalSettingsDoc(ctx));
    const now = Date.now();
    const entries = [];
    for (const item of items) {
      const episode = await ctx.db.get(item.episodeId);
      if (!episode) continue;
      const [row] = await episodeRows(ctx, [episode], show);
      if (!row) continue;
      const podcast = await show(item.podcastId);
      entries.push({
        item,
        row,
        // Cap typo'd future years (same rule as `keepLatest` and feed ingest).
        publishedAt: datedAt(episode, now) ?? episode.firstSeenAt ?? 0,
        subscribed: podcast?.subscribed ?? false,
      });
    }
    return sortQueueEntries(entries, global).map(({ item, row }) => ({ item, row }));
  },
});

/**
 * Add to Up Next. `top` = play now position, `next` = straight after the
 * current (first) item, `bottom` = the end. Moves it if already queued.
 * Takes it out of the Inbox. Returns false if a newer change wins.
 */
export const add = userMutation({
  args: {
    episodeId: v.id("episodes"),
    position: v.union(v.literal("top"), v.literal("next"), v.literal("bottom")),
    at: v.number(),
  },
  returns: v.boolean(),
  handler: async (ctx, { episodeId, position, at: sent }) => {
    const at = clientAt(sent);
    const episode = await requireEpisode(ctx, episodeId);
    const added = await addToQueue(ctx, episode, position, at, "manual");
    if (added) await setInbox(ctx, episode, false, at);
    return added;
  },
});

/** Play now: moves it to the top, so the current item becomes second. */
export const playNow = userMutation({
  args: { episodeId: v.id("episodes"), at: v.number() },
  returns: v.boolean(),
  handler: async (ctx, { episodeId, at: sent }) => {
    const at = clientAt(sent);
    const episode = await requireEpisode(ctx, episodeId);
    const added = await addToQueue(ctx, episode, "top", at, "manual");
    if (added) await setInbox(ctx, episode, false, at);
    return added;
  },
});

/**
 * Reorder: place the item directly after `afterEpisodeId` (null = top). If that
 * neighbour has since left the queue, it goes directly before `beforeEpisodeId`.
 */
export const move = userMutation({
  args: {
    episodeId: v.id("episodes"),
    afterEpisodeId: v.union(v.id("episodes"), v.null()),
    beforeEpisodeId: v.optional(v.union(v.id("episodes"), v.null())),
    pin: v.optional(v.boolean()),
    at: v.number(),
  },
  returns: v.boolean(),
  handler: async (ctx, { episodeId, afterEpisodeId, beforeEpisodeId, pin, at }) => {
    return await moveInQueue(ctx, episodeId, afterEpisodeId, beforeEpisodeId, clientAt(at), pin ?? false);
  },
});

export const remove = userMutation({
  args: { episodeId: v.id("episodes"), at: v.number() },
  returns: v.boolean(),
  handler: async (ctx, { episodeId, at }) => await removeFromQueue(ctx, episodeId, clientAt(at)),
});

/** Clear Up Next. Only removes items added or moved at or before `at`. */
export const clear = userMutation({
  args: { at: v.number() },
  returns: v.number(),
  handler: async (ctx, { at }) => await clearQueue(ctx, clientAt(at)),
});
