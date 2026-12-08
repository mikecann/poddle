/*
 * This oracle owns Up Next's queue mutation and live-sorting promises, checked
 * after each `queue:add`, `queue:playNow`, `queue:move`, `queue:remove`,
 * `queue:clear`, and `settings:updateGlobal` call via `queue:upNext`. It owns
 * `convex/lib/queue.ts` and `convex/lib/queueOrder.ts`.
 *
 * ```ts
 * queue:upNext()                             // → unique episodes, strictly ascending orderKeys, ≤ 1 pinned (always at index 0)
 * queue:add(ep, "top" | "next" | "bottom", at) // → inserts/moves iff at ≥ item's last change and tombstone
 * queue:move(ep, after, before, pin, at)     // → reorders (falling back to before), ignores stale/self ops
 * queue:remove(ep, at) + queue:remove(ep, at2) // → preserves pinned-head LWW watermark against older offline pins
 * queue:clear(at)                            // → removes only items whose orderUpdatedAt ≤ at
 * ```
 *
 * Multi-device offline sync makes pinned-head bookkeeping easy to break in two
 * ways: a follow-up `remove` or `setPlayedState` on an already-removed playing
 * episode can wipe its `wasPinned` tombstone so an older offline pin steals
 * index 0, and dragging another episode above a pinned item in manual mode can
 * leave the old episode pinned at index 1 until switching to live sort snaps it
 * back to the top.
 *
 * Three parts define the contract: the stored manual queue (ordered unique
 * episodes with per-episode LWW timestamps and fractional order keys), the
 * playing pin and deletion tombstones (at most one pinned head, always at index
 * 0, with a separate pinned-removal watermark so later unpinned/duplicate
 * deletes neither erase nor advance it), and the live-sort projection
 * (`queueOrder`, `priorityQueueOrder`, `priorityPodcastIds`, and future-capped
 * episode dates).
 *
 * For every sequence of queue and sort-setting calls, every call completes
 * without throwing, `queue:upNext` holds no duplicate episodes, stored
 * `orderKey`s are strictly ascending, at most one item has `pinned: true`, and
 * any pinned item sits at index 0 in both manual and live modes
 * (`docs/api.md:98,223-228`, `convex/lib/queue.ts:6-10`,
 * `convex/lib/queueOrder.ts:10-18`, Decision by Mike Cann (GitHub mikecann),
 * 2026-12-08: dragging another episode above a pinned head unpins the old head,
 * `pin: true` moves to top, and self-neighbour moves are no-ops). Across
 * arbitrary sequences of `add`, `playNow`, `move`, `remove`, and `clear`
 * (including out-of-order client timestamps), return values, membership, manual
 * order, and pin status match an independent in-memory list + LWW tombstone
 * model (`docs/api.md:224-228,394`, `tests/queue.test.ts:23-127`). Once a
 * pinned episode is active at `t_p` or removed while pinned at `t_d`, no older
 * offline `playNow` or `move(..., pin: true)` with `at < max(t_p, t_d)` can
 * steal index 0, even after a second `remove`, `setPlayedState`, or re-add and
 * remove (`convex/lib/queue.ts:89-90,122,166`, `tests/queue.test.ts:455-495`).
 * In live modes (`newestFirst` / `oldestFirst`), `queue:upNext` places any
 * pinned item first, then subscribed priority shows by shortlist rank sorted by
 * `priorityQueueOrder`, then remaining shows sorted by `queueOrder`, with
 * future dates (> 24h ahead) capped to `firstSeenAt` and `orderKey` breaking
 * ties (`docs/api.md:223`, `convex/lib/queueOrder.ts:10-18`,
 * `convex/lib/ingest.ts:36-46`, `tests/queue.test.ts:303-453`).
 *
 * The oracle drives real Convex mutations in `convex-test` over five episodes
 * across three shows (two subscribed, one unsubscribed, one episode with a
 * typo'd year 2099) while the independent model tracks an in-memory JS array
 * and tombstone map without fractional indexing or Convex DB queries.
 *
 * Limits: timestamps stay in the past relative to `Date.now()` so client-clock
 * clamping (`clientAt`) is not varied here; concurrent same-tick server races
 * are covered by unit tests rather than interleaved async schedules.
 */

import fc from "fast-check";
import { vi } from "vitest";
import { differs, oracleProperty, pass, violation, type Observation } from "@tanstack/oracles";
import { api } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { sortQueueEntries, type QueueOrderable } from "../convex/lib/queueOrder";
import type { EpisodeOrder, QueueOrder } from "../convex/lib/settings";
import { setup } from "./helpers";
import { BASE } from "./seed";

const HOUR = 3_600_000;

/** Five episodes across three shows: subscribed news (0,1), subscribed tech (2,4 with future typo date tying ep 2), unsubscribed guest (3). */
const EPISODE_SPECS = [
  { show: 0, subscribed: true, title: "news-old", pubDate: BASE - 8 * HOUR, firstSeenAt: BASE - 10 * HOUR },
  { show: 0, subscribed: true, title: "news-new", pubDate: BASE - 1 * HOUR, firstSeenAt: BASE - 10 * HOUR },
  { show: 1, subscribed: true, title: "tech-mid", pubDate: BASE - 6 * HOUR, firstSeenAt: BASE - 10 * HOUR },
  { show: 2, subscribed: false, title: "guest-unsub", pubDate: BASE - 2 * HOUR, firstSeenAt: BASE - 10 * HOUR },
  { show: 1, subscribed: true, title: "tech-future", pubDate: Date.UTC(2099, 0, 1), firstSeenAt: BASE - 6 * HOUR },
] as const;

const EFFECTIVE_DATES = EPISODE_SPECS.map((spec) =>
  spec.pubDate > BASE + 24 * HOUR ? spec.firstSeenAt : spec.pubDate,
);

const SHOW_SPECS = [
  { title: "news", subscribed: true },
  { title: "tech", subscribed: true },
  { title: "guest", subscribed: false },
] as const;

type QueueAction =
  | { readonly kind: "add"; readonly ep: number; readonly position: "top" | "next" | "bottom"; readonly tick: number }
  | { readonly kind: "playNow"; readonly ep: number; readonly tick: number }
  | {
      readonly kind: "move";
      readonly ep: number;
      readonly after: number | null;
      readonly before: number | null | undefined;
      readonly pin: boolean;
      readonly tick: number;
    }
  | { readonly kind: "remove"; readonly ep: number; readonly tick: number }
  | { readonly kind: "markPlayed"; readonly ep: number; readonly tick: number }
  | { readonly kind: "markUnplayed"; readonly ep: number; readonly tick: number }
  | { readonly kind: "clear"; readonly tick: number }
  | {
      readonly kind: "setOrder";
      readonly queueOrder: QueueOrder;
      readonly priorityQueueOrder: EpisodeOrder;
      readonly priorityShows: ReadonlyArray<number>;
      readonly tick: number;
    };

type QueueHistory = {
  readonly actions: ReadonlyArray<QueueAction>;
};

type QueueEntryView = {
  readonly ep: number;
  readonly pinned: boolean;
};

type StepObservation = {
  readonly ok: true;
  readonly ret: boolean | number;
  readonly view: ReadonlyArray<QueueEntryView>;
  readonly orderKeys: ReadonlyArray<string>;
  readonly updatedAts: ReadonlyArray<number>;
  readonly removedDocIdMatches?: boolean;
  readonly queueOrder: QueueOrder;
} | {
  readonly ok: false;
  readonly error: string;
};

type ModelItem = {
  ep: number;
  updatedAt: number;
  pinned: boolean;
};

type ModelTombstone = {
  deletedAt: number;
  pinnedDeletedAt?: number;
};

type ModelStepResult = {
  readonly ret: boolean | number;
  readonly view: ReadonlyArray<QueueEntryView>;
  readonly queueOrder: QueueOrder;
};

const epArb = fc.integer({ min: 0, max: EPISODE_SPECS.length - 1 });
const tickArb = fc.integer({ min: 1, max: 60 });
const showArb = fc.integer({ min: 0, max: SHOW_SPECS.length - 1 });

