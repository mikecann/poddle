import { v, type Infer } from "convex/values";
import type { Doc, Id } from "../_generated/dataModel";
import type { MutationCtx, QueryCtx } from "../_generated/server";
import { vTranscript } from "../schema";
import { enclosureKey } from "./parse";

// Episode upserts from a parsed feed. Only feed-owned fields are ever written;
// user state lives in episodeStates and is never touched here.

export const vIncomingEpisode = v.object({
  guid: v.optional(v.string()),
  enclosureUrl: v.string(),
  enclosureType: v.optional(v.string()),
  enclosureLength: v.optional(v.number()),
  title: v.string(),
  showNotesHtml: v.optional(v.string()),
  summary: v.optional(v.string()),
  link: v.optional(v.string()),
  pubDate: v.optional(v.number()),
  duration: v.optional(v.number()),
  chaptersUrl: v.optional(v.string()),
  chaptersType: v.optional(v.string()),
  transcripts: v.array(vTranscript),
  artworkUrl: v.optional(v.string()),
  season: v.optional(v.number()),
  episodeNumber: v.optional(v.number()),
  episodeType: v.optional(v.string()),
  explicit: v.optional(v.boolean()),
});
export type IncomingEpisode = Infer<typeof vIncomingEpisode>;

/**
 * How far past now an item's own date can be and still count as the newest episode (clock and
 * time zone slop). One dated further out (a typo'd year) would otherwise be "newest" until then.
 */
export const FUTURE_SLACK = 86_400_000;

/**
 * An episode's date for "which is newest" at `now`: its pubDate, unless that's more than a day
 * ahead (a typo'd year), when it counts from when it was first seen. It then doesn't outrank
 * episodes that come after it, and a few hours' time zone slop still sorts as dated.
 */
export function datedAt(episode: Pick<Doc<"episodes">, "pubDate" | "firstSeenAt">, now: number): number | undefined {
  if (episode.pubDate === undefined) return undefined;
  return episode.pubDate > now + FUTURE_SLACK ? episode.firstSeenAt : episode.pubDate;
}

/** "initial": first fetch after subscribing; "import": Overcast import, no new-episode rules. */
export const vIngestMode = v.union(v.literal("initial"), v.literal("normal"), v.literal("import"));
export type IngestMode = Infer<typeof vIngestMode>;

const DAY = 86_400_000;

type Match = { guid?: string; enclosureUrl?: string; title?: string; pubDate?: number };

/** Fallback matches only hit episodes without a GUID of their own (or import ghosts). */
const compatibleWith = (match: Match) => (e: Doc<"episodes">) =>
  !e.guid || e.isGhost || !match.guid || e.guid === match.guid;

export async function findByGuid(ctx: QueryCtx, podcastId: Id<"podcasts">, guid: string | undefined) {
  if (!guid) return null;
  return await ctx.db
    .query("episodes")
    .withIndex("by_podcast_guid", (q) => q.eq("podcastId", podcastId).eq("guid", guid))
    .first();
}

export async function findByEnclosure(ctx: QueryCtx, podcastId: Id<"podcasts">, match: Match) {
  const key = enclosureKey(match.enclosureUrl);
  if (!key) return null;
  const hits = await ctx.db
    .query("episodes")
    .withIndex("by_podcast_enclosureKey", (q) => q.eq("podcastId", podcastId).eq("enclosureKey", key))
    .take(5);
  return hits.find(compatibleWith(match)) ?? null;
}

/** Same title, published within a day of each other. */
export async function findByTitleDate(ctx: QueryCtx, podcastId: Id<"podcasts">, match: Match) {
  if (!match.title || match.pubDate === undefined) return null;
  const hits = await ctx.db
    .query("episodes")
    .withIndex("by_podcast_title", (q) => q.eq("podcastId", podcastId).eq("title", match.title!))
    .take(10);
  return (
    hits.find((e) => compatibleWith(match)(e) && e.pubDate !== undefined && Math.abs(e.pubDate - match.pubDate!) < DAY) ??
    null
  );
}

/** The episode with this web page link, if exactly one has it (many feeds use the show's homepage for every item). */
export async function findByLink(ctx: QueryCtx, podcastId: Id<"podcasts">, link: string | undefined) {
  if (!link) return null;
  const hits = await ctx.db
    .query("episodes")
    .withIndex("by_podcast_link", (q) => q.eq("podcastId", podcastId).eq("link", link))
    .take(2);
  return hits.length === 1 ? hits[0]! : null;
}

