import { activeUser } from "./lib/identity";
import { paginationOptsValidator, paginationResultValidator } from "convex/server";
import { v } from "convex/values";
import { internal } from "./_generated/api";
import type { Doc, Id } from "./_generated/dataModel";
import { internalMutation, internalQuery, type MutationCtx, type QueryCtx } from "./_generated/server";
import { feedStateFor, ensureFeedState, applyNewEpisodeRule } from "./feeds";
import { asUser, userMutation, userQuery, type UserMutationCtx, type UserQueryCtx } from "./lib/auth";
import { trimToKeepLatest } from "./lib/keepLatest";
import { ensureLibraryRow, hasSubscribers, podcastView, subscriptionFor } from "./lib/library";
import { looksPrivate, normalizeFeedUrl } from "./lib/parse";
import { resolveShowSettings, resolveGlobalSettings, showSettingFields } from "./lib/settings";
import { globalSettingsDoc, overridesOf, podcastSettingsDoc, resolvedSettingsFor } from "./lib/settingsDb";
import { findByEnclosure, findByGuid, findByTitleDate, FUTURE_SLACK } from "./lib/ingest";
import { episodeRows } from "./lib/rows";
import { queueItemFor, queueTombstone } from "./lib/queue";
import { CLIENT_CLOCK_SLACK_MS, clientAt, logEvent, setInbox, setPlayed, stateFor, systemAt } from "./lib/state";
import { vEpisodeRow, vPodcastDoc } from "./lib/validators";

// Library: subscriptions, past shows, a show's page. Shows are shared; whether
// you're subscribed lives in your own `subscriptions` row (lib/library.ts).

/** Subscribed shows, by title. */
export const list = userQuery({
  args: {},
  returns: v.array(vPodcastDoc),
  handler: async (ctx) => {
    const subs = await ctx.db
      .query("subscriptions")
      .withIndex("by_user_subscribed", (q) => q.eq("userId", ctx.userId).eq("subscribed", true))
      .collect();
    return (await views(ctx, subs)).sort((a, b) => a.title.localeCompare(b.title));
  },
});

async function views(ctx: QueryCtx, subs: Doc<"subscriptions">[]) {
  const out = [];
  for (const sub of subs) {
    const p = await ctx.db.get(sub.podcastId);
    if (p) out.push(podcastView(p, sub));
  }
  return out;
}

async function hasHistory(ctx: UserQueryCtx, podcastId: Id<"podcasts">) {
  const session = await ctx.db
    .query("listeningSessions")
    .withIndex("by_user_podcast_startedAt", (q) => q.eq("userId", ctx.userId).eq("podcastId", podcastId))
    .first();
  if (session) return true;
  const states = await ctx.db
    .query("episodeStates")
    .withIndex("by_user_podcast", (q) => q.eq("userId", ctx.userId).eq("podcastId", podcastId))
    .take(200);
  return states.some((s) => s.played || s.position > 0 || s.starred);
}

/** Unsubscribed shows that still have listening history (spec §2.1 "Past shows"). */
export const pastShows = userQuery({
  args: {},
  returns: v.array(vPodcastDoc),
  handler: async (ctx) => {
    const unsubscribed = await ctx.db
      .query("subscriptions")
      .withIndex("by_user_subscribed", (q) => q.eq("userId", ctx.userId).eq("subscribed", false))
      .collect();
    const out = [];
    for (const sub of unsubscribed) if (await hasHistory(ctx, sub.podcastId)) out.push(sub);
    return (await views(ctx, out)).sort((a, b) => a.title.localeCompare(b.title));
  },
});

