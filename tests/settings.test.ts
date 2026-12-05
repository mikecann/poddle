import { describe, expect, test } from "vitest";
import { api } from "../convex/_generated/api";
import { DEFAULT_GLOBAL_SETTINGS, resolveShowSettings } from "../convex/lib/settings";
import { setup } from "./helpers";
import { BASE, seedShow } from "./seed";

describe("resolveShowSettings", () => {
  test("override ?? global, with inherited keys listed", () => {
    const r = resolveShowSettings({ ...DEFAULT_GLOBAL_SETTINGS, playbackSpeed: 1.5 }, { smartSpeed: false, voiceBoost: undefined });
    expect(r.playbackSpeed).toBe(1.5);
    expect(r.smartSpeed).toBe(false);
    expect(r.voiceBoost).toBe(true);
    expect(r.inherited).toContain("playbackSpeed");
    expect(r.inherited).not.toContain("smartSpeed");
  });

  test("a stored inbox rule (deprecated) resolves to upNextBottom", () => {
    expect(resolveShowSettings({ newEpisodes: "inbox" }, null).newEpisodes).toBe("upNextBottom");
    expect(resolveShowSettings({ newEpisodes: "upNextTop" }, { newEpisodes: "inbox" }).newEpisodes).toBe("upNextBottom");
  });

  test("defaults from decisions.md", () => {
    const r = resolveShowSettings(null, null);
    expect(r).toMatchObject({ playbackSpeed: 1, smartSpeed: true, voiceBoost: true, newEpisodes: "upNextBottom", notifications: false });
    expect(DEFAULT_GLOBAL_SETTINGS).toMatchObject({ skipBackSeconds: 15, skipForwardSeconds: 30, autoRewind: true, remoteNextPrevious: "skip" });
  });

  test("the speed-up method defaults to the speech-tuned stretcher, and a show can override it", () => {
    expect(resolveShowSettings(null, null).timePitch).toBe("timeDomain");
    const r = resolveShowSettings(null, { timePitch: "spectral" });
    expect(r.timePitch).toBe("spectral");
    expect(r.inherited).not.toContain("timePitch");
  });
});

describe("settings functions", () => {
  test("an old client writing inbox stores upNextBottom", async () => {
    const t = setup();
    const { podcastId } = await seedShow(t, 1);
    await t.mutation(api.settings.updateGlobal, { patch: { newEpisodes: "inbox" }, at: BASE });
    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { newEpisodes: "inbox" }, at: BASE });
    expect((await t.query(api.settings.getGlobal, {})).newEpisodes).toBe("upNextBottom");
    expect((await t.query(api.settings.forPodcast, { podcastId })).overrides.newEpisodes).toBe("upNextBottom");
  });

  test("a show inherits global changes live until it overrides, and null resets", async () => {
    const t = setup();
    const { podcastId } = await seedShow(t, 1);
    await t.mutation(api.settings.updateGlobal, { patch: { playbackSpeed: 1.8 }, at: BASE });
    expect((await t.query(api.settings.resolved, { podcastId })).playbackSpeed).toBe(1.8);

    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { playbackSpeed: 1.25, smartSpeed: false }, at: BASE + 1 });
    await t.mutation(api.settings.updateGlobal, { patch: { playbackSpeed: 2.0, smartSpeed: true }, at: BASE + 2 });
    const r = await t.query(api.settings.forPodcast, { podcastId });
    expect(r.overrides).toEqual({ playbackSpeed: 1.25, smartSpeed: false });
    expect(r.resolved).toMatchObject({ playbackSpeed: 1.25, smartSpeed: false, voiceBoost: true });

    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { playbackSpeed: null }, at: BASE + 3 });
    expect((await t.query(api.settings.resolved, { podcastId })).playbackSpeed).toBe(2.0);
  });

  test("per-field last-writer-wins", async () => {
    const t = setup();
    const { podcastId } = await seedShow(t, 1);
    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { playbackSpeed: 1.5 }, at: BASE + 10 });
    const applied = await t.mutation(api.settings.updatePodcast, {
      podcastId,
      patch: { playbackSpeed: 1.1, voiceBoost: false },
      at: BASE + 5,
    });
    expect(applied).toEqual(["voiceBoost"]);
    const r = await t.query(api.settings.forPodcast, { podcastId });
    expect(r.overrides).toEqual({ playbackSpeed: 1.5, voiceBoost: false });
    expect((await t.query(api.settings.getGlobal, {})).timeZone).toBe("Australia/Sydney");
  });
});

