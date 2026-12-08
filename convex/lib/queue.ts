import { generateKeyBetween } from "fractional-indexing";
import type { Doc, Id } from "../_generated/dataModel";
import type { UserMutationCtx as MutationCtx, UserQueryCtx as QueryCtx } from "./auth";
import { ensureLibraryRow } from "./library";

// Up Next (per person, `ctx.userId`): one row per queued episode with a fractional string order key.
// Keys are always computed on the server inside a transaction, so two devices
// moving things "between the same neighbours" can never collide. Every op
// carries the client time `at`; ops older than the item's last change (or its
// removal) are ignored, so replaying an offline outbox can't undo newer work.

export type QueuePosition = "top" | "next" | "bottom";
export type AddedBy = Doc<"queueItems">["addedBy"];

export async function queueItemFor(ctx: QueryCtx, episodeId: Id<"episodes">) {
  return await ctx.db
    .query("queueItems")
    .withIndex("by_user_episode", (q) => q.eq("userId", ctx.userId).eq("episodeId", episodeId))
    .unique();
}

export async function orderedQueue(ctx: QueryCtx) {
  return await ctx.db
    .query("queueItems")
    .withIndex("by_user_orderKey", (q) => q.eq("userId", ctx.userId))
    .collect();
}

export async function queueTombstone(ctx: QueryCtx, episodeId: Id<"episodes">) {
  return await ctx.db
    .query("deletions")
    .withIndex("by_user_table_episode", (q) => q.eq("userId", ctx.userId).eq("table", "queueItems").eq("episodeId", episodeId))
    .unique();
}

/** Keys of the first `n` items, skipping `exclude`. */
async function firstKeys(ctx: QueryCtx, n: number, exclude?: Id<"queueItems">) {
  const items = await ctx.db
    .query("queueItems")
    .withIndex("by_user_orderKey", (q) => q.eq("userId", ctx.userId))
    .take(n + 1);
  return items.filter((i) => i._id !== exclude).slice(0, n);
}

async function lastItem(ctx: QueryCtx, exclude?: Id<"queueItems">) {
  const items = await ctx.db
    .query("queueItems")
    .withIndex("by_user_orderKey", (q) => q.eq("userId", ctx.userId))
    .order("desc")
    .take(2);
  return items.find((i) => i._id !== exclude) ?? null;
}

async function itemAfter(ctx: QueryCtx, key: string, exclude?: Id<"queueItems">) {
  const items = await ctx.db
    .query("queueItems")
    .withIndex("by_user_orderKey", (q) => q.eq("userId", ctx.userId).gt("orderKey", key))
    .take(2);
  return items.find((i) => i._id !== exclude) ?? null;
}

async function itemBefore(ctx: QueryCtx, key: string, exclude?: Id<"queueItems">) {
  const items = await ctx.db
    .query("queueItems")
    .withIndex("by_user_orderKey", (q) => q.eq("userId", ctx.userId).lt("orderKey", key))
    .order("desc")
    .take(2);
  return items.find((i) => i._id !== exclude) ?? null;
}

async function keyFor(ctx: QueryCtx, position: QueuePosition, exclude?: Id<"queueItems">) {
  if (position === "bottom") {
    const last = await lastItem(ctx, exclude);
    return generateKeyBetween(last?.orderKey ?? null, null);
  }
  const [first, second] = await firstKeys(ctx, 2, exclude);
  if (position === "top" || !first) return generateKeyBetween(null, first?.orderKey ?? null);
  return generateKeyBetween(first.orderKey, second?.orderKey ?? null);
}

async function hasNewerActivePin(ctx: QueryCtx, at: number): Promise<boolean> {
  const items = await orderedQueue(ctx);
  return items.some((item) => item.pinned && item.orderUpdatedAt > at);
}

async function hasNewerPin(ctx: QueryCtx, at: number): Promise<boolean> {
  if (await hasNewerActivePin(ctx, at)) return true;
  // Also check tombstones of recently removed pinned heads so an older offline pin can't
  // revive after another device started and then removed a newer playing episode.
  // Because `deletedAt >= pinnedDeletedAt`, the index range `deletedAt > at` finds every candidate.
  let found = false;
  for await (const tomb of ctx.db
    .query("deletions")
    .withIndex("by_user_wasPinned_deletedAt", (q) =>
      q.eq("userId", ctx.userId).eq("wasPinned", true).gt("deletedAt", at),
    )) {
    if ((tomb.pinnedDeletedAt ?? tomb.deletedAt) > at) {
      found = true;
      break;
    }
  }
  return found;
}

async function clearOtherPinned(ctx: MutationCtx, keepId: Id<"queueItems"> | null, at: number, now: number) {
  const items = await orderedQueue(ctx);
  for (const item of items) {
    if (item.pinned && item._id !== keepId && item.orderUpdatedAt <= at) {
      await ctx.db.patch("queueItems", item._id, { pinned: undefined, updatedAt: now });
    }
  }
}

