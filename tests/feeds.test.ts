import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { api, internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { SYNC_WAKE_DELAY } from "../convex/devices";
import { nextCheckDelay } from "../convex/feeds";
import { drain, fixture, mockFetch, setup, type T } from "./helpers";

const FEED = "https://feeds.example.com/odd.xml";
const NOW = Date.UTC(2025, 9, 15, 0, 0);

const newItem = (n: number, date: string) => `
    <item>
      <title>Episode ${n}: Fresh</title>
      <guid>odd-ep-${n}</guid>
      <pubDate>${date}</pubDate>
      <enclosure url="https://cdn.example.com/odd/ep${n}.mp3" type="audio/mpeg"/>
      <itunes:duration>600</itunes:duration>
    </item>`;
const withNewItems = (...items: string[]) => fixture("odd-feed.xml").replace("<item>", items.join("") + "\n    <item>");

async function subscribeTo(t: T) {
  const podcastId = await t.mutation(api.podcasts.subscribe, { feedUrl: FEED, at: NOW });
  await drain(t);
  return podcastId;
}

async function inboxTitles(t: T) {
  return (await t.query(api.episodes.inbox, {})).map((r) => r.episode.title);
}
async function queueTitles(t: T) {
  return (await t.query(api.queue.upNext, {})).map((r) => r.row.episode.title);
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW);
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe("subscribing", () => {
  test("following again by a moved show's own address finds the same show", async () => {
    const t = setup();
    const moved = fixture("odd-feed.xml").replace("<channel>", "<channel><itunes:new-feed-url>https://New.Example.com/odd.xml</itunes:new-feed-url>");
    mockFetch({ [FEED]: moved, "https://new.example.com/odd.xml": moved });
    const podcastId = await subscribeTo(t);
    const { podcast } = (await t.query(api.podcasts.get, { podcastId }))!;
    expect(podcast.feedUrl).toBe("https://new.example.com/odd.xml");

    await t.mutation(api.podcasts.unsubscribe, { podcastId, at: NOW + 1000 });
    expect(await t.mutation(api.podcasts.subscribe, { feedUrl: podcast.feedUrl, at: NOW + 2000 })).toBe(podcastId);
  });

  test("first fetch creates every episode but only the latest lands in Up Next", async () => {
    const t = setup();
    mockFetch({ [FEED]: { body: fixture("odd-feed.xml"), headers: { etag: '"v1"' } } });
    const podcastId = await subscribeTo(t);

    const page = await t.query(api.podcasts.episodes, { podcastId, paginationOpts: { cursor: null, numItems: 50 } });
    expect(page.page).toHaveLength(4);
    expect(await queueTitles(t)).toEqual(["Episode 4: Chapters & Transcripts"]);
    expect(await inboxTitles(t)).toEqual([]);

    const show = await t.query(api.podcasts.get, { podcastId });
    expect(show?.podcast).toMatchObject({ title: "The Odd Show", subscribed: true, episodeCount: 4, artworkUrl: "https://cdn.example.com/odd-3000.jpg" });
  });

  test("first fetch queues the newest real episode, not one dated in the future", async () => {
    const t = setup();
    mockFetch({ [FEED]: withNewItems(newItem(5, "Thu, 15 Oct 2099 00:00:00 GMT")) });
    await subscribeTo(t);
    expect(await queueTitles(t)).toEqual(["Episode 4: Chapters & Transcripts"]);
  });

  test("refuses callers who aren't signed in", async () => {
    const t = setup();
    await expect(t.raw.query(api.episodes.inbox, {})).rejects.toThrow(/Sign in first/);
  });
});

describe("refreshing", () => {
  test("uses conditional GET and handles 304", async () => {
    const t = setup();
    mockFetch({ [FEED]: { body: fixture("odd-feed.xml"), headers: { etag: '"v1"', "last-modified": "Tue, 14 Oct 2025 18:00:00 GMT" } } });
    const podcastId = await subscribeTo(t);

    const fetchMock = mockFetch({ [FEED]: { status: 304 } });
    const r = await t.action(api.feedActions.refreshNow, { podcastId });
    expect(r.result?.status).toBe("notModified");
    const headers = fetchMock.mock.calls[0]![1]!.headers as Record<string, string>;
    expect(headers["If-None-Match"]).toBe('"v1"');
    expect(headers["If-Modified-Since"]).toBe("Tue, 14 Oct 2025 18:00:00 GMT");
  });

  // PODDLE-6: a feed host answering non-2xx made the return validators throw on `httpStatus`.
  test("a feed host's HTTP error comes back as an error result, not a throw", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);

    mockFetch({ [FEED]: { status: 522, body: "origin timed out" } });
    const r = await t.action(api.feedActions.refreshNow, { podcastId });
    expect(r.result).toEqual({ status: "error", newEpisodes: 0, error: "HTTP 522", httpStatus: 522 });

    // The scheduled poll goes through the internal action, which has its own validator.
    const polled = await t.action(internal.feedActions.fetchFeed, { podcastId, force: true });
    expect(polled).toMatchObject({ status: "error", httpStatus: 522 });
  });

  test("an unchanged body is skipped even without 304 support", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    const r = await t.action(api.feedActions.refreshNow, { podcastId });
    expect(r.result?.status).toBe("unchanged");
  });

  test("new episodes follow the show's rule and never clobber user state", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    const ep4 = (await t.query(api.queue.upNext, {}))[0]!.row.episode._id;
    await t.mutation(api.episodes.setStarredState, { episodeId: ep4, starred: true, at: NOW });
    await t.mutation(api.episodes.updatePosition, { episodeId: ep4, position: 99, positionUpdatedAt: NOW, deviceId: "phone" });

    // Publisher renames episode 4 and publishes episode 5.
    const body = withNewItems(newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")).replace(
      "Episode 4: Chapters &amp; Transcripts</title>",
      "Episode 4: Renamed</title>",
    );
    mockFetch({ [FEED]: body });
    const r = await t.action(api.feedActions.refreshNow, { podcastId });
    expect(r.result).toMatchObject({ status: "updated", newEpisodes: 1 });
    expect(await queueTitles(t)).toEqual(["Episode 4: Renamed", "Episode 5: Fresh"]);

    const detail = await t.query(api.episodes.get, { episodeId: ep4 });
    expect(detail?.row.state).toMatchObject({ starred: true, position: 99, positionDeviceId: "phone" });
  });

  test("back-catalogue items appearing later don't go to Up Next", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    mockFetch({ [FEED]: withNewItems(newItem(0, "Mon, 01 Jan 2024 00:00:00 GMT")) });
    const r = await t.action(api.feedActions.refreshNow, { podcastId });
    expect(r.result?.newEpisodes).toBe(1);
    expect(await queueTitles(t)).toEqual(["Episode 4: Chapters & Transcripts"]);
  });

  test("an item dated far in the future doesn't stop later episodes reaching Up Next", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    // A typo'd year: the publisher dates an item 2099.
    mockFetch({ [FEED]: withNewItems(newItem(5, "Thu, 15 Oct 2099 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    vi.setSystemTime(NOW + 86_400_000);
    mockFetch({ [FEED]: withNewItems(newItem(6, "Thu, 16 Oct 2025 00:00:00 GMT"), newItem(5, "Thu, 15 Oct 2099 00:00:00 GMT")) });
    const r = await t.action(api.feedActions.refreshNow, { podcastId });
    expect(r.result?.newEpisodes).toBe(1);
    expect(await queueTitles(t), "a future-dated item made a real new episode look like back catalogue").toContain("Episode 6: Fresh");
  });

  test("a show already stuck on a future latest episode date gets new episodes again", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    await t.run(async (ctx) => {
      await ctx.db.patch(podcastId, { latestEpisodeAt: Date.UTC(2099, 0, 1) });
    });
    mockFetch({ [FEED]: withNewItems(newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    expect(await queueTitles(t)).toContain("Episode 5: Fresh");
  });

  test("a show stuck on a future date still takes yesterday's episode as new", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    await t.run(async (ctx) => {
      await ctx.db.patch(podcastId, { latestEpisodeAt: Date.UTC(2099, 0, 1) });
    });
    // 30 hours old: inside the usual two days' slack for a late-arriving episode.
    mockFetch({ [FEED]: withNewItems(newItem(5, "Mon, 13 Oct 2025 18:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    expect(await queueTitles(t)).toContain("Episode 5: Fresh");
  });

  test("an item dated far in the future doesn't push real new episodes out of Keep latest", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { keepLatestDownloaded: 1 }, at: NOW });
    mockFetch({ [FEED]: withNewItems(newItem(5, "Thu, 15 Oct 2099 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    // Half a day later: a cap that let it count as up to a day ahead still ranked it first.
    vi.setSystemTime(NOW + 12 * 3_600_000);
    mockFetch({ [FEED]: withNewItems(newItem(6, "Wed, 15 Oct 2025 12:00:00 GMT"), newItem(5, "Thu, 15 Oct 2099 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    const titles = await queueTitles(t);
    expect(titles, "the future-dated item kept the newest slot and the real new episode came straight out").toContain("Episode 6: Fresh");
    expect(titles).not.toContain("Episode 5: Fresh");
  });

  /** Subscribed, with the first-fetch episode out of the way and two items queued. */
  async function withQueue(t: T) {
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    const first = (await t.query(api.queue.upNext, {}))[0]!.row.episode._id;
    await t.mutation(api.queue.remove, { episodeId: first, at: Date.now() });
    await seedQueue(t, podcastId, ["Playing", "Queued"]);
    return podcastId;
  }
  async function publishFresh(t: T, podcastId: Id<"podcasts">) {
    mockFetch({ [FEED]: withNewItems(newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
  }

  test.each([
    ["upNextBottom", ["Playing", "Queued", "Episode 5: Fresh"]],
    ["upNextTop", ["Playing", "Episode 5: Fresh", "Queued"]],
    ["none", ["Playing", "Queued"]],
  ] as const)("rule %s", async (rule, expectedQueue) => {
    const t = setup();
    const podcastId = await withQueue(t);
    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { newEpisodes: rule }, at: Date.now() });
    await publishFresh(t, podcastId);
    expect(await queueTitles(t)).toEqual(expectedQueue);
    expect(await inboxTitles(t)).toEqual([]);
  });

  test.each(["global", "show"] as const)("a stored %s inbox rule lands at the bottom of Up Next, never in an Inbox", async (where) => {
    const t = setup();
    const podcastId = await withQueue(t);
    // Rows an old client left behind (writes of `inbox` are now stored as upNextBottom).
    const userId = await t.userId();
    await t.run(async (ctx) => {
      if (where === "global") {
        await ctx.db.insert("globalSettings", { userId, newEpisodes: "inbox", fieldTimes: { newEpisodes: 1 }, updatedAt: 1 });
      } else {
        await ctx.db.insert("globalSettings", { userId, newEpisodes: "upNextTop", fieldTimes: { newEpisodes: 1 }, updatedAt: 1 });
        await ctx.db.insert("podcastSettings", { userId, podcastId, newEpisodes: "inbox", fieldTimes: { newEpisodes: 1 }, updatedAt: 1 });
      }
    });
    await publishFresh(t, podcastId);
    expect(await queueTitles(t)).toEqual(["Playing", "Queued", "Episode 5: Fresh"]);
    expect(await inboxTitles(t)).toEqual([]);
  });

  test("notifications go out only for new episodes on shows with them on", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { notifications: true }, at: NOW });
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    mockFetch({ [FEED]: withNewItems(newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    await drain(t);
    expect(log.mock.calls.flat().join("\n")).toContain("[apns] not configured, skipping: The Odd Show: Episode 5: Fresh");
    log.mockRestore();
  });

  /** Background sync pushes waiting to go out. */
  async function pendingWakes(t: T) {
    return await t.run(async (ctx) =>
      (await ctx.db.system.query("_scheduled_functions").collect()).filter(
        (f) => f.name.includes("sendSyncWake") && f.state.kind === "pending",
      ),
    );
  }

  test("new episodes in Up Next wake the phone in the background, once for the whole poll", async () => {
    const t = setup();
    const podcastId = await withQueue(t);
    // Subscribing happens with the app open, so it wakes nothing.
    expect(await pendingWakes(t)).toHaveLength(0);

    const publishedAt = Date.now(); // the setup's scheduled work has moved the clock on a little
    await publishFresh(t, podcastId);
    const [wake] = await pendingWakes(t);
    expect(wake?.args).toEqual([{ userId: await t.userId() }]);
    // Two minutes out, so the rest of the poll lands first.
    expect(wake!.scheduledTime - publishedAt).toBeGreaterThanOrEqual(SYNC_WAKE_DELAY);
    expect(wake!.scheduledTime - publishedAt).toBeLessThan(SYNC_WAKE_DELAY + 1000);

    // More of the same poll, a minute later: it rides along on the same push.
    vi.setSystemTime(NOW + 60_000);
    mockFetch({ [FEED]: withNewItems(newItem(6, "Wed, 15 Oct 2025 00:01:00 GMT"), newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    expect(await queueTitles(t)).toEqual(["Playing", "Queued", "Episode 5: Fresh", "Episode 6: Fresh"]);
    expect(await pendingWakes(t)).toHaveLength(1);

    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    await drain(t);
    expect(log.mock.calls.flat().join("\n")).toContain("[apns] not configured, skipping: sync wake");
    log.mockRestore();

    // The next poll's episodes get a push of their own.
    vi.setSystemTime(NOW + 20 * 60_000);
    mockFetch({ [FEED]: withNewItems(newItem(7, "Wed, 15 Oct 2025 00:20:00 GMT"), newItem(6, "Wed, 15 Oct 2025 00:01:00 GMT"), newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    expect(await pendingWakes(t)).toHaveLength(1);
  });

  test("a show set to Don't add wakes nothing", async () => {
    const t = setup();
    const podcastId = await withQueue(t);
    await t.mutation(api.settings.updatePodcast, { podcastId, patch: { newEpisodes: "none" }, at: Date.now() });
    await publishFresh(t, podcastId);
    expect(await pendingWakes(t)).toHaveLength(0);
  });
});

describe("refreshing everything", () => {
  const OTHER = "https://feeds.example.com/other.xml";
  const feedStates = (t: T) => t.run(async (ctx) => await ctx.db.query("feedStates").collect());

  // PODDLE-3: refreshing a big library failed because the mutation read and patched
  // every feed's state while fetches already in flight kept landing on them.
  test("schedules the stale feeds without touching any feed's bookkeeping", async () => {
    const t = setup();
    const fetchMock = mockFetch({ [FEED]: fixture("odd-feed.xml"), [OTHER]: fixture("odd-feed.xml") });
    await subscribeTo(t);
    const busy = await t.mutation(api.podcasts.subscribe, { feedUrl: OTHER, at: NOW });
    await drain(t);

    const fresh = await t.mutation(api.podcasts.subscribe, { feedUrl: "https://feeds.example.com/fresh.xml", at: NOW });
    await drain(t);
    // Three minutes on: one feed is mid-fetch, another was checked a minute ago.
    vi.setSystemTime(NOW + 3 * 60_000);
    await t.run(async (ctx) => {
      for (const s of await ctx.db.query("feedStates").collect()) {
        if (s.podcastId === busy) {
          const claim = (await ctx.db.query("feedFetches").withIndex("by_podcast", (q) => q.eq("podcastId", busy)).unique())!;
          await ctx.db.patch(claim._id, { state: { kind: "fetching", until: Date.now() + 60_000, startedAt: Date.now() } });
        }
        if (s.podcastId === fresh) await ctx.db.patch(s._id, { lastCheckedAt: Date.now() - 60_000 });
      }
    });
    const before = await feedStates(t);
    fetchMock.mockClear();

    expect(await t.action(api.feedActions.refreshNow, {})).toEqual({ scheduled: 1 });
    expect(await feedStates(t)).toEqual(before);

    await drain(t);
    expect(fetchMock.mock.calls.map((c) => String(c[0]))).toEqual([FEED]);
  });
});

describe("polling", () => {
  test("backs off quiet feeds and failing feeds", () => {
    const now = NOW;
    expect(nextCheckDelay(now - 86_400_000, 0, now)).toBe(15 * 60_000);
    expect(nextCheckDelay(now - 20 * 86_400_000, 0, now)).toBe(60 * 60_000);
    expect(nextCheckDelay(now - 400 * 86_400_000, 0, now)).toBe(12 * 3600_000);
    expect(nextCheckDelay(now, 2, now)).toBe(60 * 60_000);
    expect(nextCheckDelay(now, 10, now)).toBe(24 * 3600_000);
  });

  test("the cron only fetches subscribed feeds that are due", async () => {
    const t = setup();
    const fetchMock = mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);
    fetchMock.mockClear();

    expect(await t.mutation(internal.feeds.pollDueFeeds, {})).toBe(0);
    vi.setSystemTime(NOW + 16 * 60_000);
    expect(await t.mutation(internal.feeds.pollDueFeeds, {})).toBe(1);
    await drain(t);
    expect(fetchMock).toHaveBeenCalledTimes(1);

    await t.mutation(api.podcasts.unsubscribe, { podcastId, at: NOW + 17 * 60_000 });
    vi.setSystemTime(NOW + 3 * 3600_000);
    expect(await t.mutation(internal.feeds.pollDueFeeds, {})).toBe(0);
  });
});

/** Put fake episodes for a show straight into the queue, in order. */
async function seedQueue(t: T, podcastId: Id<"podcasts">, titles: string[]) {
  const ids = await t.run(async (ctx) => {
    const out = [];
    for (const title of titles) {
      out.push(
        await ctx.db.insert("episodes", {
          podcastId,
          title,
          enclosureUrl: `https://x.example.com/${title}.mp3`,
          transcripts: [],
          isGhost: false,
          firstSeenAt: NOW,
          updatedAt: NOW,
        }),
      );
    }
    return out;
  });
  for (const episodeId of ids) await t.mutation(api.queue.add, { episodeId, position: "bottom", at: Date.now() });
  return ids;
}

describe("the fetch lease", () => {
  // A fetch that ran past its 5-minute lease used to clear the lease of the fetch
  // that took over when it finally reported, letting a third start alongside it,
  // and wrote its older answer over the newer one's bookkeeping.
  test("a fetch that outlived its lease can't release or overwrite the one that took over", async () => {
    const t = setup();
    const podcastId = await t.mutation(internal.podcasts.ensurePodcast, { feedUrl: FEED, title: "Odd" });
    const slow = (await t.mutation(internal.feeds.claimFetch, { podcastId }))!;
    expect(await t.mutation(internal.feeds.claimFetch, { podcastId })).toBeNull();

    vi.setSystemTime(NOW + 6 * 60_000);
    const fresh = (await t.mutation(internal.feeds.claimFetch, { podcastId }))!;
    expect(fresh.lease).not.toBe(slow.lease);

    await t.mutation(internal.feeds.recordFetch, { podcastId, lease: slow.lease, status: 500, error: "HTTP 500", changed: false });
    const claim = () => t.run(async (ctx) => (await ctx.db.query("feedFetches").first())?.state);
    expect(await claim()).toMatchObject({ kind: "fetching", until: fresh.lease });
    const state = await t.run(async (ctx) => await ctx.db.query("feedStates").first());
    expect(state).toMatchObject({ consecutiveErrors: 0 });
    expect(state?.lastError).toBeUndefined();
    expect(await t.mutation(internal.feeds.claimFetch, { podcastId })).toBeNull();

    await t.mutation(internal.feeds.recordFetch, { podcastId, lease: fresh.lease, status: 200, changed: false });
    expect(await claim()).toEqual({ kind: "idle" });
  });

  // From a cross-lab review: a fetch stalled reading its body past the claim
  // stored its older episodes and show details over the newer fetch's.
  test("a fetch that lost its lease stores nothing", async () => {
    const t = setup();
    const podcastId = await t.mutation(internal.podcasts.ensurePodcast, { feedUrl: FEED, title: "Odd" });
    const slow = (await t.mutation(internal.feeds.claimFetch, { podcastId }))!;
    vi.setSystemTime(NOW + 6 * 60_000);
    await t.mutation(internal.feeds.claimFetch, { podcastId });
    await t.mutation(internal.feeds.updatePodcastMeta, { podcastId, lease: slow.lease, title: "Old title" });
    const result = await t.mutation(internal.feeds.ingestEpisodes, {
      podcastId,
      lease: slow.lease,
      mode: "normal",
      isFirstChunk: true,
      episodes: [{ guid: "x", title: "Old episode", enclosureUrl: "https://cdn.example.com/x.mp3", transcripts: [] } as never],
    });
    expect(result).toMatchObject({ created: 0, lostLease: true });
    const podcast = await t.run(async (ctx) => await ctx.db.get(podcastId));
    expect(podcast?.title).toBe("Odd");
  });

  test("volatile XML changes outside parsed fields skip ingestion via parsedHash", async () => {
    const t = setup();
    const original = fixture("odd-feed.xml");
    mockFetch({ [FEED]: original });
    const podcastId = await subscribeTo(t);

    const beforeUpdated = await t.run(async (ctx) => {
      const eps = await ctx.db.query("episodes").collect();
      return eps.map((e) => e.updatedAt);
    });

    vi.setSystemTime(NOW + 60_000);
    // Change XML wrapper (<lastBuildDate> / comment) without changing any parsed show or episode field.
    const bumpedXml = original.replace("<channel>", "<channel>\n    <!-- regenerated -->\n    <lastBuildDate>Thu, 16 Oct 2025 00:00:00 GMT</lastBuildDate>");
    mockFetch({ [FEED]: bumpedXml });
    const r = await t.action(api.feedActions.refreshNow, { podcastId });
    expect(r.result).toEqual({ status: "unchanged", newEpisodes: 0 });

    const afterUpdated = await t.run(async (ctx) => {
      const eps = await ctx.db.query("episodes").collect();
      return eps.map((e) => e.updatedAt);
    });
    expect(afterUpdated).toEqual(beforeUpdated);
  });

  test("notesHash skips unchanged show notes and still updates edited ones", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    const podcastId = await subscribeTo(t);

    const ep4Before = await t.run(async (ctx) => {
      const ep = (await ctx.db.query("episodes").collect()).find((e) => e.title.startsWith("Episode 4"))!;
      const note = await ctx.db.query("episodeNotes").withIndex("by_episode", (q) => q.eq("episodeId", ep._id)).unique();
      return { ep, note };
    });
    expect(ep4Before.ep.notesHash).toBeTruthy();

    // Add a new episode without touching episode 4's show notes: episode 4 stays untouched.
    vi.setSystemTime(NOW + 120_000);
    mockFetch({ [FEED]: withNewItems(newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")) });
    await t.action(api.feedActions.refreshNow, { podcastId });
    const ep4AfterNew = await t.run(async (ctx) => await ctx.db.get(ep4Before.ep._id));
    expect(ep4AfterNew?.updatedAt).toBe(ep4Before.ep.updatedAt);

    // Now edit episode 4's show notes: notesHash changes and episodeNotes updates.
    vi.setSystemTime(NOW + 240_000);
    const edited = withNewItems(newItem(5, "Wed, 15 Oct 2025 00:00:00 GMT")).replace(
      "for episode 4.",
      "Updated show notes body.",
    );
    mockFetch({ [FEED]: edited });
    await t.action(api.feedActions.refreshNow, { podcastId });
    const ep4AfterEdit = await t.run(async (ctx) => {
      const ep = await ctx.db.get(ep4Before.ep._id);
      const note = await ctx.db.query("episodeNotes").withIndex("by_episode", (q) => q.eq("episodeId", ep4Before.ep._id)).unique();
      return { ep, note };
    });
    expect(ep4AfterEdit.note?.html).toContain("Updated show notes body.");
    expect(ep4AfterEdit.ep?.notesHash).not.toBe(ep4Before.ep.notesHash);
  });

  test("PODDLE_DISABLE_FEED_POLLING=1 pauses pollDueFeeds", async () => {
    const t = setup();
    mockFetch({ [FEED]: fixture("odd-feed.xml") });
    await subscribeTo(t);
    vi.setSystemTime(NOW + 24 * 3600_000);
    vi.stubEnv("PODDLE_DISABLE_FEED_POLLING", "1");
    try {
      expect(await t.mutation(internal.feeds.pollDueFeeds, {})).toBe(0);
    } finally {
      vi.unstubAllEnvs();
    }
  });
});