/** The only feed episode with this exact title, whatever its date (re-published back catalogues). */
export async function findByUniqueTitle(ctx: QueryCtx, podcastId: Id<"podcasts">, title: string | undefined) {
  if (!title) return null;
  const hits = await ctx.db
    .query("episodes")
    .withIndex("by_podcast_title", (q) => q.eq("podcastId", podcastId).eq("title", title))
    .take(2);
  return hits.length === 1 && !hits[0]!.isGhost ? hits[0]! : null;
}

/**
 * Episode identity: GUID, then enclosure URL (query stripped), then title + pubDate.
 * The fallbacks only match episodes that have no GUID of their own (or ghosts
 * from an import), so two distinct items that share an enclosure aren't merged.
 */
export async function findExistingEpisode(ctx: QueryCtx, podcastId: Id<"podcasts">, match: Match) {
  return (
    (await findByGuid(ctx, podcastId, match.guid)) ??
    (await findByEnclosure(ctx, podcastId, match)) ??
    (await findByTitleDate(ctx, podcastId, match))
  );
}

type FeedFields = Omit<IncomingEpisode, "showNotesHtml">;
const FEED_FIELDS: (keyof FeedFields)[] = [
  "guid",
  "enclosureUrl",
  "enclosureType",
  "enclosureLength",
  "title",
  "summary",
  "link",
  "pubDate",
  "duration",
  "chaptersUrl",
  "chaptersType",
  "transcripts",
  "artworkUrl",
  "season",
  "episodeNumber",
  "episodeType",
  "explicit",
];

function changedFields(existing: Doc<"episodes">, incoming: IncomingEpisode): Partial<Doc<"episodes">> {
  const patch: Record<string, unknown> = {};
  for (const f of FEED_FIELDS) {
    const next = incoming[f];
    // Keep what we know rather than blanking it (e.g. a feed dropping durations).
    if (next === undefined && f !== "chaptersUrl") continue;
    if (JSON.stringify(existing[f]) !== JSON.stringify(next)) patch[f] = next;
  }
  const key = enclosureKey(incoming.enclosureUrl);
  if (existing.enclosureKey !== key) patch.enclosureKey = key;
  if (existing.isGhost) patch.isGhost = false;
  return patch as Partial<Doc<"episodes">>;
}

async function hashNotes(html: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(html));
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, "0")).join("");
}

export async function upsertEpisode(
  ctx: MutationCtx,
  podcastId: Id<"podcasts">,
  incoming: IncomingEpisode,
  now: number,
): Promise<{ episode: Doc<"episodes">; created: boolean }> {
  const existing = await findExistingEpisode(ctx, podcastId, incoming);
  const { showNotesHtml, ...fields } = incoming;
  const notesHash = showNotesHtml !== undefined ? await hashNotes(showNotesHtml) : undefined;
  if (existing) {
    const patch = changedFields(existing, incoming);
    const hasFieldChanges = Object.keys(patch).length > 0;
    const notesChanged = notesHash !== undefined && existing.notesHash !== notesHash;
    if (notesChanged) {
      await upsertNotes(ctx, existing._id, showNotesHtml!, now);
    }
    if (hasFieldChanges) {
      const fullPatch = notesChanged ? { ...patch, notesHash, updatedAt: now } : { ...patch, updatedAt: now };
      await ctx.db.patch("episodes", existing._id, fullPatch);
      return { episode: (await ctx.db.get("episodes", existing._id))!, created: false };
    }
    if (notesChanged) {
      // Stamp notesHash without bumping updatedAt so existing episodes don't churn sync:changes.
      await ctx.db.patch("episodes", existing._id, { notesHash });
      return { episode: { ...existing, notesHash }, created: false };
    }
    return { episode: existing, created: false };
  }
  const episodeId = await ctx.db.insert("episodes", {
    ...fields,
    podcastId,
    enclosureKey: enclosureKey(incoming.enclosureUrl),
    isGhost: false,
    ...(notesHash !== undefined ? { notesHash } : {}),
    firstSeenAt: now,
    updatedAt: now,
  });
  if (showNotesHtml !== undefined) await upsertNotes(ctx, episodeId, showNotesHtml, now);
  return { episode: (await ctx.db.get("episodes", episodeId))!, created: true };
}

async function upsertNotes(ctx: MutationCtx, episodeId: Id<"episodes">, html: string, now: number) {
  const existing = await ctx.db
    .query("episodeNotes")
    .withIndex("by_episode", (q) => q.eq("episodeId", episodeId))
    .unique();
  if (!existing) await ctx.db.insert("episodeNotes", { episodeId, html, updatedAt: now });
  else if (existing.html !== html) await ctx.db.patch("episodeNotes", existing._id, { html, updatedAt: now });
}