export const get = userQuery({
  args: { podcastId: v.id("podcasts") },
  returns: v.union(
    v.null(),
    v.object({
      podcast: vPodcastDoc,
      overrides: v.object(Object.fromEntries(Object.entries(showSettingFields).map(([k, val]) => [k, v.optional(val)]))),
      resolved: v.object({ ...showSettingFields, inherited: v.array(v.string()) }),
      feed: v.object({
        lastCheckedAt: v.optional(v.number()),
        lastSuccessAt: v.optional(v.number()),
        nextCheckAt: v.optional(v.number()),
        lastError: v.optional(v.string()),
      }),
    }),
  ),
  handler: async (ctx, { podcastId }) => {
    const podcast = await ctx.db.get(podcastId);
    if (!podcast) return null;
    const overrides = overridesOf(await podcastSettingsDoc(ctx, podcastId));
    const resolved = resolveShowSettings(resolveGlobalSettings(await globalSettingsDoc(ctx)), overrides);
    const state = await feedStateFor(ctx, podcastId);
    return {
      podcast: podcastView(podcast, await subscriptionFor(ctx, podcastId)),
      overrides,
      resolved,
      feed: {
        lastCheckedAt: state?.lastCheckedAt,
        lastSuccessAt: state?.lastSuccessAt,
        nextCheckAt: state?.nextCheckAt,
        lastError: state?.lastError,
      },
    };
  },
});

/** A show's episodes, paginated, newest first unless `order` is "oldestFirst". */
export const episodes = userQuery({
  args: {
    podcastId: v.id("podcasts"),
    order: v.optional(v.union(v.literal("newestFirst"), v.literal("oldestFirst"))),
    paginationOpts: paginationOptsValidator,
  },
  returns: paginationResultValidator(vEpisodeRow),
  handler: async (ctx, { podcastId, order, paginationOpts }) => {
    const page = await ctx.db
      .query("episodes")
      .withIndex("by_podcast_pubDate", (q) => q.eq("podcastId", podcastId))
      .order(order === "oldestFirst" ? "asc" : "desc")
      .paginate(paginationOpts);
    return { ...page, page: await episodeRows(ctx, page.page) };
  },
});

export async function findPodcastByFeedUrl(ctx: QueryCtx, feedUrl: string) {
  return await ctx.db
    .query("podcasts")
    .withIndex("by_feedUrl", (q) => q.eq("feedUrl", feedUrl))
    .first();
}

/** Create the shared show row if this feed isn't known yet. */
export async function getOrCreatePodcast(
  ctx: MutationCtx,
  input: { feedUrl: string; title?: string; author?: string; artworkUrl?: string; appleId?: number; overcastId?: number },
): Promise<Doc<"podcasts">> {
  const feedUrl = normalizeFeedUrl(input.feedUrl);
  const existing = await findPodcastByFeedUrl(ctx, feedUrl);
  if (existing) return existing;
  const now = Date.now();
  const id = await ctx.db.insert("podcasts", {
    feedUrl,
    title: input.title ?? feedUrl,
    author: input.author,
    artworkUrl: input.artworkUrl,
    appleId: input.appleId,
    overcastId: input.overcastId,
    isPrivate: looksPrivate(feedUrl),
    episodeCount: 0,
    createdAt: now,
    updatedAt: now,
  });
  return (await ctx.db.get(id))!;
}

/**
 * The shared show for `feedOpened` (feedActions:openFeed), created if it's new.
 * Nobody is subscribed, so nothing personal is written and it isn't polled.
 */
export const ensurePodcast = internalMutation({
  args: {
    feedUrl: v.string(),
    title: v.optional(v.string()),
    author: v.optional(v.string()),
    artworkUrl: v.optional(v.string()),
    appleId: v.optional(v.number()),
  },
  returns: v.id("podcasts"),
  handler: async (ctx, input) => (await getOrCreatePodcast(ctx, input))._id,
});

/** After `openFeed`'s fetch: how many episodes the show has, and the one Apple's search pointed at, if it's there. */
export const feedOpened = internalQuery({
  args: {
    podcastId: v.id("podcasts"),
    guid: v.optional(v.string()),
    enclosureUrl: v.optional(v.string()),
    title: v.optional(v.string()),
    pubDate: v.optional(v.number()),
  },
  returns: v.object({ episodeCount: v.number(), episodeId: v.union(v.id("episodes"), v.null()) }),
  handler: async (ctx, { podcastId, ...match }) => {
    const podcast = await ctx.db.get(podcastId);
    const wanted = match.guid !== undefined || match.enclosureUrl !== undefined || match.title !== undefined;
    // Same order as matching a feed's items: guid, then audio URL, then title and date.
    const episode = !wanted
      ? null
      : ((await findByGuid(ctx, podcastId, match.guid)) ??
        (await findByEnclosure(ctx, podcastId, match)) ??
        (await findByTitleDate(ctx, podcastId, match)));
    return { episodeCount: podcast?.episodeCount ?? 0, episodeId: episode?._id ?? null };
  },
});

