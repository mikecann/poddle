import { v } from "convex/values";
import type { Id } from "./_generated/dataModel";
import { userMutation, userQuery } from "./lib/auth";
import {
  globalSettingFields,
  effectiveRule,
  globalSettingsPatch,
  type NewEpisodeRule,
  podcastSettingsPatch,
  resolveGlobalSettings,
  resolveShowSettings,
  showSettingFields,
} from "./lib/settings";
import { trimInheritingShows, trimShowAfterChange } from "./lib/keepLatest";
import { ensureLibraryRow, subscriptionFor } from "./lib/library";
import { globalSettingsDoc, overridesOf, podcastSettingsDoc } from "./lib/settingsDb";
import { clientAt } from "./lib/state";

// Your global defaults plus your per-show overrides (spec §2.5). Writes are
// last-writer-wins per field on the client time `at`.

const vResolvedShow = v.object({ ...showSettingFields, inherited: v.array(v.string()) });
const vOverrides = v.object(Object.fromEntries(Object.entries(showSettingFields).map(([k, val]) => [k, v.optional(val)])));

/** Every global setting, with defaults filled in. */
export const getGlobal = userQuery({
  args: {},
  returns: v.object(globalSettingFields),
  handler: async (ctx) => resolveGlobalSettings(await globalSettingsDoc(ctx)),
});

/** A show's explicit overrides (absent = use default) and the effective values. */
export const forPodcast = userQuery({
  args: { podcastId: v.id("podcasts") },
  returns: v.object({ overrides: vOverrides, resolved: vResolvedShow }),
  handler: async (ctx, { podcastId }) => {
    const overrides = overridesOf(await podcastSettingsDoc(ctx, podcastId));
    return { overrides, resolved: resolveShowSettings(resolveGlobalSettings(await globalSettingsDoc(ctx)), overrides) };
  },
});

/** Effective settings for a show: `override ?? global`, resolved now. */
export const resolved = userQuery({
  args: { podcastId: v.id("podcasts") },
  returns: vResolvedShow,
  handler: async (ctx, { podcastId }) => {
    const overrides = overridesOf(await podcastSettingsDoc(ctx, podcastId));
    return resolveShowSettings(resolveGlobalSettings(await globalSettingsDoc(ctx)), overrides);
  },
});

/** Keep only fields whose `at` beats the stored per-field time. */
function lwwPatch(patch: Record<string, unknown>, fieldTimes: Record<string, number>, at: number) {
  const values: Record<string, unknown> = {};
  const times = { ...fieldTimes };
  for (const [k, val] of Object.entries(patch)) {
    if (val === undefined || at < (fieldTimes[k] ?? 0)) continue;
    // null means "use default": store as absent. An old client's `inbox` is stored as what it means.
    values[k] =
      val === null
        ? undefined
        : k === "newEpisodes"
          ? effectiveRule(val as NewEpisodeRule)
          : k === "priorityPodcastIds"
            ? [...new Set(val as string[])]
            : val;
    times[k] = at;
  }
  return { values, times, applied: Object.keys(values) };
}

/** Change global defaults. Only the fields given are touched. Returns the fields applied. */
export const updateGlobal = userMutation({
  args: { patch: globalSettingsPatch, at: v.number() },
  returns: v.array(v.string()),
  handler: async (ctx, { patch, at: sent }) => {
    const at = clientAt(sent);
    const existing = await globalSettingsDoc(ctx);
    const fieldTimes = existing?.fieldTimes ?? {};
    const { values, times, applied } = lwwPatch(patch, fieldTimes, at);
    if (applied.includes("priorityPodcastIds")) {
      const existingIds = existing?.priorityPodcastIds ?? [];
      const existingSet = new Set(existingIds);
      const requested = values.priorityPodcastIds as Id<"podcasts">[];
      const merged: Id<"podcasts">[] = [];
      for (const id of requested) {
        const showTime = fieldTimes[`priorityPodcastIds:${id}`] ?? 0;
        // Don't re-add a show that another device removed after this reorder started.
        if (showTime > at && !existingSet.has(id)) continue;
        if ((await subscriptionFor(ctx, id))?.subscribed) merged.push(id);
      }
      // Preserve shows added on another device after this reorder started.
      const mergedSet = new Set(merged);
      for (const id of existingIds) {
        if (mergedSet.has(id)) continue;
        if ((fieldTimes[`priorityPodcastIds:${id}`] ?? 0) > at && (await subscriptionFor(ctx, id))?.subscribed) {
          merged.push(id);
          mergedSet.add(id);
        }
      }
      values.priorityPodcastIds = merged;
    }
    const now = Date.now();
    if (existing) await ctx.db.patch("globalSettings", existing._id, { ...values, fieldTimes: times, updatedAt: now });
    else await ctx.db.insert("globalSettings", { userId: ctx.userId, ...stripUndefined(values), fieldTimes: times, updatedAt: now });
    // A new default "Keep latest" applies to Up Next straight away, not just when the next episode
    // lands. Old apps' `keepLatestDownloaded` is only their download count and trims nothing.
    if (applied.includes("keepLatest")) await trimInheritingShows(ctx, at);
    return applied;
  },
});

