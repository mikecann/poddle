import { describe, expect, test } from "vitest";
import { api, internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { setup, type T } from "./helpers";
import { BASE, seedShow } from "./seed";

async function order(t: T, names: Map<string, string>) {
  const q = await t.query(api.queue.upNext, {});
  return q.map((r) => names.get(r.item.episodeId)!);
}

async function fixture(n = 5) {
  const t = setup();
  const { episodeIds } = await seedShow(t, n);
  const names = new Map(episodeIds.map((id, i) => [id as string, "ABCDEFGHIJ"[i]!]));
  const [A, B, C, D, E] = episodeIds as Id<"episodes">[];
  return { t, names, A: A!, B: B!, C: C!, D: D!, E: E! };
}

const at = (n: number) => BASE + n * 1000;

describe("Up Next", () => {
  test("add top, next and bottom; play now puts the current item second", async () => {
    const { t, names, A, B, C, D } = await fixture();
    await t.mutation(api.queue.add, { episodeId: A, position: "bottom", at: at(1) });
    await t.mutation(api.queue.add, { episodeId: B, position: "bottom", at: at(2) });
    await t.mutation(api.queue.add, { episodeId: C, position: "next", at: at(3) });
    expect(await order(t, names)).toEqual(["A", "C", "B"]);
    await t.mutation(api.queue.add, { episodeId: D, position: "top", at: at(4) });
    expect(await order(t, names)).toEqual(["D", "A", "C", "B"]);
    await t.mutation(api.queue.playNow, { episodeId: B, at: at(5) });
    expect(await order(t, names)).toEqual(["B", "D", "A", "C"]);
  });

  test("move between neighbours, to the top, and falling back to the before neighbour", async () => {
    const { t, names, A, B, C, D } = await fixture();
    for (const [i, id] of [A, B, C, D].entries()) {
      await t.mutation(api.queue.add, { episodeId: id, position: "bottom", at: at(i) });
    }
    await t.mutation(api.queue.move, { episodeId: D, afterEpisodeId: A, at: at(10) });
    expect(await order(t, names)).toEqual(["A", "D", "B", "C"]);
    await t.mutation(api.queue.move, { episodeId: C, afterEpisodeId: null, at: at(11) });
    expect(await order(t, names)).toEqual(["C", "A", "D", "B"]);
    // The "after" neighbour has gone; fall back to "before B".
    await t.mutation(api.queue.remove, { episodeId: A, at: at(12) });
    await t.mutation(api.queue.move, { episodeId: C, afterEpisodeId: A, beforeEpisodeId: B, at: at(13) });
    expect(await order(t, names)).toEqual(["D", "C", "B"]);
  });

  test("a drag to the bottom still lands there when the item it was dropped under has gone", async () => {
    const { t, names, A, B, C, D } = await fixture();
    for (const [i, id] of [A, B, C, D].entries()) {
      await t.mutation(api.queue.add, { episodeId: id, position: "bottom", at: at(i) });
    }
    // The phone drags B below D (the end of the list); the iPad finished D first.
    await t.mutation(api.queue.remove, { episodeId: D, at: at(10) });
    expect(await t.mutation(api.queue.move, { episodeId: B, afterEpisodeId: D, beforeEpisodeId: null, at: at(11) })).toBe(true);
    expect(await order(t, names)).toEqual(["A", "C", "B"]);
  });

  test("two devices moving different items after the same neighbour both survive", async () => {
    const { t, names, A, B, C, D, E } = await fixture();
    for (const [i, id] of [A, B, C, D, E].entries()) {
      await t.mutation(api.queue.add, { episodeId: id, position: "bottom", at: at(i) });
    }
    // Both computed from the same view [A B C D E]: phone drags E after A, iPad drags D after A.
    await Promise.all([
      t.mutation(api.queue.move, { episodeId: E, afterEpisodeId: A, beforeEpisodeId: B, at: at(20) }),
      t.mutation(api.queue.move, { episodeId: D, afterEpisodeId: A, beforeEpisodeId: B, at: at(21) }),
    ]);
    const result = await order(t, names);
    expect(result).toHaveLength(5);
    expect(result[0]).toBe("A");
    expect(new Set(result.slice(1, 3))).toEqual(new Set(["D", "E"]));
    expect(result.slice(3)).toEqual(["B", "C"]);
    const keys = (await t.query(api.queue.upNext, {})).map((r) => r.item.orderKey);
    expect(new Set(keys).size).toBe(5);
    expect([...keys].sort()).toEqual(keys);
  });

  test("a stale replayed move or add loses to a newer change", async () => {
    const { t, names, A, B, C } = await fixture();
    for (const [i, id] of [A, B, C].entries()) {
      await t.mutation(api.queue.add, { episodeId: id, position: "bottom", at: at(i) });
    }
    await t.mutation(api.queue.move, { episodeId: C, afterEpisodeId: null, at: at(30) });
    // An offline device's older move of C arrives late.
    expect(await t.mutation(api.queue.move, { episodeId: C, afterEpisodeId: B, at: at(25) })).toBe(false);
    expect(await order(t, names)).toEqual(["C", "A", "B"]);

    // Removed at 40 elsewhere; an add from 35 replays afterwards and is ignored.
    await t.mutation(api.queue.remove, { episodeId: B, at: at(40) });
    expect(await t.mutation(api.queue.add, { episodeId: B, position: "bottom", at: at(35) })).toBe(false);
    expect(await order(t, names)).toEqual(["C", "A"]);
    // A genuinely newer add brings it back.
    expect(await t.mutation(api.queue.add, { episodeId: B, position: "bottom", at: at(50) })).toBe(true);
    expect(await order(t, names)).toEqual(["C", "A", "B"]);
  });

  test("many interleaved moves keep a consistent total order", async () => {
    const { t, names, A, B, C, D, E } = await fixture();
    const ids = [A, B, C, D, E];
    for (const [i, id] of ids.entries()) await t.mutation(api.queue.add, { episodeId: id, position: "bottom", at: at(i) });
    // Model the expected order alongside.
    let model = ["A", "B", "C", "D", "E"];
    const letter = (id: Id<"episodes">) => names.get(id)!;
    let clock = 100;
    for (let round = 0; round < 30; round++) {
      const mover = ids[(round * 3) % 5]!;
      const after = round % 4 === 0 ? null : ids[(round * 7 + 1) % 5]!;
      if (after === mover) continue;
      await t.mutation(api.queue.move, { episodeId: mover, afterEpisodeId: after, at: at(clock++) });
      model = model.filter((x) => x !== letter(mover));
      const idx = after === null ? 0 : model.indexOf(letter(after)) + 1;
      model.splice(idx, 0, letter(mover));
    }
    expect(await order(t, names)).toEqual(model);
  });

  test("clear only removes items added before it", async () => {
    const { t, names, A, B, C } = await fixture();
    await t.mutation(api.queue.add, { episodeId: A, position: "bottom", at: at(1) });
    await t.mutation(api.queue.add, { episodeId: B, position: "bottom", at: at(2) });
    await t.mutation(api.queue.add, { episodeId: C, position: "bottom", at: at(10) });
    expect(await t.mutation(api.queue.clear, { at: at(5) })).toBe(2);
    expect(await order(t, names)).toEqual(["C"]);
  });

  test("finishing an episode you'd already played takes it out of Up Next", async () => {
    const { t, names, A, B } = await fixture();
    await t.mutation(api.episodes.setPlayedState, { episodeId: A, played: true, at: at(1) });
    await t.mutation(api.queue.add, { episodeId: B, position: "bottom", at: at(2) });
    // Playing it again puts it back on top; the server still has it as played.
    await t.mutation(api.queue.playNow, { episodeId: A, at: at(3) });
    expect(await order(t, names)).toEqual(["A", "B"]);
    // It ends, and the app marks it played again.
    await t.mutation(api.episodes.setPlayedState, { episodeId: A, played: true, at: at(4) });
    expect(await order(t, names), "a replayed episode stayed in Up Next after it ended").toEqual(["B"]);
  });

  test("a stale replay of marking played doesn't take out an episode queued since", async () => {
    const { t, names, A } = await fixture();
    await t.mutation(api.episodes.setPlayedState, { episodeId: A, played: true, at: at(1) });
    await t.mutation(api.queue.add, { episodeId: A, position: "bottom", at: at(3) });
    await t.mutation(api.episodes.setPlayedState, { episodeId: A, played: true, at: at(2) });
    expect(await order(t, names)).toEqual(["A"]);
  });
});

describe("Following a show you're already listening to", () => {
  const minutesAgo = (n: number) => Date.now() - n * 60_000;

  /** A show Mike hasn't followed, three episodes, newest last. */
  async function unfollowedShow(t: T) {
    return await t.run(async (ctx) => {
      const podcastId = await ctx.db.insert("podcasts", {
        feedUrl: "https://feeds.example.com/unfollowed.xml",
        title: "Unfollowed",
        isPrivate: false,
        episodeCount: 3,
        createdAt: BASE,
        updatedAt: BASE,
      });
      const ids: Id<"episodes">[] = [];
      for (let i = 0; i < 3; i++) {
        ids.push(
          await ctx.db.insert("episodes", {
            podcastId,
            title: `U ${i}`,
            guid: `unfollowed-${i}`,
            enclosureUrl: `https://cdn.example.com/unfollowed/${i}.mp3`,
            pubDate: BASE + i * 86_400_000,
            duration: 3600,
            transcripts: [],
            isGhost: false,
            firstSeenAt: BASE,
            updatedAt: BASE,
          }),
        );
      }
      return { podcastId, newest: ids[2]! };
    });
  }

  test("leaves the episode you're playing at the top", async () => {
    const t = setup();
    const { newest } = await unfollowedShow(t);
    const { episodeIds } = await seedShow(t, 1, { title: "other" });
    await t.mutation(api.queue.playNow, { episodeId: newest, at: minutesAgo(20) });
    await t.mutation(api.queue.add, { episodeId: episodeIds[0]!, position: "bottom", at: minutesAgo(19) });
    await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/unfollowed.xml", at: Date.now() });
    const q = await t.query(api.queue.upNext, {});
    expect(q.map((r) => r.item.episodeId), "following moved the playing episode down Up Next").toEqual([newest, episodeIds[0]]);
  });

  test("doesn't put back an episode you've finished", async () => {
    const t = setup();
    const { newest } = await unfollowedShow(t);
    await t.mutation(api.queue.playNow, { episodeId: newest, at: minutesAgo(40) });
    await t.mutation(api.episodes.setPlayedState, { episodeId: newest, played: true, at: minutesAgo(20) });
    await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/unfollowed.xml", at: Date.now() });
    const q = await t.query(api.queue.upNext, {});
    expect(q.map((r) => r.item.episodeId), "following re-queued an episode already played").toEqual([]);
  });

  test("queues an episode you'd marked played and then unplayed again", async () => {
    const t = setup();
    const { newest } = await unfollowedShow(t);
    // Minutes ago: newer than the system's own LWW time, which is 10 minutes back.
    await t.mutation(api.episodes.setPlayedState, { episodeId: newest, played: true, at: minutesAgo(5) });
    await t.mutation(api.episodes.setPlayedState, { episodeId: newest, played: false, at: minutesAgo(2) });
    await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/unfollowed.xml", at: Date.now() });
    const q = await t.query(api.queue.upNext, {});
    expect(q.map((r) => r.item.episodeId), "an old removal undone by marking unplayed still blocked the follow").toEqual([newest]);
  });

  test("doesn't put back an episode you took out of Up Next", async () => {
    const t = setup();
    const { newest } = await unfollowedShow(t);
    await t.mutation(api.queue.add, { episodeId: newest, position: "bottom", at: minutesAgo(40) });
    await t.mutation(api.queue.remove, { episodeId: newest, at: minutesAgo(30) });
    await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/unfollowed.xml", at: Date.now() });
    expect(await t.query(api.queue.upNext, {})).toEqual([]);
  });

  test("queues the real newest episode, not one dated in the future", async () => {
    const t = setup();
    const { podcastId, newest } = await unfollowedShow(t);
    await t.run(async (ctx) => {
      await ctx.db.insert("episodes", {
        podcastId,
        title: "Typo'd year",
        guid: "unfollowed-typo",
        enclosureUrl: "https://cdn.example.com/unfollowed/typo.mp3",
        pubDate: Date.UTC(2099, 0, 1),
        duration: 3600,
        transcripts: [],
        isGhost: false,
        firstSeenAt: BASE,
        updatedAt: BASE,
      });
    });
    await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/unfollowed.xml", at: Date.now() });
    const q = await t.query(api.queue.upNext, {});
    expect(q.map((r) => r.item.episodeId)).toEqual([newest]);
  });

  test("still queues the newest episode on a first follow", async () => {
    const t = setup();
    const { newest } = await unfollowedShow(t);
    await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/unfollowed.xml", at: Date.now() });
    const q = await t.query(api.queue.upNext, {});
    expect(q.map((r) => r.item.episodeId)).toEqual([newest]);
  });
});

describe("Queue order and priority shows", () => {
  async function multiShowFixture() {
    const t = setup();
    const playingShow = await seedShow(t, 1, { title: "playing" });
    const news = await seedShow(t, 2, { title: "news" });
    const tech = await seedShow(t, 2, { title: "tech" });
    const comedy = await seedShow(t, 2, { title: "comedy" });
    // Give each episode a distinct pubDate so ordering is unambiguous.
    const hour = 3_600_000;
    const dates: [Id<"episodes">, number][] = [
      [playingShow.episodeIds[0]!, BASE - 10 * hour],
      [news.episodeIds[0]!, BASE - 8 * hour],
      [news.episodeIds[1]!, BASE - 1 * hour],
      [tech.episodeIds[0]!, BASE - 6 * hour],
      [tech.episodeIds[1]!, BASE - 2 * hour],
      [comedy.episodeIds[0]!, BASE - 9 * hour],
      [comedy.episodeIds[1]!, BASE - 3 * hour],
    ];
    await t.run(async (ctx) => {
      for (const [id, pubDate] of dates) await ctx.db.patch(id, { pubDate });
    });
    const names = new Map<string, string>([
      [playingShow.episodeIds[0]!, "playing"],
      [news.episodeIds[0]!, "news-old"],
      [news.episodeIds[1]!, "news-new"],
      [tech.episodeIds[0]!, "tech-old"],
      [tech.episodeIds[1]!, "tech-new"],
      [comedy.episodeIds[0]!, "comedy-old"],
      [comedy.episodeIds[1]!, "comedy-new"],
    ]);
    // Queue in a scrambled manual order, with "playing" explicitly started (`playNow` pins it).
    const initial = [
      comedy.episodeIds[0]!,
      tech.episodeIds[0]!,
      news.episodeIds[0]!,
      comedy.episodeIds[1]!,
      tech.episodeIds[1]!,
      news.episodeIds[1]!,
    ];
    for (const [i, id] of initial.entries()) {
      await t.mutation(api.queue.add, { episodeId: id, position: "bottom", at: at(i + 1) });
    }
    await t.mutation(api.queue.playNow, { episodeId: playingShow.episodeIds[0]!, at: at(10) });
    return { t, names, news, tech, comedy, playingShow };
  }

  test("newestFirst and oldestFirst keep the playing head first, put priority shows in rank order, and sort the rest by date", async () => {
    const { t, names, news, tech } = await multiShowFixture();
    // Manual keeps the stored orderKey order.
    expect(await order(t, names)).toEqual([
      "playing",
      "comedy-old",
      "tech-old",
      "news-old",
      "comedy-new",
      "tech-new",
      "news-new",
    ]);

    // Newest first with priority shortlist: news #1, tech #2.
    await t.mutation(api.settings.updateGlobal, {
      at: at(20),
      patch: { queueOrder: "newestFirst", priorityPodcastIds: [news.podcastId, tech.podcastId] },
    });
    expect(await order(t, names)).toEqual([
      "playing",
      "news-new",
      "news-old",
      "tech-new",
      "tech-old",
      "comedy-new",
      "comedy-old",
    ]);

    // Swap priority shortlist to tech #1, news #2: Priority stays newestFirst while Other shows flips to oldestFirst!
    await t.mutation(api.settings.updateGlobal, {
      at: at(21),
      patch: { queueOrder: "oldestFirst", priorityPodcastIds: [tech.podcastId, news.podcastId] },
    });
    expect(await order(t, names)).toEqual([
      "playing",
      "tech-new",
      "tech-old",
      "news-new",
      "news-old",
      "comedy-old",
      "comedy-new",
    ]);

    // Flipping priorityQueueOrder to oldestFirst sorts priority shows oldest-first independently.
    await t.mutation(api.settings.updateGlobal, {
      at: at(21.5),
      patch: { priorityQueueOrder: "oldestFirst" },
    });
    expect(await order(t, names)).toEqual([
      "playing",
      "tech-old",
      "tech-new",
      "news-old",
      "news-new",
      "comedy-old",
      "comedy-new",
    ]);

    // Clearing priority shows sorts every non-playing episode purely by pubDate.
    await t.mutation(api.settings.updateGlobal, {
      at: at(22),
      patch: { queueOrder: "newestFirst", priorityPodcastIds: [] },
    });
    expect(await order(t, names)).toEqual([
      "playing",
      "news-new",
      "tech-new",
      "comedy-new",
      "tech-old",
      "news-old",
      "comedy-old",
    ]);

    // Returning to manual restores the stored orderKey order.
    await t.mutation(api.settings.updateGlobal, {
      at: at(23),
      patch: { queueOrder: "manual" },
    });
    expect(await order(t, names)).toEqual([
      "playing",
      "comedy-old",
      "tech-old",
      "news-old",
      "comedy-new",
      "tech-new",
      "news-new",
    ]);
  });

  test("unsubscribed shows in priorityPodcastIds don't keep priority status", async () => {
    const { t, names, news, comedy } = await multiShowFixture();
    await t.mutation(api.settings.updateGlobal, {
      at: at(20),
      patch: { queueOrder: "newestFirst", priorityPodcastIds: [comedy.podcastId, news.podcastId] },
    });
    // Mark comedy unsubscribed while leaving one episode queued (as with a single-episode download).
    const userId = await t.userId();
    await t.run(async (ctx) => {
      const sub = await ctx.db
        .query("subscriptions")
        .withIndex("by_user_podcast", (q) => q.eq("userId", userId).eq("podcastId", comedy.podcastId))
        .unique();
      if (sub) await ctx.db.patch(sub._id, { subscribed: false });
    });
    expect(await order(t, names)).toEqual([
      "playing",
      "news-new",
      "news-old",
      "tech-new",
      "comedy-new",
      "tech-old",
      "comedy-old",
    ]);
  });

  test("feed ingestion into an empty queue and removing a playing head both sort every remaining row", async () => {
    const t = setup();
    const hour = 3_600_000;
    const other = await seedShow(t, 0, { title: "other" });
    const news = await seedShow(t, 0, { title: "news" });
    const third = await seedShow(t, 1, { title: "third" });
    await t.run(async (ctx) => {
      await ctx.db.patch("episodes", third.episodeIds[0]!, { pubDate: BASE - 9 * hour });
    });
    await t.mutation(api.settings.updateGlobal, {
      at: at(1),
      patch: { queueOrder: "newestFirst", priorityPodcastIds: [news.podcastId] },
    });
    // Non-priority episode arrives first via feed ingest into an empty queue, then priority arrives second.
    const ingestOne = async (podcastId: Id<"podcasts">, guid: string, title: string, pubDate: number) => {
      const claim = (await t.raw.mutation(internal.feeds.claimFetch, { podcastId }))!;
      await t.raw.mutation(internal.feeds.ingestEpisodes, {
        podcastId,
        lease: claim.lease,
        mode: "normal",
        isFirstChunk: true,
        episodes: [{ guid, title, enclosureUrl: `https://cdn.example.com/${guid}.mp3`, pubDate, duration: 600, transcripts: [] }],
      });
      await t.raw.mutation(internal.feeds.recordFetch, { podcastId, lease: claim.lease, status: 200, changed: true });
    };
    await ingestOne(other.podcastId, "other-1", "Other Ep", BASE - 5 * hour);
    await ingestOne(news.podcastId, "news-1", "News Ep", BASE - 1 * hour);
    const titles = async () => (await t.query(api.queue.upNext, {})).map((r) => r.row.episode.title);
    expect(await titles()).toEqual(["News Ep", "Other Ep"]);

    // Explicitly playing `third` pins it at index 0; removing it leaves 2 unpinned rows that still sort `["News Ep", "Other Ep"]`.
    await t.mutation(api.queue.playNow, { episodeId: third.episodeIds[0]!, at: at(4) });
    expect(await titles()).toEqual(["Ep 0", "News Ep", "Other Ep"]);
    await t.mutation(api.queue.remove, { episodeId: third.episodeIds[0]!, at: at(5) });
    expect(await titles()).toEqual(["News Ep", "Other Ep"]);
  });

  test("stale offline pin (playNow or move with pin) cannot clear or steal a newer playing pin", async () => {
    const { t, names, news, tech, playingShow } = await multiShowFixture();
    await t.mutation(api.settings.updateGlobal, {
      at: at(20),
      patch: { queueOrder: "newestFirst", priorityPodcastIds: [news.podcastId] },
    });
    // iPad starts `tech-old` at 10:05.
    await t.mutation(api.queue.playNow, { episodeId: tech.episodeIds[0]!, at: at(50) });
    expect((await order(t, names))[0]).toBe("tech-old");

    // Offline phone had auto-advanced to `playing` at 10:00 (older than iPad's 10:05 pin).
    expect(
      await t.mutation(api.queue.move, {
        episodeId: playingShow.episodeIds[0]!,
        afterEpisodeId: null,
        pin: true,
        at: at(40),
      }),
    ).toBe(false);
    // Offline phone also replays an older playNow for `news-old` at 10:01: mustn't steal `tech-old`'s pin.
    await t.mutation(api.queue.playNow, { episodeId: news.episodeIds[0]!, at: at(41) });
    const q = await t.query(api.queue.upNext, {});
    expect(q[0]!.item.episodeId).toBe(tech.episodeIds[0]);
    expect(q[0]!.item.pinned).toBe(true);
    expect(q.filter((r) => r.item.pinned)).toHaveLength(1);

    // Even if iPad then removes `tech-old` at 10:06 while it keeps playing, an older offline pin
    // from 10:00 still loses to the removed pinned head's tombstone.
    await t.mutation(api.queue.remove, { episodeId: tech.episodeIds[0]!, at: at(60) });
    expect(
      await t.mutation(api.queue.move, {
        episodeId: playingShow.episodeIds[0]!,
        afterEpisodeId: null,
        pin: true,
        at: at(42),
      }),
    ).toBe(false);
    const afterDelete = await t.query(api.queue.upNext, {});
    expect(afterDelete.some((r) => r.item.pinned)).toBe(false);
    expect(afterDelete[0]!.item.episodeId).toBe(news.episodeIds[1]);
  });

  test("pinning via queue:move promotes an existing item without resurrecting a removed one", async () => {
    const { t, names, news, playingShow } = await multiShowFixture();
    await t.mutation(api.settings.updateGlobal, {
      at: at(20),
      patch: { queueOrder: "newestFirst", priorityPodcastIds: [news.podcastId] },
    });
    // Remove `news-new` on another device, then a stale offline auto-advance tries to pin it.
    await t.mutation(api.queue.remove, { episodeId: news.episodeIds[1]!, at: at(21) });
    expect(
      await t.mutation(api.queue.move, {
        episodeId: news.episodeIds[1]!,
        afterEpisodeId: null,
        pin: true,
        at: at(22),
      }),
    ).toBe(false);
    expect(await order(t, names)).not.toContain("news-new");

    // Pinning an item still in the queue promotes it to index 0 and unpins the previous head.
    expect(
      await t.mutation(api.queue.move, {
        episodeId: news.episodeIds[0]!,
        afterEpisodeId: null,
        pin: true,
        at: at(23),
      }),
    ).toBe(true);
    const result = await order(t, names);
    expect(result[0]).toBe("news-old");
    // Old playing head is no longer pinned and sorts by date among other shows.
    expect(result.indexOf("playing")).toBeGreaterThan(1);
    expect(playingShow.episodeIds[0]).toBeDefined();
  });

  test("typo'd future pubDate falls back to firstSeenAt so it doesn't stick at the top of newestFirst", async () => {
    const t = setup();
    const show = await seedShow(t, 2, { title: "daily" });
    const now = Date.now();
    await t.run(async (ctx) => {
      await ctx.db.patch(show.episodeIds[0]!, { pubDate: Date.UTC(2099, 0, 1), firstSeenAt: now - 10 * 86_400_000 });
      await ctx.db.patch(show.episodeIds[1]!, { pubDate: now - 3_600_000, firstSeenAt: now - 3_600_000 });
    });
    const names = new Map<string, string>([
      [show.episodeIds[0]!, "typo-2099"],
      [show.episodeIds[1]!, "today"],
    ]);
    await t.mutation(api.queue.add, { episodeId: show.episodeIds[0]!, position: "bottom", at: at(1) });
    await t.mutation(api.queue.add, { episodeId: show.episodeIds[1]!, position: "bottom", at: at(2) });
    await t.mutation(api.settings.updateGlobal, { at: at(3), patch: { queueOrder: "newestFirst" } });
    expect(await order(t, names)).toEqual(["today", "typo-2099"]);
  });
});