/**
 * Subscribe or unsubscribe this person, LWW on `at`. Polling follows whether
 * anyone at all is subscribed.
 */
export async function setSubscribed(ctx: UserMutationCtx, podcast: Doc<"podcasts">, subscribed: boolean, at: number) {
  const sub = await ensureLibraryRow(ctx, podcast._id);
  if (at < sub.subscriptionUpdatedAt) return false;
  const now = Date.now();
  if (sub.subscribed === subscribed) {
    await ctx.db.patch(sub._id, { subscriptionUpdatedAt: at });
    return false;
  }
  await ctx.db.patch(sub._id, {
    subscribed,
    subscriptionUpdatedAt: at,
    ...(subscribed ? { subscribedAt: sub.subscribedAt ?? at, unsubscribedAt: undefined } : { unsubscribedAt: at }),
    updatedAt: now,
  });
  await logEvent(ctx, `${subscribed ? "subscribed" : "unsubscribed"}:${podcast._id}:${at}`, subscribed ? "subscribed" : "unsubscribed", at, {
    podcastId: podcast._id,
  });
  await ensureFeedState(ctx, podcast._id, await hasSubscribers(ctx, podcast._id), subscribed);
  return true;
}

/**
 * Subscribe by feed URL. Creates the show if needed and fetches it straight away.
 * Only the newest episode goes to Up Next (per the show's rule):
 * for a new show that happens on its first fetch, and for a show someone else
 * already has, here.
 */
export const subscribe = userMutation({
  args: {
    feedUrl: v.string(),
    at: v.number(),
    title: v.optional(v.string()),
    author: v.optional(v.string()),
    artworkUrl: v.optional(v.string()),
    appleId: v.optional(v.number()),
  },
  returns: v.id("podcasts"),
  handler: async (ctx, { at: sent, ...input }) => {
    const at = clientAt(sent);
    const podcast = await getOrCreatePodcast(ctx, input);
    if (input.appleId && !podcast.appleId) await ctx.db.patch(podcast._id, { appleId: input.appleId });
    const firstTime = (await subscriptionFor(ctx, podcast._id))?.subscribedAt === undefined;
    if (await setSubscribed(ctx, podcast, true, at)) {
      await ctx.scheduler.runAfter(0, internal.feedActions.fetchFeed, { podcastId: podcast._id });
      if (firstTime) await ruleNewestEpisode(ctx, podcast._id, at);
    }
    return podcast._id;
  },
});

async function ruleNewestEpisode(ctx: UserMutationCtx, podcastId: Id<"podcasts">, at: number) {
  const now = Date.now();
  // An item dated in the future (a typo'd year) isn't the newest episode.
  const newest = await ctx.db
    .query("episodes")
    .withIndex("by_podcast_pubDate", (q) => q.eq("podcastId", podcastId).lte("pubDate", now + FUTURE_SLACK))
    .order("desc")
    .first();
  if (!newest || newest.isGhost) return;
  // Playing or queueing an episode before following makes a library row, so this
  // can still be the first follow of a show whose newest episode you've already
  // got: leave it alone if it's queued, played, archived, or taken out of Up Next
  // since it was last marked unplayed.
  if (await queueItemFor(ctx, newest._id)) return;
  const state = await stateFor(ctx, newest._id);
  if (state?.played || state?.archived) return;
  const removed = await queueTombstone(ctx, newest._id);
  if (removed && !(state && state.playedUpdatedAt > removed.deletedAt)) return;
  const settings = await resolvedSettingsFor(ctx, podcastId);
  // Added at the follow's own time: the system's (10 minutes back) would lose to a removal
  // that marking it played made a few minutes ago, though it's been unplayed since.
  if (await applyNewEpisodeRule(ctx, newest, settings.newEpisodes, now, at)) {
    await trimToKeepLatest(ctx, podcastId, settings.keepLatestDownloaded, { system: systemAt(now) });
  }
}