const actionArb: fc.Arbitrary<QueueAction> = fc.oneof(
  {
    weight: 4,
    arbitrary: fc.record({
      kind: fc.constant("add" as const),
      ep: epArb,
      position: fc.constantFrom("top" as const, "next" as const, "bottom" as const),
      tick: tickArb,
    }),
  },
  {
    weight: 3,
    arbitrary: fc.record({
      kind: fc.constant("playNow" as const),
      ep: epArb,
      tick: tickArb,
    }),
  },
  {
    weight: 4,
    arbitrary: fc.record({
      kind: fc.constant("move" as const),
      ep: epArb,
      after: fc.oneof(fc.constant(null), epArb),
      before: fc.oneof(fc.constant(undefined), fc.constant(null), epArb),
      pin: fc.boolean(),
      tick: tickArb,
    }),
  },
  {
    weight: 3,
    arbitrary: fc.record({
      kind: fc.constant("remove" as const),
      ep: epArb,
      tick: tickArb,
    }),
  },
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("markPlayed" as const),
      ep: epArb,
      tick: tickArb,
    }),
  },
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("markUnplayed" as const),
      ep: epArb,
      tick: tickArb,
    }),
  },
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("clear" as const),
      tick: tickArb,
    }),
  },
  {
    weight: 2,
    arbitrary: fc.record({
      kind: fc.constant("setOrder" as const),
      queueOrder: fc.constantFrom<QueueOrder>("manual", "newestFirst", "oldestFirst"),
      priorityQueueOrder: fc.constantFrom<EpisodeOrder>("newestFirst", "oldestFirst"),
      priorityShows: fc.array(showArb, { minLength: 0, maxLength: 4 }),
      tick: tickArb,
    }),
  },
);

const historyArb: fc.Arbitrary<QueueHistory> = fc.record({
  actions: fc.array(actionArb, { minLength: 1, maxLength: 10 }),
});

const manualActionArb: fc.Arbitrary<QueueAction> = fc.oneof(
  {
    weight: 4,
    arbitrary: fc.record({
      kind: fc.constant("add" as const),
      ep: epArb,
      position: fc.constantFrom("top" as const, "next" as const, "bottom" as const),
      tick: tickArb,
    }),
  },
  {
    weight: 3,
    arbitrary: fc.record({
      kind: fc.constant("playNow" as const),
      ep: epArb,
      tick: tickArb,
    }),
  },
  {
    weight: 5,
    arbitrary: fc.record({
      kind: fc.constant("move" as const),
      ep: epArb,
      after: fc.oneof(fc.constant(null), epArb),
      before: fc.oneof(fc.constant(undefined), fc.constant(null), epArb),
      pin: fc.boolean(),
      tick: tickArb,
    }),
  },
  {
    weight: 3,
    arbitrary: fc.record({
      kind: fc.constant("remove" as const),
      ep: epArb,
      tick: tickArb,
    }),
  },
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("clear" as const),
      tick: tickArb,
    }),
  },
);

const manualHistoryArb: fc.Arbitrary<QueueHistory> = fc.record({
  actions: fc.array(manualActionArb, { minLength: 1, maxLength: 10 }),
});

const toAt = (tick: number) => BASE + tick * 1000;

/**
 * Independent in-memory Up Next model: tracks manual order in a plain array,
 * per-episode LWW timestamps and tombstones (with a separate pinned-removal
 * watermark), and projects live/priority sort from scratch without fractional
 * keys or Convex DB queries.
 */
