import type { Id } from "../_generated/dataModel";
import type { EpisodeOrder, QueueOrder } from "./settings";

export type QueueOrderable = {
  item: { orderKey: string; podcastId: Id<"podcasts">; pinned?: boolean };
  publishedAt: number;
  subscribed: boolean;
};

/**
 * Orders a queue that starts sorted by `orderKey`.
 * In `manual` mode the stored `orderKey` order stays as-is.
 * In live mode (`queueOrder` = `newestFirst` / `oldestFirst`), only an episode
 * explicitly pinned as playing (`item.pinned === true`, set by `playNow` /
 * `position: "top"` or auto-advance) stays at index 0; everything else is
 * ordered by `priorityPodcastIds` rank (subscribed shows only), with priority
 * shows sorted by `priorityQueueOrder` and other shows sorted by `queueOrder`,
 * using `orderKey` to break ties.
 */
export function sortQueueEntries<T extends QueueOrderable>(
  entries: T[],
  options: { queueOrder: QueueOrder; priorityQueueOrder: EpisodeOrder; priorityPodcastIds: Id<"podcasts">[] },
): T[] {
  if (options.queueOrder === "manual" || entries.length <= 1) return entries;
  const rank = new Map<string, number>();
  for (const id of options.priorityPodcastIds) {
    if (!rank.has(id)) rank.set(id, rank.size);
  }
  const priorityDirection = options.priorityQueueOrder === "newestFirst" ? -1 : 1;
  const otherDirection = options.queueOrder === "newestFirst" ? -1 : 1;
  const pinnedIndex = entries.findIndex((e) => e.item.pinned === true);
  const head = pinnedIndex >= 0 ? entries[pinnedIndex] : undefined;
  const rest = pinnedIndex >= 0 ? entries.filter((_, i) => i !== pinnedIndex) : [...entries];
  rest.sort((a, b) => {
    const rankA = a.subscribed ? (rank.get(a.item.podcastId) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER;
    const rankB = b.subscribed ? (rank.get(b.item.podcastId) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER;
    if (rankA !== rankB) return rankA - rankB;
    const direction = rankA !== Number.MAX_SAFE_INTEGER ? priorityDirection : otherDirection;
    if (a.publishedAt !== b.publishedAt) return (a.publishedAt - b.publishedAt) * direction;
    return a.item.orderKey < b.item.orderKey ? -1 : a.item.orderKey > b.item.orderKey ? 1 : 0;
  });
  return head ? [head, ...rest] : rest;
}