/** Unsubscribe. History, queue entries and stats are kept; its Inbox entries are cleared. */
export const unsubscribe = userMutation({
  args: { podcastId: v.id("podcasts"), at: v.number() },
  returns: v.boolean(),
  handler: async (ctx, { podcastId, at: sent }) => {
    const at = clientAt(sent);
    const podcast = await ctx.db.get(podcastId);
    if (!podcast) return false;
    const changed = await setSubscribed(ctx, podcast, false, at);
    if (changed) {
      const inbox = await ctx.db
        .query("episodeStates")
        .withIndex("by_user_podcast_inbox", (q) => q.eq("userId", ctx.userId).eq("podcastId", podcastId).eq("inInbox", true))
        .collect();
      for (const s of inbox) {
        const episode = await ctx.db.get(s.episodeId);
        if (episode) await setInbox(ctx, episode, false, at);
      }
    }
    return changed;
  },
});

/** Your own "private" switch for a show (left out of your year in review). */
export const setPrivate = userMutation({
  args: { podcastId: v.id("podcasts"), isPrivate: v.boolean() },
  returns: v.null(),
  handler: async (ctx, { podcastId, isPrivate }) => {
    const sub = await ensureLibraryRow(ctx, podcastId);
    await ctx.db.patch(sub._id, { isPrivate, updatedAt: Date.now() });
    return null;
  },
});

/** "Mark all played" / "Mark all older as played" on a show. Runs in batches. */
export const markAllPlayed = userMutation({
  args: { podcastId: v.id("podcasts"), at: v.number(), beforePubDate: v.optional(v.number()) },
  returns: v.null(),
  handler: async (ctx, args) => {
    const now = Date.now();
    const at = clientAt(args.at, now);
    // Episodes first seen after this (an offline phone replaying the tap hours later, or a fetch
    // landing while the batches run) weren't on the screen it was tapped on, so they're left alone.
    // The slack covers a phone clock running a little slow; nothing newer than now can be included.
    const cutoff = Math.min(at + CLIENT_CLOCK_SLACK_MS, now);
    await ctx.scheduler.runAfter(0, internal.podcasts.markAllPlayedBatch, { ...args, at, cutoff, userId: ctx.userId, cursor: null });
    return null;
  },
});

export const markAllPlayedBatch = internalMutation({
  args: {
    userId: v.id("users"),
    podcastId: v.id("podcasts"),
    at: v.number(),
    beforePubDate: v.optional(v.number()),
    cutoff: v.optional(v.number()),
    cursor: v.union(v.string(), v.null()),
  },
  returns: v.null(),
  handler: async (rawCtx, { userId, podcastId, at, beforePubDate, cutoff, cursor }) => {
    if (!(await activeUser(rawCtx, userId))) return null;
    const ctx = asUser(rawCtx, userId);
    const page = await ctx.db
      .query("episodes")
      .withIndex("by_podcast_pubDate", (q) =>
        beforePubDate === undefined ? q.eq("podcastId", podcastId) : q.eq("podcastId", podcastId).lt("pubDate", beforePubDate),
      )
      .paginate({ cursor, numItems: 100 });
    // Bulk marking isn't listening, so it doesn't count towards completion stats. (A batch
    // scheduled before `cutoff` existed has none and marks the lot, as it did then.)
    for (const episode of page.page) {
      if (cutoff !== undefined && episode.firstSeenAt > cutoff) continue;
      await setPlayed(ctx, episode, true, at, { countCompletion: false });
    }
    if (!page.isDone) {
      await ctx.scheduler.runAfter(0, internal.podcasts.markAllPlayedBatch, {
        userId,
        podcastId,
        at,
        beforePubDate,
        cutoff,
        cursor: page.continueCursor,
      });
    }
    return null;
  },
});