describe("settings queries with a stored global row", () => {
  test("getGlobal and forPodcast return only setting fields once the row exists", async () => {
    const t = setup();
    await t.mutation(api.settings.updateGlobal, { at: BASE, patch: { playbackSpeed: 2 } });
    const global = await t.query(api.settings.getGlobal, {});
    expect(global.playbackSpeed).toBe(2);
    expect(global).not.toHaveProperty("_id");
    expect(global).not.toHaveProperty("fieldTimes");
    const { podcastId } = await seedShow(t, 1);
    const show = await t.query(api.settings.forPodcast, { podcastId });
    expect(show.resolved.playbackSpeed).toBe(2);
  });

  test("queueOrder and priorityPodcastIds default cleanly and deduplicate on write", async () => {
    const t = setup();
    const { podcastId: p1 } = await seedShow(t, 1, { title: "abc" });
    const { podcastId: p2 } = await seedShow(t, 1, { title: "mike" });
    expect(await t.query(api.settings.getGlobal, {})).toMatchObject({
      queueOrder: "manual",
      priorityQueueOrder: "newestFirst",
      priorityPodcastIds: [],
    });
    await t.mutation(api.settings.updateGlobal, {
      at: BASE + 10,
      patch: { queueOrder: "oldestFirst", priorityQueueOrder: "newestFirst", priorityPodcastIds: [p2, p1, p2] },
    });
    expect(await t.query(api.settings.getGlobal, {})).toMatchObject({
      queueOrder: "oldestFirst",
      priorityQueueOrder: "newestFirst",
      priorityPodcastIds: [p2, p1],
    });
  });

  test("atomic addPriorityShow / removePriorityShow merge concurrent edits and reject unfollowed shows", async () => {
    const t = setup();
    const { podcastId: news } = await seedShow(t, 1, { title: "news" });
    const { podcastId: tech } = await seedShow(t, 1, { title: "tech" });
    const { podcastId: unsub } = await seedShow(t, 1, { title: "unsub" });
    await t.mutation(api.podcasts.unsubscribe, { podcastId: unsub, at: BASE + 1 });

    // iPad adds `news` at 10:00; offline iPhone adds `tech` at 10:01 -> both survive.
    expect(await t.mutation(api.settings.addPriorityShow, { podcastId: news, at: BASE + 10 })).toBe(true);
    expect(await t.mutation(api.settings.addPriorityShow, { podcastId: tech, at: BASE + 11 })).toBe(true);
    expect((await t.query(api.settings.getGlobal, {})).priorityPodcastIds).toEqual([news, tech]);

    // Stale offline device trying to prioritize an unfollowed show is rejected (and filtered on updateGlobal).
    expect(await t.mutation(api.settings.addPriorityShow, { podcastId: unsub, at: BASE + 12 })).toBe(false);
    await t.mutation(api.settings.updateGlobal, {
      at: BASE + 13,
      patch: { priorityPodcastIds: [unsub, tech, news] },
    });
    expect((await t.query(api.settings.getGlobal, {})).priorityPodcastIds).toEqual([tech, news]);

    // Removing `news` leaves `tech`; a stale replayed add of `news` doesn't undo it.
    expect(await t.mutation(api.settings.removePriorityShow, { podcastId: news, at: BASE + 20 })).toBe(true);
    expect(await t.mutation(api.settings.addPriorityShow, { podcastId: news, at: BASE + 15 })).toBe(false);
    expect((await t.query(api.settings.getGlobal, {})).priorityPodcastIds).toEqual([tech]);
  });

  test("reorderPriorityShows is a pure permutation: preserves earlier concurrent adds/unfollows and never resurrects removes", async () => {
    const t = setup();
    const { podcastId: news } = await seedShow(t, 1, { title: "news" });
    const { podcastId: tech } = await seedShow(t, 1, { title: "tech" });
    const { podcastId: weather } = await seedShow(t, 1, { title: "weather" });
    await t.mutation(api.settings.addPriorityShow, { podcastId: news, at: BASE + 1 });
    await t.mutation(api.settings.addPriorityShow, { podcastId: tech, at: BASE + 2 });

    // iPad adds `weather` at 10:01; offline iPhone swaps [tech, news] at 10:02 (later timestamp!) -> `weather` survives.
    await t.mutation(api.settings.addPriorityShow, { podcastId: weather, at: BASE + 10 });
    await t.mutation(api.settings.reorderPriorityShows, { podcastIds: [tech, news], at: BASE + 20 });
    expect((await t.query(api.settings.getGlobal, {})).priorityPodcastIds).toEqual([tech, news, weather]);

    // iPad removes `news` at 10:03; offline iPhone reorders [news, tech, weather] at 10:04 -> `news` is NOT resurrected.
    await t.mutation(api.settings.removePriorityShow, { podcastId: news, at: BASE + 30 });
    await t.mutation(api.settings.reorderPriorityShows, { podcastIds: [news, weather, tech], at: BASE + 40 });
    expect((await t.query(api.settings.getGlobal, {})).priorityPodcastIds).toEqual([weather, tech]);

    // Unfollow `weather`, reorder `[tech]`, then Undo (resubscribe) -> `weather` stays preserved in the shortlist.
    await t.mutation(api.podcasts.unsubscribe, { podcastId: weather, at: BASE + 50 });
    await t.mutation(api.settings.reorderPriorityShows, { podcastIds: [tech], at: BASE + 60 });
    expect((await t.query(api.settings.getGlobal, {})).priorityPodcastIds).toEqual([tech, weather]);
  });
});

