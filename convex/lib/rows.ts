import type { Doc } from "../_generated/dataModel";
import type { UserQueryCtx } from "./auth";
import { showCache } from "./library";
import { stateFor } from "./state";
import type { EpisodeRow } from "./validators";

export function podcastSummary(p: { _id: Doc<"podcasts">["_id"]; title: string; author?: string; artworkUrl?: string; isPrivate: boolean }): EpisodeRow["podcast"] {
  return { _id: p._id, title: p.title, author: p.author, artworkUrl: p.artworkUrl, isPrivate: p.isPrivate };
}

/**
 * Join episodes with this person's state and the show, caching shows across the batch.
 * Callers that join one episode at a time pass one `show` cache for the whole loop,
 * so a show (and its subscription) is read once, not once per episode.
 */
export async function episodeRows(
  ctx: UserQueryCtx,
  episodes: Doc<"episodes">[],
  show: ReturnType<typeof showCache> = showCache(ctx),
): Promise<EpisodeRow[]> {
  const rows: EpisodeRow[] = [];
  for (const episode of episodes) {
    const podcast = await show(episode.podcastId);
    if (!podcast) continue;
    rows.push({ episode, state: await stateFor(ctx, episode._id), podcast: podcastSummary(podcast) });
  }
  return rows;
}