/** Atomically append a subscribed show to the priority shortlist so concurrent adds merge cleanly. */
export const addPriorityShow = userMutation({
  args: { podcastId: v.id("podcasts"), at: v.number() },
  returns: v.boolean(),
  handler: async (ctx, { podcastId, at: sent }) => {
    const at = clientAt(sent);
    const sub = await subscriptionFor(ctx, podcastId);
    if (!sub?.subscribed) return false;
    const existing = await globalSettingsDoc(ctx);
    const fieldTimes = existing?.fieldTimes ?? {};
    const itemKey = `priorityPodcastIds:${podcastId}`;
    if (at < (fieldTimes[itemKey] ?? 0)) return false;
    const current = existing?.priorityPodcastIds ?? [];
    const next = current.includes(podcastId) ? current : [...current, podcastId];
    const times = { ...fieldTimes, [itemKey]: at };
    const now = Date.now();
    if (existing) await ctx.db.patch("globalSettings", existing._id, { priorityPodcastIds: next, fieldTimes: times, updatedAt: now });
    else await ctx.db.insert("globalSettings", { userId: ctx.userId, priorityPodcastIds: next, fieldTimes: times, updatedAt: now });
    return true;
  },
});

/** Atomically remove one show from the priority shortlist without clobbering concurrent additions. */
export const removePriorityShow = userMutation({
  args: { podcastId: v.id("podcasts"), at: v.number() },
  returns: v.boolean(),
  handler: async (ctx, { podcastId, at: sent }) => {
    const at = clientAt(sent);
    const existing = await globalSettingsDoc(ctx);
    const fieldTimes = existing?.fieldTimes ?? {};
    const itemKey = `priorityPodcastIds:${podcastId}`;
    if (at < (fieldTimes[itemKey] ?? 0)) return false;
    const current = existing?.priorityPodcastIds ?? [];
    const next = current.filter((id) => id !== podcastId);
    const times = { ...fieldTimes, [itemKey]: at };
    const now = Date.now();
    if (existing) await ctx.db.patch("globalSettings", existing._id, { priorityPodcastIds: next, fieldTimes: times, updatedAt: now });
    else await ctx.db.insert("globalSettings", { userId: ctx.userId, priorityPodcastIds: next, fieldTimes: times, updatedAt: now });
    return true;
  },
});

/**
 * Pure permutation of the existing priority shortlist: never adds shows that were removed on
 * another device and never drops shows that were added (or temporarily unfollowed for Undo).
 */
export const reorderPriorityShows = userMutation({
  args: { podcastIds: v.array(v.id("podcasts")), at: v.number() },
  returns: v.boolean(),
  handler: async (ctx, { podcastIds, at: sent }) => {
    const at = clientAt(sent);
    const existing = await globalSettingsDoc(ctx);
    const fieldTimes = existing?.fieldTimes ?? {};
    const orderKey = "priorityPodcastIdsOrder";
    if (at < (fieldTimes[orderKey] ?? 0)) return false;
    const current = existing?.priorityPodcastIds ?? [];
    const currentSet = new Set(current);
    const next: Id<"podcasts">[] = [];
    const seen = new Set<string>();
    for (const id of podcastIds) {
      if (currentSet.has(id) && !seen.has(id)) {
        next.push(id);
        seen.add(id);
      }
    }
    for (const id of current) {
      if (!seen.has(id)) {
        next.push(id);
        seen.add(id);
      }
    }
    const times = { ...fieldTimes, [orderKey]: at };
    const now = Date.now();
    if (existing) await ctx.db.patch("globalSettings", existing._id, { priorityPodcastIds: next, fieldTimes: times, updatedAt: now });
    else await ctx.db.insert("globalSettings", { userId: ctx.userId, priorityPodcastIds: next, fieldTimes: times, updatedAt: now });
    return true;
  },
});

/** Change a show's overrides. A value sets it; null resets it to "use default". */
export const updatePodcast = userMutation({
  args: { podcastId: v.id("podcasts"), patch: podcastSettingsPatch, at: v.number() },
  returns: v.array(v.string()),
  handler: async (ctx, { podcastId, patch, at: sent }) => {
    const at = clientAt(sent);
    const existing = await podcastSettingsDoc(ctx, podcastId);
    const { values, times, applied } = lwwPatch(patch, existing?.fieldTimes ?? {}, at);
    const now = Date.now();
    if (existing) await ctx.db.patch("podcastSettings", existing._id, { ...values, fieldTimes: times, updatedAt: now });
    else {
      await ensureLibraryRow(ctx, podcastId);
      await ctx.db.insert("podcastSettings", { userId: ctx.userId, podcastId, ...stripUndefined(values), fieldTimes: times, updatedAt: now });
    }
    // Setting a show to keep 1 takes its older episodes out of Up Next now (decisions.md).
    if (applied.includes("keepLatestDownloaded")) await trimShowAfterChange(ctx, podcastId, at);
    return applied;
  },
});

function stripUndefined(o: Record<string, unknown>) {
  return Object.fromEntries(Object.entries(o).filter(([, val]) => val !== undefined));
}