function runModel(history: QueueHistory): ReadonlyArray<ModelStepResult> {
  let list: ModelItem[] = [];
  const tombstones = new Map<number, ModelTombstone>();
  const playedState = new Map<number, { played: boolean; updatedAt: number }>();
  let queueOrder: QueueOrder = "manual";
  let priorityQueueOrder: EpisodeOrder = "newestFirst";
  let priorityShows: number[] = [];
  const settingTimes = { queueOrder: 0, priorityQueueOrder: 0, priorityPodcastIds: 0 };

  const hasNewerActivePin = (excludeEp: number, at: number) =>
    list.some((item) => item.pinned && item.ep !== excludeEp && item.updatedAt > at);

  const hasNewerPin = (excludeEp: number, at: number) => {
    if (hasNewerActivePin(excludeEp, at)) return true;
    for (const tomb of tombstones.values()) {
      if (tomb.pinnedDeletedAt !== undefined && tomb.pinnedDeletedAt > at) return true;
    }
    return false;
  };

  const clearOtherPins = (keepEp: number, at: number) => {
    for (const item of list) {
      if (item.pinned && item.ep !== keepEp && item.updatedAt <= at) {
        item.pinned = false;
      }
    }
  };

  const doRemove = (ep: number, at: number): boolean => {
    const idx = list.findIndex((x) => x.ep === ep);
    const existing = idx >= 0 ? list[idx] : undefined;
    if (existing && existing.updatedAt > at) return false;
    if (idx >= 0) list.splice(idx, 1);
    const prev = tombstones.get(ep);
    const pinnedDeletedAt = existing?.pinned
      ? Math.max(prev?.pinnedDeletedAt ?? -Infinity, at)
      : prev?.pinnedDeletedAt;
    tombstones.set(ep, {
      deletedAt: Math.max(prev?.deletedAt ?? -Infinity, at),
      ...(pinnedDeletedAt !== undefined ? { pinnedDeletedAt } : {}),
    });
    return existing !== undefined;
  };

  const doAdd = (ep: number, position: "top" | "next" | "bottom", at: number): boolean => {
    const tomb = tombstones.get(ep);
    if (tomb && tomb.deletedAt > at) return false;
    const existingIdx = list.findIndex((x) => x.ep === ep);
    const existing = existingIdx >= 0 ? list[existingIdx] : undefined;
    if (existing && existing.updatedAt > at) return false;

    const wantPin = position === "top";
    const newerPin = wantPin && hasNewerPin(ep, at);
    const effectivePos = newerPin ? "next" : position;
    const pinned = wantPin && !newerPin;

    const others = list.filter((x) => x.ep !== ep);
    const item: ModelItem = { ep, updatedAt: at, pinned };
    if (effectivePos === "bottom") {
      others.push(item);
    } else if (effectivePos === "top" || others.length === 0) {
      others.unshift(item);
    } else {
      others.splice(1, 0, item);
    }
    list = others;
    if (pinned) clearOtherPins(ep, at);
    return true;
  };

  const doMove = (
    ep: number,
    after: number | null,
    before: number | null | undefined,
    pin: boolean,
    at: number,
  ): boolean => {
    const existing = list.find((x) => x.ep === ep);
    if (!existing || existing.updatedAt > at) return false;
    if (pin && hasNewerPin(ep, at)) return false;

    const others = list.filter((x) => x.ep !== ep);
    let insertAt: number | undefined;
    let nextPinned = existing.pinned;
    let shouldClearOthers = false;

    if (pin) {
      insertAt = 0;
      nextPinned = true;
      shouldClearOthers = true;
    } else if (after === null) {
      if (hasNewerActivePin(ep, at)) {
        insertAt = Math.min(1, others.length);
      } else {
        insertAt = 0;
        shouldClearOthers = true;
      }
    } else if (after === ep) {
      return false;
    } else {
      const afterIdx = others.findIndex((x) => x.ep === after);
      if (afterIdx >= 0) {
        insertAt = afterIdx + 1;
        nextPinned = false;
      } else if (before !== null && before !== undefined) {
        if (before === ep) return false;
        const beforeIdx = others.findIndex((x) => x.ep === before);
        if (beforeIdx >= 0) {
          insertAt = beforeIdx;
          nextPinned = false;
        }
      } else if (before === null) {
        insertAt = others.length;
        nextPinned = false;
      }
    }

    if (insertAt === undefined) return false;
    const updated: ModelItem = { ep, updatedAt: at, pinned: nextPinned };
    others.splice(insertAt, 0, updated);
    list = others;
    if (shouldClearOthers) clearOtherPins(ep, at);
    return true;
  };

  const projectView = (): ReadonlyArray<QueueEntryView> => {
    if (queueOrder === "manual" || list.length <= 1) {
      return list.map((x) => ({ ep: x.ep, pinned: x.pinned }));
    }
    const rank = new Map<number, number>();
    for (const s of priorityShows) {
      if (!rank.has(s)) rank.set(s, rank.size);
    }
    const pDir = priorityQueueOrder === "newestFirst" ? -1 : 1;
    const oDir = queueOrder === "newestFirst" ? -1 : 1;
    const pinnedIdx = list.findIndex((x) => x.pinned);
    const head = pinnedIdx >= 0 ? list[pinnedIdx] : undefined;
    const rest = list
      .map((item, idx) => ({ item, idx }))
      .filter((_, i) => i !== pinnedIdx);
    rest.sort((a, b) => {
      const specA = EPISODE_SPECS[a.item.ep]!;
      const specB = EPISODE_SPECS[b.item.ep]!;
      const rankA = specA.subscribed ? (rank.get(specA.show) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER;
      const rankB = specB.subscribed ? (rank.get(specB.show) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER;
      if (rankA !== rankB) return rankA - rankB;
      const dir = rankA !== Number.MAX_SAFE_INTEGER ? pDir : oDir;
      const dateA = EFFECTIVE_DATES[a.item.ep]!;
      const dateB = EFFECTIVE_DATES[b.item.ep]!;
      if (dateA !== dateB) return (dateA - dateB) * dir;
      return a.idx - b.idx;
    });
    const ordered = head ? [head, ...rest.map((r) => r.item)] : rest.map((r) => r.item);
    return ordered.map((x) => ({ ep: x.ep, pinned: x.pinned }));
  };

  const results: ModelStepResult[] = [];
  for (const action of history.actions) {
    const at = toAt(action.tick);
    let ret: boolean | number = true;
    switch (action.kind) {
      case "add":
        ret = doAdd(action.ep, action.position, at);
        break;
      case "playNow":
        ret = doAdd(action.ep, "top", at);
        break;
      case "move":
        ret = doMove(action.ep, action.after, action.before, action.pin, at);
        break;
      case "remove":
        ret = doRemove(action.ep, at);
        break;
      case "markPlayed":
      case "markUnplayed": {
        const played = action.kind === "markPlayed";
        // Finishing takes it out of Up Next exactly as a remove at the same time would, whatever
        // order the played marks arrive in (Decision by Mike Cann, 2026-12-08).
        if (played) doRemove(action.ep, at);
        // The played mark itself is last-writer-wins on the client's time; it reports a change.
        const cur = playedState.get(action.ep) ?? { played: false, updatedAt: 0 };
        if (at < cur.updatedAt) {
          ret = false;
        } else {
          playedState.set(action.ep, { played, updatedAt: at });
          ret = cur.played !== played;
        }
        break;
      }
      case "clear": {
        let removed = 0;
        for (const item of [...list]) {
          if (item.updatedAt <= at && doRemove(item.ep, at)) removed++;
        }
        ret = removed;
        break;
      }
      case "setOrder": {
        if (at >= settingTimes.queueOrder) {
          queueOrder = action.queueOrder;
          settingTimes.queueOrder = at;
        }
        if (at >= settingTimes.priorityQueueOrder) {
          priorityQueueOrder = action.priorityQueueOrder;
          settingTimes.priorityQueueOrder = at;
        }
        if (at >= settingTimes.priorityPodcastIds) {
          const deduped = [...new Set(action.priorityShows)].filter((s) => SHOW_SPECS[s]!.subscribed);
          priorityShows = deduped;
          settingTimes.priorityPodcastIds = at;
        }
        ret = true;
        break;
      }
    }
    results.push({ ret, view: projectView(), queueOrder });
  }
  return results;
}

/** Drive the real Convex backend in `convex-test` and observe after each action. */
async function driveQueue(
  history: QueueHistory,
  observe: (checkpoint: string, value: unknown) => void,
): Promise<void> {
  vi.useFakeTimers();
  let serverClock = BASE + 1_000_000;
  vi.setSystemTime(serverClock);
  try {
    const t = setup();
    const userId = await t.userId();
    const { podcastIds, episodeIds } = await t.run(async (ctx) => {
      const pIds: Id<"podcasts">[] = [];
      for (const [i, show] of SHOW_SPECS.entries()) {
        const pid = await ctx.db.insert("podcasts", {
          feedUrl: `https://feeds.example.com/${show.title}-${i}.xml`,
          title: show.title,
          isPrivate: false,
          episodeCount: 2,
          createdAt: BASE,
          updatedAt: BASE,
        });
        await ctx.db.insert("subscriptions", {
          userId,
          podcastId: pid,
          subscribed: show.subscribed,
          subscribedAt: show.subscribed ? BASE : undefined,
          subscriptionUpdatedAt: BASE,
          addedAt: BASE,
          updatedAt: BASE,
        });
        pIds.push(pid);
      }
      const eIds: Id<"episodes">[] = [];
      for (const [i, spec] of EPISODE_SPECS.entries()) {
        const eid = await ctx.db.insert("episodes", {
          podcastId: pIds[spec.show]!,
          title: spec.title,
          guid: `oracle-ep-${i}`,
          enclosureUrl: `https://cdn.example.com/oracle-${i}.mp3`,
          pubDate: spec.pubDate,
          duration: 1800,
          transcripts: [],
          isGhost: false,
          firstSeenAt: spec.firstSeenAt,
          updatedAt: BASE,
        });
        eIds.push(eid);
      }
      return { podcastIds: pIds, episodeIds: eIds };
    });

    const epIndex = new Map<string, number>(episodeIds.map((id, i) => [id as string, i]));
    const lastRowIdByEp = new Map<number, string>();
    let queuedEps = new Set<number>();
    let currentQueueOrder: QueueOrder = "manual";

    const steps: StepObservation[] = [];
    for (const action of history.actions) {
      serverClock += 1000;
      vi.setSystemTime(serverClock);
      const at = toAt(action.tick);
      try {
        let ret: boolean | number = true;
        let removedDocIdMatches: boolean | undefined;
        switch (action.kind) {
          case "add":
            ret = await t.mutation(api.queue.add, {
              episodeId: episodeIds[action.ep]!,
              position: action.position,
              at,
            });
            break;
          case "playNow":
            ret = await t.mutation(api.queue.playNow, {
              episodeId: episodeIds[action.ep]!,
              at,
            });
            break;
          case "move":
            ret = await t.mutation(api.queue.move, {
              episodeId: episodeIds[action.ep]!,
              afterEpisodeId: action.after === null ? null : episodeIds[action.after]!,
              beforeEpisodeId:
                action.before === undefined ? undefined : action.before === null ? null : episodeIds[action.before]!,
              pin: action.pin,
              at,
            });
            break;
          case "remove": {
            const prevDocId = lastRowIdByEp.get(action.ep);
            ret = await t.mutation(api.queue.remove, {
              episodeId: episodeIds[action.ep]!,
              at,
            });
            if (ret === true && prevDocId) {
              const delPage: { page: ReadonlyArray<Record<string, unknown>> } = await t.query(api.sync.changes, {
                table: "deletions",
                since: 0,
                paginationOpts: { numItems: 50, cursor: null },
              });
              const tomb = delPage.page.find((d) => d.episodeId === episodeIds[action.ep]);
              removedDocIdMatches = tomb?.docId === prevDocId;
            }
            break;
          }
          case "markPlayed":
          case "markUnplayed": {
            const wasQueued = queuedEps.has(action.ep);
            const prevDocId = lastRowIdByEp.get(action.ep);
            ret = await t.mutation(api.episodes.setPlayedState, {
              episodeId: episodeIds[action.ep]!,
              played: action.kind === "markPlayed",
              at,
            });
            // A finish that took the row out must leave a removal record naming that row, as an
            // explicit remove does: devices drop their cached row by it.
            const after = await t.query(api.queue.upNext, {});
            const stillQueued = after.some((r) => r.item.episodeId === episodeIds[action.ep]);
            if (wasQueued && !stillQueued && prevDocId) {
              const delPage: { page: ReadonlyArray<Record<string, unknown>> } = await t.query(api.sync.changes, {
                table: "deletions",
                since: 0,
                paginationOpts: { numItems: 50, cursor: null },
              });
              const tomb = delPage.page.find((d) => d.episodeId === episodeIds[action.ep]);
              removedDocIdMatches = tomb?.docId === prevDocId;
            }
            break;
          }
          case "clear":
            ret = await t.mutation(api.queue.clear, { at });
            break;
          case "setOrder": {
            const applied = await t.mutation(api.settings.updateGlobal, {
              at,
              patch: {
                queueOrder: action.queueOrder,
                priorityQueueOrder: action.priorityQueueOrder,
                priorityPodcastIds: action.priorityShows.map((s) => podcastIds[s]!),
              },
            });
            if (applied.includes("queueOrder")) currentQueueOrder = action.queueOrder;
            ret = true;
            break;
          }
        }
        const q = await t.query(api.queue.upNext, {});
        for (const r of q) lastRowIdByEp.set(epIndex.get(r.item.episodeId as string)!, r.item._id as string);
        queuedEps = new Set(q.map((r) => epIndex.get(r.item.episodeId as string)!));
        steps.push({
          ok: true,
          ret,
          view: q.map((r) => ({ ep: epIndex.get(r.item.episodeId as string)!, pinned: r.item.pinned === true })),
          orderKeys: q.map((r) => r.item.orderKey),
          updatedAts: q.map((r) => r.item.updatedAt),
          ...(removedDocIdMatches !== undefined ? { removedDocIdMatches } : {}),
          queueOrder: currentQueueOrder,
        });
      } catch (err) {
        const e = err as Error;
        steps.push({ ok: false, error: `${e.name}: ${e.message}` });
        break;
      }
    }
    observe("steps", steps);
  } finally {
    vi.useRealTimers();
  }
}

function readSteps(trace: ReadonlyArray<Observation>): ReadonlyArray<StepObservation> {
  return (trace.find((o) => o.checkpoint === "steps")?.value ?? []) as ReadonlyArray<StepObservation>;
}

const FIXED_SEEDS = [20261208] as const;

// ---------------------------------------------------------------------------
// Law 1: Structural integrity & pinned-at-index-0 invariant
// ---------------------------------------------------------------------------

oracleProperty({
  id: "queue.integrity",
  owns: ["convex/lib/queue.ts", "convex/lib/queueOrder.ts"],
  law: {
    statement:
      "For every sequence of queue and sort-order calls, every call completes without throwing, queue:upNext has no duplicate episodes, manual orderKeys are strictly ascending, at most one item has pinned: true, and any pinned item is at index 0 in both manual and live modes.",
    authority:
      "docs/api.md:98,223-228; convex/lib/queue.ts:6-10; convex/lib/queueOrder.ts:10-18; Decision by Mike Cann (GitHub mikecann), 2026-12-08: dragging another episode above a pinned head unpins the old head and pin: true always moves to index 0",
    limits: "Client timestamps stay in the past relative to Date.now() so clock clamping is not exercised.",
  },
  histories: {
    arbitrary: historyArb,
    runs: 25,
    bases: 1,
    fixedSeeds: FIXED_SEEDS,
    states: ["drag-above-pinned", "move-pin-with-non-null-after", "live-and-manual-switch", "drag-pinned-head-down"],
    constructed: [
      {
        // Dragging the playing episode itself down unpins it, and that row has to change for sync.
        name: "drag-pinned-head-down-bumps-it",
        enters: ["drag-pinned-head-down"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "playNow", ep: 0, tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 11 },
            { kind: "move", ep: 0, after: 1, before: null, pin: false, tick: 20 },
          ],
        }),
      },
      {
        name: "drag-other-above-pinned-head",
        enters: ["drag-above-pinned"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "playNow", ep: 0, tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 11 },
            { kind: "move", ep: 1, after: null, before: 0, pin: false, tick: 20 },
          ],
        }),
      },
      {
        name: "move-pin-true-with-non-null-after",
        enters: ["move-pin-with-non-null-after"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 1 },
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "add", ep: 2, position: "bottom", tick: 3 },
            { kind: "move", ep: 2, after: 0, before: 1, pin: true, tick: 10 },
          ],
        }),
      },
      {
        name: "switch-between-live-and-manual",
        enters: ["live-and-manual-switch"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "playNow", ep: 0, tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 11 },
            { kind: "setOrder", queueOrder: "newestFirst", priorityQueueOrder: "newestFirst", priorityShows: [0], tick: 12 },
            { kind: "setOrder", queueOrder: "manual", priorityQueueOrder: "newestFirst", priorityShows: [0], tick: 13 },
          ],
        }),
      },
    ],
  },
  model: () => ({ intact: true }),
  reached: (history) => {
    const r: string[] = [];
    const hasDragAbove = history.actions.some((a) => a.kind === "move" && a.after === null && !a.pin);
    if (hasDragAbove && history.actions.some((a) => a.kind === "playNow")) r.push("drag-above-pinned");
    // The episode played with Play now is later moved below another one itself.
    const played = new Set(history.actions.filter((a) => a.kind === "playNow").map((a) => a.ep));
    if (history.actions.some((a) => a.kind === "move" && !a.pin && a.after !== null && played.has(a.ep))) {
      r.push("drag-pinned-head-down");
    }
    if (history.actions.some((a) => a.kind === "move" && a.pin && a.after !== null)) {
      r.push("move-pin-with-non-null-after");
    }
    if (
      history.actions.some((a) => a.kind === "setOrder" && a.queueOrder !== "manual") &&
      history.actions.some((a) => a.kind === "setOrder" && a.queueOrder === "manual")
    ) {
      r.push("live-and-manual-switch");
    }
    return r;
  },
  driver: driveQueue,
  check: (_history, trace) => {
    const steps = readSteps(trace);
    for (const [i, step] of steps.entries()) {
      if (!step.ok) {
        return violation(`step[${i}]`, `queue call threw ${step.error}`, "integrity", { actual: step, expected: { ok: true } });
      }
      const seen = new Set<number>();
      for (const item of step.view) {
        if (seen.has(item.ep)) {
          return violation(`step[${i}]`, `duplicate episode ${item.ep} in queue`, "integrity");
        }
        seen.add(item.ep);
      }
      const pinnedIndices = step.view.flatMap((item, idx) => (item.pinned ? [idx] : []));
      if (pinnedIndices.length > 1) {
        return violation(`step[${i}]`, `multiple pinned items at indices ${pinnedIndices.join(",")}`, "integrity", {
          actual: pinnedIndices,
          expected: "at most 1 pinned item",
        });
      }
      if (pinnedIndices.length === 1 && pinnedIndices[0] !== 0) {
        return violation(`step[${i}]`, `pinned item at index ${pinnedIndices[0]} instead of 0`, "integrity", {
          actual: step.view,
          expected: "pinned item at index 0",
        });
      }
      if (step.queueOrder === "manual") {
        for (let k = 1; k < step.orderKeys.length; k++) {
          if (step.orderKeys[k - 1]! >= step.orderKeys[k]!) {
            return violation(`step[${i}]`, `manual orderKeys not strictly ascending`, "integrity", {
              actual: step.orderKeys,
              expected: "strictly ascending orderKeys",
            });
          }
        }
      }
      if (i > 0) {
        const prev = steps[i - 1]!;
        if (prev.ok) {
          for (let j = 0; j < step.view.length; j++) {
            const curItem = step.view[j]!;
            const prevIdx = prev.view.findIndex((x) => x.ep === curItem.ep);
            if (prevIdx >= 0 && prev.view[prevIdx]!.pinned && !curItem.pinned) {
              if (step.updatedAts[j]! <= prev.updatedAts[prevIdx]!) {
                return violation(
                  `step[${i}]`,
                  `unpinned episode ${curItem.ep} did not bump updatedAt for sync:changes`,
                  "integrity",
                  { actual: step.updatedAts[j], expected: `> ${prev.updatedAts[prevIdx]}` },
                );
              }
            }
          }
        }
      }
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects pinned item displaced to index 1 in manual mode",
      law: "integrity",
      history: { constructed: "drag-other-above-pinned-head" },
      corrupt: () => [
        {
          checkpoint: "steps",
          value: [
            {
              ok: true,
              ret: true,
              view: [
                { ep: 1, pinned: false },
                { ep: 0, pinned: true },
              ],
              orderKeys: ["Zz", "a0"],
              updatedAts: [2, 1],
              queueOrder: "manual",
            },
          ],
        },
      ],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 2: Manual queue state-machine equivalence
// ---------------------------------------------------------------------------

oracleProperty({
  id: "queue.manual-state-machine",
  owns: ["convex/lib/queue.ts"],
  law: {
    statement:
      "For every sequence of add, playNow, move (with after/before fallback and pin), remove, and clear calls in manual mode (including out-of-order client timestamps), return values, membership, order, and pinned status match the independent in-memory queue model at every step.",
    authority:
      "docs/api.md:224-228,394; convex/lib/queue.ts:6-10,109-233; tests/queue.test.ts:23-127; Decision by Mike Cann (GitHub mikecann), 2026-12-08: self-neighbour moves are no-ops and dragging above a pinned head unpins it",
    limits: "Runs in manual mode; live sorting is verified separately by queue.live-priority-sort.",
  },
  histories: {
    arbitrary: manualHistoryArb,
    runs: 25,
    bases: 1,
    fixedSeeds: FIXED_SEEDS,
    states: [
      "move-self-before-null",
      "move-between-neighbours",
      "move-fallback-before-middle",
      "move-fallback-bottom",
      "move-no-valid-anchor",
      "move-unpins-dragged-head",
      "stale-drag-above-newer-pin",
      "exact-timestamp-ties",
      "clear-partial-lww",
      "stale-add-blocked-by-tombstone",
      "re-add-at-its-last-change",
      "stale-remove-after-move",
    ],
    constructed: [
      {
        name: "self-neighbour-move-with-before-null",
        enters: ["move-self-before-null"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 1 },
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "add", ep: 2, position: "bottom", tick: 3 },
            { kind: "move", ep: 1, after: 1, before: null, pin: false, tick: 10 },
          ],
        }),
      },
      {
        name: "move-between-existing-neighbours-including-adjacent",
        enters: ["move-between-neighbours"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 1 },
            { kind: "add", ep: 3, position: "bottom", tick: 2 },
            { kind: "add", ep: 1, position: "bottom", tick: 3 },
            { kind: "add", ep: 2, position: "bottom", tick: 4 },
            // `after: 0` takes precedence over `before: 1` when `3` sits between them -> [0, 2, 3, 1]
            { kind: "move", ep: 2, after: 0, before: 1, pin: false, tick: 5 },
            // Repeat when `2` is already directly after `0` (tests itemAfter excluding self)
            { kind: "move", ep: 2, after: 0, before: 1, pin: false, tick: 6 },
          ],
        }),
      },
      {
        name: "move-falls-back-to-before-middle-neighbour-and-adjacent",
        enters: ["move-fallback-before-middle"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 1 },
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "add", ep: 2, position: "bottom", tick: 3 },
            // Fallback before middle item `1` (no gap between 0="a0" and 1="a1", so prev="a0" matters)
            { kind: "move", ep: 2, after: 4, before: 1, pin: false, tick: 10 },
            // Repeat when `2` is already directly before `1` (tests itemBefore excluding self)
            { kind: "move", ep: 2, after: 4, before: 1, pin: false, tick: 11 },
            // Fallback before index-0 item `0` (tests prev === null)
            { kind: "move", ep: 1, after: 4, before: 0, pin: false, tick: 12 },
          ],
        }),
      },
      {
        name: "move-falls-back-to-bottom-when-after-gone",
        enters: ["move-fallback-bottom"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 1 },
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "add", ep: 2, position: "bottom", tick: 3 },
            { kind: "remove", ep: 2, tick: 5 },
            { kind: "move", ep: 0, after: 2, before: null, pin: false, tick: 10 },
          ],
        }),
      },
      {
        name: "move-returns-false-when-anchors-gone-or-before-self",
        enters: ["move-no-valid-anchor"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 1 },
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "remove", ep: 0, tick: 5 },
            { kind: "move", ep: 1, after: 0, before: undefined, pin: false, tick: 10 },
            { kind: "move", ep: 1, after: 0, before: 1, pin: false, tick: 11 },
            { kind: "move", ep: 1, after: 0, before: 2, pin: false, tick: 12 },
          ],
        }),
      },
      {
        name: "drag-pinned-head-down-unpins-it",
        enters: ["move-unpins-dragged-head"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "playNow", ep: 0, tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 11 },
            { kind: "add", ep: 2, position: "bottom", tick: 12 },
            // Moving another item below the pinned head keeps episode 0 pinned
            { kind: "move", ep: 1, after: 2, before: null, pin: false, tick: 15 },
            // Dragging the pinned head itself down unpins it
            { kind: "move", ep: 0, after: 1, before: null, pin: false, tick: 20 },
          ],
        }),
      },
      {
        name: "stale-drag-to-top-loses-to-newer-active-pin",
        enters: ["stale-drag-above-newer-pin"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 1 },
            { kind: "playNow", ep: 0, tick: 50 },
            { kind: "move", ep: 1, after: null, before: 0, pin: false, tick: 20 },
          ],
        }),
      },
      {
        name: "exact-timestamp-ties-apply-last-writer",
        enters: ["exact-timestamp-ties"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 10 },
            { kind: "remove", ep: 0, tick: 10 },
            { kind: "add", ep: 0, position: "bottom", tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 10 },
            { kind: "move", ep: 1, after: null, before: 0, pin: false, tick: 10 },
            { kind: "playNow", ep: 0, tick: 20 },
            { kind: "playNow", ep: 1, tick: 20 },
            { kind: "clear", tick: 20 },
          ],
        }),
      },
      {
        name: "clear-keeps-newer-items-and-tombstone-blocks-stale-add",
        enters: ["clear-partial-lww", "stale-add-blocked-by-tombstone"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 30 },
            { kind: "clear", tick: 20 },
            { kind: "add", ep: 0, position: "bottom", tick: 15 },
          ],
        }),
      },
      {
        // Added at 10, then added again at exactly 10 from another device: the tie goes to the
        // later arrival, so it moves to the bottom.
        name: "re-add-at-the-same-time-as-its-last-change-moves-it",
        enters: ["re-add-at-its-last-change"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 11 },
            { kind: "add", ep: 0, position: "bottom", tick: 10 },
          ],
        }),
      },
      {
        // Moved at 30; a remove from 20 arrives afterwards. The move is the newer change, so it stays.
        name: "remove-older-than-a-move-leaves-it",
        enters: ["stale-remove-after-move"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 10 },
            { kind: "add", ep: 1, position: "bottom", tick: 11 },
            { kind: "move", ep: 0, after: 1, before: null, pin: false, tick: 30 },
            { kind: "remove", ep: 0, tick: 20 },
          ],
        }),
      },
    ],
  },
  model: runModel,
  reached: (history) => {
    const r: string[] = [];
    if (history.actions.some((a) => a.kind === "move" && a.after === a.ep && a.before === null && !a.pin)) {
      r.push("move-self-before-null");
    }
    if (
      history.actions.some((a) => a.kind === "move" && a.ep === 2 && a.after === 0 && a.before === 1 && !a.pin)
    ) {
      r.push("move-between-neighbours");
    }
    if (
      history.actions.some((a) => a.kind === "move" && a.ep === 2 && a.after === 4 && a.before === 1 && !a.pin)
    ) {
      r.push("move-fallback-before-middle");
    }
    if (history.actions.some((a) => a.kind === "move" && a.after !== null && a.after !== a.ep && a.before === null && !a.pin)) {
      r.push("move-fallback-bottom");
    }
    if (
      history.actions.some((a) => a.kind === "move" && a.after === 0 && a.before === undefined && !a.pin) &&
      history.actions.some((a) => a.kind === "move" && a.after === 0 && a.before === 1 && !a.pin)
    ) {
      r.push("move-no-valid-anchor");
    }
    if (history.actions.some((a) => a.kind === "playNow") && history.actions.some((a) => a.kind === "move" && a.after !== null && !a.pin)) {
      r.push("move-unpins-dragged-head");
    }
    if (
      history.actions.some((a) => a.kind === "playNow" && a.tick === 50) &&
      history.actions.some((a) => a.kind === "move" && a.after === null && !a.pin && a.tick === 20)
    ) {
      r.push("stale-drag-above-newer-pin");
    }
    if (
      history.actions.some((a) => a.kind === "add" && a.tick === 10) &&
      history.actions.some((a) => a.kind === "remove" && a.tick === 10) &&
      history.actions.some((a) => a.kind === "clear" && a.tick === 20)
    ) {
      r.push("exact-timestamp-ties");
    }
    if (history.actions.some((a) => a.kind === "clear")) r.push("clear-partial-lww");
    const steps = runModel(history);
    if (steps.some((s, i) => history.actions[i]?.kind === "add" && s.ret === false)) {
      r.push("stale-add-blocked-by-tombstone");
    }
    // An add of an episode already queued, stamped at the same time as that row's last change.
    const lastChange = new Map<number, number>();
    history.actions.forEach((a) => {
      if (a.kind === "add" && lastChange.get(a.ep) === a.tick) r.push("re-add-at-its-last-change");
      if (a.kind === "add" || a.kind === "move") lastChange.set(a.ep, a.tick);
      if (a.kind === "remove" && (lastChange.get(a.ep) ?? Infinity) > a.tick) r.push("stale-remove-after-move");
    });
    return [...new Set(r)];
  },
  driver: driveQueue,
  check: (_history, trace, expected) => {
    const steps = readSteps(trace);
    if (steps.length !== expected.length) {
      return violation("steps", `expected ${expected.length} steps, got ${steps.length}`, "manual-state-machine");
    }
    for (let i = 0; i < expected.length; i++) {
      const obs = steps[i]!;
      const exp = expected[i]!;
      if (!obs.ok) {
        return violation(`step[${i}]`, `call threw ${obs.error}`, "manual-state-machine");
      }
      for (let k = 1; k < obs.orderKeys.length; k++) {
        if (obs.orderKeys[k - 1]! >= obs.orderKeys[k]!) {
          return violation(`step[${i}]`, `manual orderKeys not strictly ascending`, "manual-state-machine", {
            actual: obs.orderKeys,
            expected: "strictly ascending orderKeys",
          });
        }
      }
      if (obs.removedDocIdMatches === false) {
        return violation(`step[${i}]`, "deletion tombstone docId did not match removed queue item", "manual-state-machine");
      }
      const d = differs(
        `step[${i}]`,
        "manual-state-machine",
        { ret: obs.ret, view: obs.view },
        { ret: exp.ret, view: exp.view },
      );
      if (d) return d;
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects self-move teleporting episode to bottom",
      law: "manual-state-machine",
      history: { constructed: "self-neighbour-move-with-before-null" },
      corrupt: (trace) => {
        const steps = [...readSteps(trace)];
        steps[steps.length - 1] = {
          ok: true,
          ret: true,
          view: [
            { ep: 0, pinned: false },
            { ep: 2, pinned: false },
            { ep: 1, pinned: false },
          ],
          orderKeys: ["a0", "a1", "a2"],
          updatedAts: [1, 2, 3],
          queueOrder: "manual",
        };
        return [{ checkpoint: "steps", value: steps }];
      },
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 3: Pinned-head LWW protection across duplicate removes, markPlayed, and re-adds
// ---------------------------------------------------------------------------

oracleProperty({
  id: "queue.pinned-tombstone-lww",
  owns: ["convex/lib/queue.ts"],
  law: {
    statement:
      "Once an episode is pinned at t_p or removed while pinned at t_d, no later-arriving offline playNow or move(..., pin: true) with at < max(t_p, t_d) can steal index 0, even after a second remove, setPlayedState(true), or re-add and remove; meanwhile a genuinely newer pin with at > t_d still succeeds even if a later unpinned remove moved deletedAt forward.",
    authority: "convex/lib/queue.ts:89-90,122,166; tests/queue.test.ts:455-495",
    limits: "Tests single-account offline outbox replays with timestamps below Date.now().",
  },
  histories: {
    arbitrary: historyArb,
    runs: 25,
    bases: 1,
    fixedSeeds: FIXED_SEEDS,
    states: [
      "stale-pin-after-setPlayed-on-removed-head",
      "stale-pin-after-duplicate-remove",
      "stale-pin-after-readd-and-remove",
      "newer-pin-still-wins-after-later-unpinned-remove",
      "re-pin-and-remove-twice-with-tie",
      "newer-pin-wins-after-two-later-unpinned-removes",
    ],
    constructed: [
      {
        name: "removed-pinned-head-then-markPlayed-blocks-stale-pin",
        enters: ["stale-pin-after-setPlayed-on-removed-head"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "playNow", ep: 0, tick: 20 },
            { kind: "remove", ep: 0, tick: 30 },
            { kind: "markPlayed", ep: 0, tick: 40 },
            { kind: "move", ep: 1, after: null, before: undefined, pin: true, tick: 25 },
          ],
        }),
      },
      {
        name: "removed-pinned-head-then-duplicate-remove-blocks-stale-pin",
        enters: ["stale-pin-after-duplicate-remove"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "playNow", ep: 0, tick: 20 },
            { kind: "remove", ep: 0, tick: 30 },
            { kind: "remove", ep: 0, tick: 40 },
            { kind: "playNow", ep: 1, tick: 25 },
          ],
        }),
      },
      {
        name: "removed-pinned-head-then-readd-and-remove-blocks-stale-pin",
        enters: ["stale-pin-after-readd-and-remove"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "playNow", ep: 0, tick: 20 },
            { kind: "remove", ep: 0, tick: 30 },
            { kind: "add", ep: 0, position: "bottom", tick: 35 },
            { kind: "remove", ep: 0, tick: 40 },
            { kind: "move", ep: 1, after: null, before: undefined, pin: true, tick: 25 },
          ],
        }),
      },
      {
        name: "newer-offline-pin-between-pinned-delete-and-duplicate-remove-wins",
        enters: ["newer-pin-still-wins-after-later-unpinned-remove"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "playNow", ep: 0, tick: 20 },
            { kind: "remove", ep: 0, tick: 30 },
            { kind: "remove", ep: 0, tick: 45 },
            // Exact tie with pinnedDeletedAt (30 === 30) while deletedAt (45) > 30: tie wins!
            { kind: "move", ep: 1, after: null, before: undefined, pin: true, tick: 30 },
            { kind: "move", ep: 1, after: null, before: undefined, pin: true, tick: 35 },
          ],
        }),
      },
      {
        name: "pinned-removed-twice-advances-watermark-and-tie-wins",
        enters: ["re-pin-and-remove-twice-with-tie"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "playNow", ep: 0, tick: 10 },
            { kind: "remove", ep: 0, tick: 20 },
            { kind: "playNow", ep: 0, tick: 30 },
            { kind: "remove", ep: 0, tick: 40 },
            { kind: "move", ep: 1, after: null, before: undefined, pin: true, tick: 35 },
            { kind: "move", ep: 1, after: null, before: undefined, pin: true, tick: 40 },
          ],
        }),
      },
      {
        // Removed while playing at 30, then removed again at 45 and 50 while gone: those later
        // removes must keep the playing watermark at 30, so a pin from 35 still wins.
        name: "pinned-removed-then-two-unpinned-removes-newer-pin-wins",
        enters: ["newer-pin-wins-after-two-later-unpinned-removes"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "playNow", ep: 0, tick: 20 },
            { kind: "remove", ep: 0, tick: 30 },
            { kind: "remove", ep: 0, tick: 45 },
            { kind: "remove", ep: 0, tick: 50 },
            { kind: "move", ep: 1, after: null, before: undefined, pin: true, tick: 35 },
          ],
        }),
      },
    ],
  },
  model: runModel,
  reached: (history) => {
    const r: string[] = [];
    const kinds = history.actions.map((a) => a.kind);
    if (kinds.includes("playNow") && kinds.includes("remove") && kinds.includes("markPlayed")) {
      r.push("stale-pin-after-setPlayed-on-removed-head");
    }
    if (kinds.filter((k) => k === "remove").length >= 3 && kinds.includes("playNow")) {
      r.push("newer-pin-wins-after-two-later-unpinned-removes");
    } else if (kinds.filter((k) => k === "remove").length >= 2 && kinds.includes("playNow")) {
      if (history.actions.some((a) => a.kind === "move" && a.pin && a.tick === 40)) {
        r.push("re-pin-and-remove-twice-with-tie");
      } else if (history.actions.some((a) => a.kind === "move" && a.pin && a.tick === 35)) {
        r.push("newer-pin-still-wins-after-later-unpinned-remove");
      } else if (history.actions.some((a) => a.kind === "add" && a.ep === 0 && a.tick === 35)) {
        r.push("stale-pin-after-readd-and-remove");
      } else {
        r.push("stale-pin-after-duplicate-remove");
      }
    }
    return r;
  },
  driver: driveQueue,
  check: (_history, trace, expected) => {
    const steps = readSteps(trace);
    for (let i = 0; i < expected.length; i++) {
      const obs = steps[i]!;
      const exp = expected[i]!;
      if (!obs.ok) return violation(`step[${i}]`, `call threw ${obs.error}`, "pinned-tombstone-lww");
      if (obs.removedDocIdMatches === false) {
        return violation(`step[${i}]`, "deletion tombstone docId did not match removed queue item", "pinned-tombstone-lww");
      }
      const d = differs(
        `step[${i}]`,
        "pinned-tombstone-lww",
        { ret: obs.ret, view: obs.view },
        { ret: exp.ret, view: exp.view },
      );
      if (d) return d;
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects stale pin stealing head after markPlayed",
      law: "pinned-tombstone-lww",
      history: { constructed: "removed-pinned-head-then-markPlayed-blocks-stale-pin" },
      corrupt: (trace) => {
        const steps = [...readSteps(trace)];
        steps[steps.length - 1] = {
          ok: true,
          ret: true,
          view: [{ ep: 1, pinned: true }],
          orderKeys: ["a0"],
          updatedAts: [1],
          queueOrder: "manual",
        };
        return [{ checkpoint: "steps", value: steps }];
      },
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 5: Finishing an episode takes it out of Up Next as of the finish
// ---------------------------------------------------------------------------

/**
 * Whether a finish of `ep` that arrives at `index` is one the played mark alone wouldn't act on:
 * a newer mark arrived first (a stale finish), or the episode was already finished (a repeat).
 * Paired with an add of the same episode, stamped before the finish but arriving after it.
 */
function finishReach(history: QueueHistory): string[] {
  const r = new Set<string>();
  history.actions.forEach((a, i) => {
    if (a.kind !== "markPlayed") return;
    const earlier = history.actions.slice(0, i).filter(
      (b) => (b.kind === "markPlayed" || b.kind === "markUnplayed") && b.ep === a.ep,
    );
    const lateAdd = history.actions
      .slice(i + 1)
      .some((b) => (b.kind === "add" || b.kind === "playNow") && b.ep === a.ep && b.tick < a.tick);
    if (!lateAdd) return;
    if (earlier.some((b) => b.tick > a.tick)) r.add("stale-finish-then-older-add");
    else if (earlier.some((b) => b.kind === "markPlayed")) r.add("repeat-finish-then-older-add");
  });
  return [...r];
}

oracleProperty({
  id: "queue.finish-leaves-up-next",
  owns: ["convex/lib/queue.ts", "convex/lib/state.ts#setPlayed"],
  law: {
    statement:
      "For every sequence of queue calls and setPlayedState calls (played and unplayed, with out-of-order client timestamps), setPlayedState(ep, true, t) takes ep out of Up Next exactly as queue:remove(ep, t) would, whichever order the calls arrive in: an add or playNow stamped before t that arrives later doesn't bring it back, one stamped after t does (a move only reorders a row that exists), the removal record names the row the finish removed, and the played mark's own return value stays last-writer-wins on t.",
    authority:
      "Decision by Mike Cann (GitHub mikecann), 2026-12-08: when you finish an episode it always leaves Up Next, even if another device added it earlier while offline and only syncs afterwards; docs/api.md setPlayedState",
    limits:
      "The Inbox, Stats completions and the played mark's other fields belong to setPlayed's own contract and aren't observed here. Client timestamps stay in the past relative to Date.now().",
  },
  histories: {
    arbitrary: historyArb,
    runs: 25,
    bases: 1,
    fixedSeeds: FIXED_SEEDS,
    states: ["repeat-finish-then-older-add", "stale-finish-then-older-add", "played-mark-tie", "stale-unplay-after-finish"],
    constructed: [
      {
        // Finished on the phone at 30, finished again from history at 50; the iPad's add from 40
        // arrives last. The second finish is the newest change, so it stays out; an add at 60 lands.
        name: "repeat-finish-then-older-add-arrives",
        enters: ["repeat-finish-then-older-add"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "markPlayed", ep: 0, tick: 30 },
            { kind: "markPlayed", ep: 0, tick: 50 },
            { kind: "add", ep: 0, position: "bottom", tick: 40 },
            { kind: "add", ep: 0, position: "bottom", tick: 60 },
          ],
        }),
      },
      {
        // Marked unplayed at 58 arrives before the finish at 45, which arrives before the add at 20:
        // the finish loses the played mark but still takes it out of Up Next as of 45.
        name: "finish-after-newer-unplay-then-older-add-arrives",
        enters: ["stale-finish-then-older-add"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "markUnplayed", ep: 0, tick: 58 },
            { kind: "markPlayed", ep: 0, tick: 45 },
            { kind: "add", ep: 0, position: "bottom", tick: 20 },
            { kind: "playNow", ep: 0, tick: 50 },
          ],
        }),
      },
      {
        // Finished and marked unplayed at the same moment: the one that arrives later wins, and
        // reports a change. The finish still took it out of Up Next as of 30.
        name: "played-and-unplayed-at-the-same-time",
        enters: ["played-mark-tie"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 10 },
            { kind: "markPlayed", ep: 0, tick: 30 },
            { kind: "markUnplayed", ep: 0, tick: 30 },
            { kind: "markPlayed", ep: 0, tick: 30 },
          ],
        }),
      },
      {
        // Finished at 30; an "unplayed" from 20 arrives afterwards and loses (returns false).
        name: "unplay-older-than-the-finish-arrives-after-it",
        enters: ["stale-unplay-after-finish"],
        build: (): QueueHistory => ({
          actions: [
            { kind: "markPlayed", ep: 0, tick: 30 },
            { kind: "markUnplayed", ep: 0, tick: 20 },
          ],
        }),
      },
    ],
  },
  model: runModel,
  reached: (history) => {
    const r = finishReach(history);
    // Two played marks for one episode at the same time: the later arrival wins (docs/api.md).
    const marks = history.actions.filter((a) => a.kind === "markPlayed" || a.kind === "markUnplayed");
    if (marks.some((a, i) => marks.slice(i + 1).some((b) => b.ep === a.ep && b.tick === a.tick && b.kind !== a.kind))) {
      r.push("played-mark-tie");
    }
    if (marks.some((a, i) => a.kind === "markPlayed" && marks.slice(i + 1).some((b) => b.ep === a.ep && b.kind === "markUnplayed" && b.tick < a.tick))) {
      r.push("stale-unplay-after-finish");
    }
    return r;
  },
  driver: driveQueue,
  check: (_history, trace, expected) => {
    const steps = readSteps(trace);
    for (let i = 0; i < expected.length; i++) {
      const obs = steps[i]!;
      const exp = expected[i]!;
      if (!obs.ok) return violation(`step[${i}]`, `call threw ${obs.error}`, "finish-leaves-up-next");
      if (obs.removedDocIdMatches === false) {
        return violation(`step[${i}]`, "the removal record doesn't name the row the finish removed", "finish-leaves-up-next");
      }
      const d = differs(
        `step[${i}]`,
        "finish-leaves-up-next",
        { ret: obs.ret, view: obs.view },
        { ret: exp.ret, view: exp.view },
      );
      if (d) return d;
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects a finish whose removal record names another row",
      law: "finish-leaves-up-next",
      history: { constructed: "played-and-unplayed-at-the-same-time" },
      corrupt: (trace) => {
        const steps = [...readSteps(trace)];
        const finish = steps[1]!;
        if (finish.ok) steps[1] = { ...finish, removedDocIdMatches: false };
        return [{ checkpoint: "steps", value: steps }];
      },
    },
    {
      name: "rejects an older add landing after a repeat finish",
      law: "finish-leaves-up-next",
      history: { constructed: "repeat-finish-then-older-add-arrives" },
      corrupt: (trace) => {
        const steps = [...readSteps(trace)];
        steps[3] = {
          ok: true,
          ret: true,
          view: [
            { ep: 1, pinned: false },
            { ep: 0, pinned: false },
          ],
          orderKeys: ["a0", "a1"],
          updatedAts: [1, 2],
          queueOrder: "manual",
        };
        return [{ checkpoint: "steps", value: steps }];
      },
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 4: Live sort & priority shortlist equivalence
// ---------------------------------------------------------------------------

oracleProperty({
  id: "queue.live-priority-sort",
  owns: ["convex/lib/queueOrder.ts"],
  law: {
    statement:
      "For every queue state and combination of queueOrder, priorityQueueOrder, priorityPodcastIds (including duplicates and unsubscribed shows), and episode dates (including typo'd future years > 24h ahead capped to firstSeenAt), queue:upNext matches an independent sort from scratch, and returning to manual restores the exact stored order.",
    authority:
      "docs/api.md:223; convex/lib/queueOrder.ts:10-18; convex/lib/ingest.ts:36-46; tests/queue.test.ts:303-453",
    limits: "Uses five seeded episodes across three shows including one unsubscribed show and one year-2099 typo episode.",
  },
  histories: {
    arbitrary: historyArb,
    runs: 25,
    bases: 1,
    fixedSeeds: FIXED_SEEDS,
    states: [
      "live-newest-with-priority",
      "live-split-directions",
      "unsubscribed-in-priority",
      "future-date-capped",
      "duplicate-priority-ids",
      "return-to-manual",
    ],
    constructed: [
      {
        name: "live-sort-priority-split-and-return-to-manual",
        enters: [
          "live-newest-with-priority",
          "live-split-directions",
          "unsubscribed-in-priority",
          "future-date-capped",
          "duplicate-priority-ids",
          "return-to-manual",
        ],
        build: (): QueueHistory => ({
          actions: [
            { kind: "add", ep: 0, position: "bottom", tick: 1 },
            { kind: "add", ep: 1, position: "bottom", tick: 2 },
            { kind: "add", ep: 2, position: "bottom", tick: 3 },
            { kind: "add", ep: 3, position: "bottom", tick: 4 },
            { kind: "add", ep: 4, position: "bottom", tick: 5 },
            { kind: "playNow", ep: 2, tick: 6 },
            { kind: "setOrder", queueOrder: "newestFirst", priorityQueueOrder: "newestFirst", priorityShows: [2, 0, 0, 1], tick: 10 },
            { kind: "setOrder", queueOrder: "oldestFirst", priorityQueueOrder: "newestFirst", priorityShows: [1, 0], tick: 11 },
            { kind: "setOrder", queueOrder: "newestFirst", priorityQueueOrder: "oldestFirst", priorityShows: [0, 1], tick: 12 },
            { kind: "setOrder", queueOrder: "manual", priorityQueueOrder: "oldestFirst", priorityShows: [0, 1], tick: 13 },
          ],
        }),
      },
    ],
  },
  model: runModel,
  reached: (history) => {
    const r: string[] = [];
    for (const a of history.actions) {
      if (a.kind !== "setOrder") continue;
      if (a.queueOrder === "newestFirst" && a.priorityShows.length > 0) r.push("live-newest-with-priority");
      if (a.queueOrder !== "manual" && a.queueOrder !== a.priorityQueueOrder && a.priorityShows.length > 0) {
        r.push("live-split-directions");
      }
      if (a.priorityShows.includes(2)) r.push("unsubscribed-in-priority");
      if (new Set(a.priorityShows).size < a.priorityShows.length) r.push("duplicate-priority-ids");
      if (a.queueOrder === "manual") r.push("return-to-manual");
    }
    if (history.actions.some((a) => (a.kind === "add" || a.kind === "playNow") && a.ep === 4)) {
      r.push("future-date-capped");
    }
    return r;
  },
  driver: driveQueue,
  check: (_history, trace, expected) => {
    const steps = readSteps(trace);
    for (let i = 0; i < expected.length; i++) {
      const obs = steps[i]!;
      const exp = expected[i]!;
      if (!obs.ok) return violation(`step[${i}]`, `call threw ${obs.error}`, "live-priority-sort");
      const d = differs(`step[${i}]`, "live-priority-sort", obs.view, exp.view);
      if (d) return d;
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects ignoring priority shortlist rank in live mode",
      law: "live-priority-sort",
      history: { constructed: "live-sort-priority-split-and-return-to-manual" },
      corrupt: (trace) => {
        const steps = [...readSteps(trace)];
        const s6 = steps[6]!;
        if (s6.ok) {
          steps[6] = { ...s6, view: [...s6.view].reverse() };
        }
        return [{ checkpoint: "steps", value: steps }];
      },
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 5: Direct `sortQueueEntries` tie-break, duplicate priority, and short-list contract
// ---------------------------------------------------------------------------

type DirectSortEntry = {
  readonly id: number;
  readonly podcast: number;
  readonly orderKey: string;
  readonly publishedAt: number;
  readonly subscribed: boolean;
  readonly pinned: boolean;
};

type DirectSortHistory = {
  readonly entries: ReadonlyArray<DirectSortEntry>;
  readonly queueOrder: QueueOrder;
  readonly priorityQueueOrder: EpisodeOrder;
  readonly priorityShows: ReadonlyArray<number>;
};

const directEntryArb: fc.Arbitrary<DirectSortEntry> = fc.record({
  id: fc.integer({ min: 0, max: 9 }),
  podcast: fc.integer({ min: 0, max: 2 }),
  orderKey: fc.constantFrom("a0", "a1", "a2", "a3"),
  publishedAt: fc.constantFrom(100, 200, 300),
  subscribed: fc.boolean(),
  pinned: fc.boolean(),
});

const directSortArb: fc.Arbitrary<DirectSortHistory> = fc.record({
  entries: fc.array(directEntryArb, { minLength: 0, maxLength: 6 }),
  queueOrder: fc.constantFrom<QueueOrder>("manual", "newestFirst", "oldestFirst"),
  priorityQueueOrder: fc.constantFrom<EpisodeOrder>("newestFirst", "oldestFirst"),
  priorityShows: fc.array(fc.integer({ min: 0, max: 2 }), { minLength: 0, maxLength: 5 }),
});

function expectedDirectSort(h: DirectSortHistory): ReadonlyArray<number> {
  if (h.queueOrder === "manual" || h.entries.length <= 1) return h.entries.map((e) => e.id);
  const firstRank = new Map<number, number>();
  for (const p of h.priorityShows) {
    if (!firstRank.has(p)) firstRank.set(p, firstRank.size);
  }
  const pinnedIdx = h.entries.findIndex((e) => e.pinned);
  const head = pinnedIdx >= 0 ? h.entries[pinnedIdx] : undefined;
  const rest = h.entries.filter((_, i) => i !== pinnedIdx);
  const pDir = h.priorityQueueOrder === "newestFirst" ? -1 : 1;
  const oDir = h.queueOrder === "newestFirst" ? -1 : 1;
  rest.sort((a, b) => {
    const rA = a.subscribed ? (firstRank.get(a.podcast) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER;
    const rB = b.subscribed ? (firstRank.get(b.podcast) ?? Number.MAX_SAFE_INTEGER) : Number.MAX_SAFE_INTEGER;
    if (rA !== rB) return rA - rB;
    const dir = rA !== Number.MAX_SAFE_INTEGER ? pDir : oDir;
    if (a.publishedAt !== b.publishedAt) return (a.publishedAt - b.publishedAt) * dir;
    if (a.orderKey !== b.orderKey) return a.orderKey < b.orderKey ? -1 : 1;
    return 0;
  });
  return (head ? [head, ...rest] : rest).map((e) => e.id);
}

oracleProperty({
  id: "queue.sort-entries-direct",
  owns: ["convex/lib/queueOrder.ts#sortQueueEntries"],
  work: { ratio: 1.0 },
  law: {
    statement:
      "For every entry list and sort option, sortQueueEntries returns the input unchanged (preserving reference on manual or <= 1 entries), honors only the first occurrence of duplicate priorityPodcastIds, keeps the first pinned entry at index 0, and breaks equal-date ties by ascending orderKey.",
    authority: "convex/lib/queueOrder.ts:10-42; docs/api.md:223",
    limits: "Tests pure entry lists with bounded orderKeys and timestamps.",
  },
  histories: {
    arbitrary: directSortArb,
    runs: 80,
    bases: 1,
    fixedSeeds: FIXED_SEEDS,
    states: ["single-entry-fast-path", "duplicate-priority-first-rank", "tied-date-orderKey-tiebreak"],
    constructed: [
      {
        name: "single-entry-returns-same-reference",
        enters: ["single-entry-fast-path"],
        build: (): DirectSortHistory => ({
          entries: [{ id: 0, podcast: 0, orderKey: "a0", publishedAt: 100, subscribed: true, pinned: false }],
          queueOrder: "newestFirst",
          priorityQueueOrder: "newestFirst",
          priorityShows: [0],
        }),
      },
      {
        name: "duplicate-priority-keeps-earlier-rank",
        enters: ["duplicate-priority-first-rank"],
        build: (): DirectSortHistory => ({
          entries: [
            { id: 1, podcast: 1, orderKey: "a0", publishedAt: 300, subscribed: true, pinned: false },
            { id: 0, podcast: 0, orderKey: "a1", publishedAt: 100, subscribed: true, pinned: false },
          ],
          queueOrder: "newestFirst",
          priorityQueueOrder: "newestFirst",
          priorityShows: [0, 1, 0],
        }),
      },
      {
        name: "tied-date-breaks-by-ascending-orderKey-in-both-directions",
        enters: ["tied-date-orderKey-tiebreak"],
        build: (): DirectSortHistory => ({
          entries: [
            { id: 0, podcast: 0, orderKey: "a1", publishedAt: 200, subscribed: true, pinned: false },
            { id: 1, podcast: 0, orderKey: "a1", publishedAt: 200, subscribed: true, pinned: false },
            { id: 2, podcast: 0, orderKey: "a2", publishedAt: 200, subscribed: true, pinned: false },
            { id: 3, podcast: 0, orderKey: "a0", publishedAt: 200, subscribed: true, pinned: false },
          ],
          queueOrder: "newestFirst",
          priorityQueueOrder: "newestFirst",
          priorityShows: [],
        }),
      },
    ],
  },
  model: (h) => ({
    ids: expectedDirectSort(h),
    expectSameRef: h.queueOrder === "manual" || h.entries.length <= 1,
  }),
  reached: (h) => {
    const r: string[] = [];
    if (h.queueOrder !== "manual" && h.entries.length === 1) r.push("single-entry-fast-path");
    if (h.queueOrder !== "manual" && new Set(h.priorityShows).size < h.priorityShows.length) {
      r.push("duplicate-priority-first-rank");
    }
    if (h.queueOrder !== "manual" && h.entries.length >= 2) {
      const dates = h.entries.map((e) => e.publishedAt);
      if (new Set(dates).size < dates.length) r.push("tied-date-orderKey-tiebreak");
    }
    return r;
  },
  driver: (h, observe) => {
    const input: Array<QueueOrderable & { id: number }> = h.entries.map((e) => ({
      id: e.id,
      item: {
        orderKey: e.orderKey,
        podcastId: `p_${e.podcast}` as Id<"podcasts">,
        ...(e.pinned ? { pinned: true } : {}),
      },
      publishedAt: e.publishedAt,
      subscribed: e.subscribed,
    }));
    const out = sortQueueEntries(input, {
      queueOrder: h.queueOrder,
      priorityQueueOrder: h.priorityQueueOrder,
      priorityPodcastIds: h.priorityShows.map((p) => `p_${p}` as Id<"podcasts">),
    });
    observe("sort", { ids: out.map((x) => x.id), sameRef: out === input });
  },
  check: (_h, trace, expected) => {
    const obs = trace.find((o) => o.checkpoint === "sort")?.value as { ids: number[]; sameRef: boolean };
    const idDiff = differs("sort", "sort-entries-direct", obs.ids, expected.ids);
    if (idDiff) return idDiff;
    if (expected.expectSameRef && !obs.sameRef) {
      return violation("sort", "expected sortQueueEntries to return the original array unchanged", "sort-entries-direct");
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects duplicate priority show losing its earlier rank",
      law: "sort-entries-direct",
      history: { constructed: "duplicate-priority-keeps-earlier-rank" },
      corrupt: () => [{ checkpoint: "sort", value: { ids: [1, 0], sameRef: false } }],
    },
  ],
});
