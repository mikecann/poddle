import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { api } from "../convex/_generated/api";
import { setup } from "./helpers";
import { seedShow } from "./seed";

const NOW = Date.UTC(2026, 0, 10);
const MIN = 60_000;
const YEAR = 365 * 86_400_000;

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW);
});
afterEach(() => vi.useRealTimers());

// A device whose clock is a year fast (set by hand, or booted with no network time) stamps every
// change a year ahead. Last-writer-wins mustn't let that lock the field against every other device.
describe("a device clock that runs ahead", () => {
  test("can't lock an episode's position or played mark", async () => {
    const t = setup();
    const { episodeIds: [ep] } = await seedShow(t, 1);
    await t.mutation(api.episodes.updatePosition, { episodeId: ep!, position: 100, positionUpdatedAt: NOW + YEAR, deviceId: "ipad" });
    await t.mutation(api.episodes.setPlayedState, { episodeId: ep!, played: true, at: NOW + YEAR });

    vi.setSystemTime(NOW + 5 * MIN);
    const later = NOW + 5 * MIN;
    expect(await t.mutation(api.episodes.updatePosition, { episodeId: ep!, position: 900, positionUpdatedAt: later, deviceId: "phone" })).toBe(true);
    expect(await t.mutation(api.episodes.setPlayedState, { episodeId: ep!, played: false, at: later })).toBe(true);
    expect((await t.query(api.episodes.get, { episodeId: ep! }))!.row.state).toMatchObject({ position: 900, played: false });
  });

  test("can't keep a finished episode in Up Next, or a removed one out of it", async () => {
    const t = setup();
    const { episodeIds: [a, b] } = await seedShow(t, 2);
    await t.mutation(api.queue.add, { episodeId: a!, position: "top", at: NOW + YEAR });
    await t.mutation(api.queue.remove, { episodeId: b!, at: NOW + YEAR });

    vi.setSystemTime(NOW + 5 * MIN);
    await t.mutation(api.episodes.setPlayedState, { episodeId: a!, played: true, at: NOW + 5 * MIN });
    expect(await t.mutation(api.queue.add, { episodeId: b!, position: "bottom", at: NOW + 5 * MIN })).toBe(true);
    expect((await t.query(api.queue.upNext, {})).map((r) => r.item.episodeId)).toEqual([b]);
  });

  test("can't lock a setting or a follow", async () => {
    const t = setup();
    const { podcastId } = await seedShow(t, 1);
    await t.mutation(api.settings.updateGlobal, { patch: { playbackSpeed: 2 }, at: NOW + YEAR });
    await t.mutation(api.podcasts.unsubscribe, { podcastId, at: NOW + YEAR });

    vi.setSystemTime(NOW + 5 * MIN);
    expect(await t.mutation(api.settings.updateGlobal, { patch: { playbackSpeed: 1.5 }, at: NOW + 5 * MIN })).toEqual(["playbackSpeed"]);
    await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/show.xml", at: NOW + 5 * MIN });
    expect((await t.query(api.podcasts.get, { podcastId }))!.podcast.subscribed).toBe(true);
  });

  test("a clock that's right is untouched", async () => {
    const t = setup();
    const { episodeIds: [ep] } = await seedShow(t, 1);
    await t.mutation(api.episodes.updatePosition, { episodeId: ep!, position: 100, positionUpdatedAt: NOW + 20_000, deviceId: "phone" });
    expect((await t.query(api.episodes.get, { episodeId: ep! }))!.row.state).toMatchObject({ position: 100, positionUpdatedAt: NOW + 20_000 });
  });
});