/** Add an episode to Up Next, or move it if it's already there. Returns false if the op was stale. */
export async function addToQueue(
  ctx: MutationCtx,
  episode: Doc<"episodes">,
  position: QueuePosition,
  at: number,
  addedBy: AddedBy,
): Promise<boolean> {
  const tomb = await queueTombstone(ctx, episode._id);
  if (tomb && tomb.deletedAt > at) return false;
  const existing = await queueItemFor(ctx, episode._id);
  if (existing && existing.orderUpdatedAt > at) return false;
  const wantPin = position === "top";
  // A stale offline playNow mustn't steal index 0 or clear a newer playing pin from another device.
  const newerPinExists = wantPin && (await hasNewerPin(ctx, at));
  const effectivePosition: QueuePosition = newerPinExists ? "next" : position;
  const orderKey = await keyFor(ctx, effectivePosition, existing?._id);
  const now = Date.now();
  const pinned = wantPin && !newerPinExists ? true : undefined;
  let itemId: Id<"queueItems">;
  if (existing) {
    itemId = existing._id;
    await ctx.db.patch("queueItems", existing._id, { orderKey, pinned, orderUpdatedAt: at, updatedAt: now });
  } else {
    await ensureLibraryRow(ctx, episode.podcastId);
    itemId = await ctx.db.insert("queueItems", {
      userId: ctx.userId,
      episodeId: episode._id,
      podcastId: episode.podcastId,
      orderKey,
      ...(pinned ? { pinned } : {}),
      addedAt: at,
      addedBy,
      orderUpdatedAt: at,
      updatedAt: now,
    });
  }
  if (pinned) await clearOtherPinned(ctx, itemId, at, now);
  return true;
}

/**
 * Place an item directly after `afterEpisodeId` (null = top). If that neighbour
 * has left the queue, fall back to directly before `beforeEpisodeId`.
 * Pass `pin: true` (when auto-advancing) to pin the moved item as playing without
 * ever recreating a row that was removed on another device.
 */
export async function moveInQueue(
  ctx: MutationCtx,
  episodeId: Id<"episodes">,
  afterEpisodeId: Id<"episodes"> | null,
  beforeEpisodeId: Id<"episodes"> | null | undefined,
  at: number,
  pin: boolean,
): Promise<boolean> {
  const item = await queueItemFor(ctx, episodeId);
  if (!item || item.orderUpdatedAt > at) return false;
  // A stale offline auto-advance or resume mustn't steal the playing head from a newer pin.
  if (pin && (await hasNewerPin(ctx, at))) return false;
  let orderKey: string | undefined;
  let shouldClearOtherPins = false;
  if (pin) {
    orderKey = await keyFor(ctx, "top", item._id);
    shouldClearOtherPins = true;
  } else if (afterEpisodeId === null) {
    if (await hasNewerActivePin(ctx, at)) {
      orderKey = await keyFor(ctx, "next", item._id);
    } else {
      orderKey = await keyFor(ctx, "top", item._id);
      shouldClearOtherPins = true;
    }
  } else if (afterEpisodeId === item.episodeId) {
    return false;
  } else {
    const after = await queueItemFor(ctx, afterEpisodeId);
    if (after) {
      const next = await itemAfter(ctx, after.orderKey, item._id);
      orderKey = generateKeyBetween(after.orderKey, next?.orderKey ?? null);
    } else if (beforeEpisodeId) {
      const before = await queueItemFor(ctx, beforeEpisodeId);
      if (before && before._id !== item._id) {
        const prev = await itemBefore(ctx, before.orderKey, item._id);
        orderKey = generateKeyBetween(prev?.orderKey ?? null, before.orderKey);
      }
    } else if (beforeEpisodeId === null) {
      // Dragged to the end of the list, and the item it was dropped under has gone since: still the end.
      orderKey = await keyFor(ctx, "bottom", item._id);
    }
  }
  if (!orderKey) return false;
  const now = Date.now();
  const pinnedPatch = pin
    ? { pinned: true as const }
    : afterEpisodeId !== null && item.pinned
      ? { pinned: undefined }
      : {};
  await ctx.db.patch("queueItems", item._id, { orderKey, ...pinnedPatch, orderUpdatedAt: at, updatedAt: now });
  if (shouldClearOtherPins) await clearOtherPinned(ctx, item._id, at, now);
  return true;
}

export async function removeFromQueue(ctx: MutationCtx, episodeId: Id<"episodes">, at: number): Promise<boolean> {
  const item = await queueItemFor(ctx, episodeId);
  if (item && item.orderUpdatedAt > at) return false;
  if (item) await ctx.db.delete("queueItems", item._id);
  const now = Date.now();
  const tomb = await queueTombstone(ctx, episodeId);
  const prevPinnedAt = tomb?.pinnedDeletedAt ?? (tomb?.wasPinned ? tomb.deletedAt : undefined);
  const pinnedDeletedAt = item?.pinned
    ? prevPinnedAt !== undefined
      ? Math.max(prevPinnedAt, at)
      : at
    : prevPinnedAt;
  const wasPinned = pinnedDeletedAt !== undefined ? true : undefined;
  if (tomb) {
    await ctx.db.patch("deletions", tomb._id, {
      docId: item?._id ?? tomb.docId,
      wasPinned,
      pinnedDeletedAt,
      deletedAt: Math.max(tomb.deletedAt, at),
      updatedAt: now,
    });
  } else {
    await ctx.db.insert("deletions", {
      userId: ctx.userId,
      table: "queueItems",
      docId: item?._id ?? "",
      episodeId,
      ...(wasPinned ? { wasPinned, pinnedDeletedAt } : {}),
      deletedAt: at,
      updatedAt: now,
    });
  }
  return item !== null;
}

/** Remove everything that was added or moved at or before `at`. */
export async function clearQueue(ctx: MutationCtx, at: number): Promise<number> {
  const items = await orderedQueue(ctx);
  let removed = 0;
  for (const item of items) {
    if (item.orderUpdatedAt <= at && (await removeFromQueue(ctx, item.episodeId, at))) removed++;
  }
  return removed;
}
