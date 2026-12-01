import { describe, expect, test } from "vitest";
import { api } from "../convex/_generated/api";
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
