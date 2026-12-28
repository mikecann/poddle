import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { api, internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { countsAsListened, parseOvercastOpml } from "../convex/lib/opml";
import { drain, fixture, mockFetch, podcastViews, setup, type T } from "./helpers";

const NOW = Date.UTC(2025, 9, 15);

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW);
  mockFetch({
    "https://feeds.example.com/techtalk.xml": fixture("techtalk-feed.xml"),
    "https://feeds.example.com/oldfav.xml": fixture("oldfav-feed.xml"),
    "https://feeds.example.com/dead.xml": { status: 404 },
  });
});
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe("parseOvercastOpml", () => {
  test("feeds, episodes and playlists from the extended export", () => {
    const x = parseOvercastOpml(fixture("overcast-all-data.opml"));
    expect(x.hasEpisodeData).toBe(true);
    expect(x.feeds.map((f) => [f.overcastId, f.subscribed, f.notifications, f.episodes.length])).toEqual([
      [101, true, true, 6],
      [202, false, false, 1],
      [303, true, false, 1],
    ]);
    expect(x.feeds[0]!.addedAt).toBe(Date.parse("2023-03-04T09:15:00-05:00"));
    const ep = x.feeds[0]!.episodes[0]!;
    expect(ep).toMatchObject({ overcastId: 1001, played: true, userDeleted: true, enclosureUrl: "https://cdn.example.com/ttw/1.mp3" });
    expect(x.feeds[0]!.episodes[2]!.userRecommendedAt).toBe(Date.parse("2025-09-16T21:50:00+10:00"));
    expect(x.feeds[0]!.episodes[2]!.pubDate).toBe(Date.UTC(2025, 8, 15, 14));
    expect(x.playlists).toEqual([
      {
        title: "All Episodes",
        smart: true,
        sorting: "chronological",
        includePodcastIds: [101, 303],
        priorityPodcastIds: [],
        includeEpisodeIds: [],
        sortedEpisodeIds: [],
      },
      { title: "Empty", smart: false, sorting: "manual", includePodcastIds: [], priorityPodcastIds: [], includeEpisodeIds: [], sortedEpisodeIds: [] },
    ]);
  });

  test("plain subscription OPML parses with no episode data", () => {
    const x = parseOvercastOpml(`<?xml version="1.0"?><opml version="1.0"><body><outline text="feeds">
      <outline type="rss" text="A" title="A" xmlUrl="https://a.example.com/rss" overcastId="1"/></outline></body></opml>`);
    expect(x.hasEpisodeData).toBe(false);
    expect(x.feeds[0]).toMatchObject({ feedUrl: "https://a.example.com/rss", subscribed: true });
  });

  test("listened rule: played or more than 5 minutes in", () => {
    expect(countsAsListened({ played: true })).toBe(true);
    expect(countsAsListened({ played: false, progress: 301 })).toBe(true);
    expect(countsAsListened({ played: false, progress: 120 })).toBe(false);
  });
});

async function runImport(t: T, assumedSpeed = 1.5) {
  const batchId = await t.mutation(api.overcastImport.startOvercastImport, {
    opml: fixture("overcast-all-data.opml"),
    assumedSpeed,
  });
  await drain(t);
  return (await t.query(api.overcastImport.getImport, { batchId }))!;
}

describe("dates in the export", () => {
  test("a typo'd future date doesn't lock an episode in Up Next or hide the ones published since", async () => {
    const t = setup();
    // TTW 2 says 2099 and has no last-changed date, so its own date is all the import has.
    const opml = fixture("overcast-all-data.opml")
      .replace('pubDate="2025-09-08T10:00:00-04:00" title="TTW 2: Halfway"', 'pubDate="2099-09-08T10:00:00-04:00" title="TTW 2: Halfway"')
      .replace(' userUpdatedDate="2025-09-09T07:30:00+10:00" progress="1834"', ' progress="1834"');
    await t.mutation(api.overcastImport.startOvercastImport, { opml, assumedSpeed: 1.5 });
    await drain(t);
    const queue = await t.query(api.queue.upNext, {});
    expect(queue.map((q) => q.row.episode.title)).toContain("TTW 6: Brand new");
    const halfway = queue.find((q) => q.row.episode.title === "TTW 2: Halfway")!;
    expect(await t.mutation(api.queue.remove, { episodeId: halfway.item.episodeId, at: Date.now() })).toBe(true);
  });
});

async function snapshot(t: T) {
  const podcasts = await podcastViews(t);
  return await t.run(async (ctx) => ({
    podcasts,
    episodes: await ctx.db.query("episodes").collect(),
    states: await ctx.db.query("episodeStates").collect(),
    sessions: await ctx.db.query("listeningSessions").collect(),
    events: await ctx.db.query("libraryEvents").collect(),
    settings: await ctx.db.query("podcastSettings").collect(),
  }));
}

describe("Overcast import", () => {
  test("maps shows, episodes, state and estimated sessions", async () => {
    const t = setup();
    const batch = await runImport(t);
    expect(batch.status).toBe("done");
    expect(batch.counts).toMatchObject({
      podcasts: 3,
      subscribedPodcasts: 2,
      podcastsProcessed: 3,
      feedsFailed: 1,
      episodes: 8,
      episodesMatched: 6,
      ghostEpisodes: 2,
      playedEpisodes: 5,
      inProgressEpisodes: 2,
      starredEpisodes: 1,
      sessions: 6,
      estimatedDurationSessions: 2,
      earliestListenAt: Date.parse("2022-02-03T20:00:00Z") - 1200_000,
      upNextEpisodes: 3,
    });
    // TTW 1, TTW 2 (progress), TTW 3, TTW 0 (ghost: show median 3400), OF 1, DF 1 (dead feed: overall median 3200)
    expect(batch.counts.estimatedListenSeconds).toBeCloseTo((3600 + 1834 + 4000 + 3400 + 1800 + 3200) / 1.5, 6);
    expect(batch.medianDuration).toBe(3200);
    expect(batch.playlists).toHaveLength(2);
    expect(batch.playlists[0]!.podcastIds).toHaveLength(2);
    expect(batch.failedFeeds).toEqual([
      expect.objectContaining({ title: "Dead Feed", feedUrl: "https://feeds.example.com/dead.xml", status: 404, error: "HTTP 404" }),
    ]);

    const db = await snapshot(t);
    const show = (title: string) => db.podcasts.find((p) => p.title === title)!;
    expect(show("Tech Talk Weekly")).toMatchObject({ subscribed: true, overcastId: 101, subscribedAt: Date.parse("2023-03-04T09:15:00-05:00") });
    expect(show("Old Favourite")).toMatchObject({ subscribed: false, overcastId: 202 });
    expect(show("Dead Feed")).toMatchObject({ subscribed: true });
    expect(db.settings.find((s) => s.podcastId === show("Tech Talk Weekly")._id)?.notifications).toBe(true);

    const ep = (title: string) => db.episodes.find((e) => e.title === title)!;
    const st = (title: string) => db.states.find((s) => s.episodeId === ep(title)._id)!;
    // Matched by enclosure with a different query string.
    expect(ep("TTW 1: Played").isGhost).toBe(false);
    expect(st("TTW 1: Played")).toMatchObject({ played: true, archived: true, playedAt: Date.parse("2025-09-02T08:00:00+10:00") });
    // In progress.
    expect(st("TTW 2: Halfway")).toMatchObject({ played: false, position: 1834 });
    // Matched by title + date after a CDN move; starred.
    expect(ep("TTW 3: Moved CDN")).toMatchObject({ isGhost: false, guid: "ttw-3" });
    expect(st("TTW 3: Moved CDN")).toMatchObject({ starred: true, played: true });
    // Gone from the feed: a ghost.
    expect(ep("TTW 0: Gone from feed")).toMatchObject({ isGhost: true, enclosureUrl: "https://oldcdn.example.com/ttw/0.mp3" });
    // Deleted unplayed = skipped.
    expect(st("TTW 4: Skipped")).toMatchObject({ archived: true, played: false });
    expect(db.events.some((e) => e.type === "skipped" && e.episodeId === ep("TTW 4: Skipped")._id)).toBe(true);
    expect(st("TTW 5: Barely started").position).toBe(120);
    // Overcast has no Inbox: unplayed episodes go to Up Next (chronological, as
    // the main playlist sorts), including the one he hadn't touched yet.
    expect(await t.query(api.episodes.inbox, {})).toEqual([]);
    expect(db.states.find((s) => s.episodeId === ep("TTW 6: Brand new")._id)).toBeUndefined();
    const queue = await t.query(api.queue.upNext, {});
    expect(queue.map((q) => q.row.episode.title)).toEqual(["TTW 2: Halfway", "TTW 5: Barely started", "TTW 6: Brand new"]);
    // The dead feed's episode is a ghost; its session uses the overall median.
    expect(ep("DF 1").isGhost).toBe(true);
    expect(db.sessions.find((s) => s.sessionId === "overcast:3001")).toMatchObject({ contentEnd: 3200, isEstimated: true });

    const session = db.sessions.find((s) => s.sessionId === "overcast:1003")!;
    expect(session).toMatchObject({ isEstimated: true, source: "overcastImport", rate: 1.5, contentEnd: 4000 });
    expect(session.endedAt).toBe(Date.parse("2025-09-16T21:45:00+10:00"));
    expect(session.endedAt - session.startedAt).toBe(Math.round((4000 / 1.5) * 1000));
    expect(db.sessions.map((s) => s.sessionId).sort()).toEqual([
      "overcast:1001",
      "overcast:1002",
      "overcast:1003",
      "overcast:1004",
      "overcast:2001",
      "overcast:3001",
    ]);

    // Past shows: unsubscribed with history.
    expect((await t.query(api.podcasts.pastShows, {})).map((p) => p.title)).toEqual(["Old Favourite"]);
    // Stats see the history.
    const y = await t.query(api.stats.summary, { period: "year", anchorDay: "2025-06-01" });
    expect(y.completion.completed).toBe(3); // TTW 1, TTW 3, DF 1
    expect(y.includesEstimated).toBe(true);
    // Year in Review says the estimates run up to when the import finished. It read the
    // stored batch's finishedAt, which went when the importBatch machine took it over.
    const review = await t.query(api.stats.yearInReview, { year: 2025 });
    expect(review.estimatedBefore).toBe(batch.finishedAt);
    expect(batch.finishedAt).toBeGreaterThan(batch.startedAt);
  });

  test("re-running is idempotent and keeps newer Poddle changes", async () => {
    const t = setup();
    await runImport(t);
    const before = await snapshot(t);
    const ttw2 = before.episodes.find((e) => e.title === "TTW 2: Halfway")!;
    await t.mutation(api.episodes.updatePosition, { episodeId: ttw2._id, position: 4000, positionUpdatedAt: NOW, deviceId: "phone" });

    const again = await runImport(t);
    expect(again.counts.sessions).toBe(6);
    const after = await snapshot(t);
    expect(after.podcasts).toHaveLength(before.podcasts.length);
    expect(after.episodes).toHaveLength(before.episodes.length);
    expect(after.states).toHaveLength(before.states.length);
    expect(after.sessions).toHaveLength(before.sessions.length);
    expect(after.events).toHaveLength(before.events.length);
    expect(after.states.find((s) => s.episodeId === ttw2._id)?.position).toBe(4000);
    const y = await t.query(api.stats.summary, { period: "all" });
    expect(y.totals.sessions).toBe(6);
    expect(await t.query(api.queue.upNext, {})).toHaveLength(3);
  });

  test("warns on the plain subscriptions export", async () => {
    const t = setup();
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, {
      opml: `<?xml version="1.0"?><opml version="1.0"><body><outline type="rss" text="Old" title="Old" xmlUrl="https://feeds.example.com/oldfav.xml"/></body></opml>`,
      assumedSpeed: 1,
    });
    await drain(t);
    const batch = await t.query(api.overcastImport.getImport, { batchId });
    expect(batch?.status).toBe("done");
    expect(batch?.warning).toMatch(/All data/);
    expect(batch?.counts.subscribedPodcasts).toBe(1);
  });
});

// The import runs as a chain of scheduled actions (importActions.processBatch).
// These cover what happens when that chain is interrupted or races something.
describe("Overcast import, when things go wrong", { timeout: 60_000 }, () => {
  const MIN = 60_000;
  const TTW = "https://feeds.example.com/techtalk.xml";

  /** Starts an import and runs only the parse: the batch is fetching, its first worker run is scheduled but hasn't run. */
  async function parsedOnly(t: T) {
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { opml: fixture("overcast-all-data.opml"), assumedSpeed: 1.5 });
    await clockOn(t, 0); // the read, which is due now, and not the read's 15-minute deadline
    return batchId;
  }

  /** Scheduled jobs of `fn` that haven't run are lost, as if the deployment dropped them. */
  async function lose(t: T, fn: "processBatch" | "parse") {
    await t.run(async (ctx) => {
      for (const job of await ctx.db.system.query("_scheduled_functions").collect()) {
        if (job.state.kind === "pending" && job.name.includes(fn)) await ctx.scheduler.cancel(job._id);
      }
    });
  }

  /** The worker chain dies: the next run it scheduled never happens. */
  const killWorker = (t: T, _batchId: Id<"importBatches">) => lose(t, "processBatch");

  /** Which run of the worker owns the batch now. */
  const workerOf = (t: T, batchId: Id<"importBatches">) =>
    t.run(async (ctx) => {
      const state = (await ctx.db.get(batchId))!.state;
      return state.kind === "fetching" ? state.worker : 0;
    });

  /** The clock moves on `minutes`, and whatever timer falls due fires (but not what it schedules). */
  async function clockOn(t: T, minutes: number) {
    vi.advanceTimersByTime(minutes * MIN);
    await t.finishInProgressScheduledFunctions();
  }

  const batchOf = async (t: T, batchId: Id<"importBatches">) => (await t.query(api.overcastImport.getImport, { batchId }))!;
  const scratchRows = (t: T) =>
    t.run(async (ctx) => [
      ...(await ctx.db.query("importItems").collect()),
      ...(await ctx.db.query("importQueue").collect()),
      ...(await ctx.db.query("importUpNext").collect()),
    ]);

  /** The batch's CHECK timer (and anything it starts) runs, 5 minutes on. */
  const watchdog = (t: T) => drain(t);

  // A fetch of the same feed already running (the poller, someone else adding the
  // show) made the import's claim answer "busy", which it took as fetched. It then
  // matched the history against whatever episodes happened to be stored: here none,
  // so every played episode became a ghost.
  test("a feed another fetch is holding is fetched once it's free, not matched against nothing", async () => {
    const t = setup();
    const podcastId = await t.mutation(internal.podcasts.ensurePodcast, { feedUrl: TTW, title: "Tech Talk Weekly" });
    await t.run(async (ctx) => {
      await ctx.db.insert("feedFetches", { podcastId, state: { kind: "fetching", until: NOW + 2 * MIN, startedAt: NOW } });
    });
    const batch = await runImport(t);
    expect(batch.status).toBe("done");
    expect(batch.counts).toMatchObject({ podcastsProcessed: 3, episodesMatched: 6, ghostEpisodes: 2, upNextEpisodes: 3 });
    const db = await snapshot(t);
    expect(db.episodes.find((e) => e.title === "TTW 1: Played")?.isGhost).toBe(false);
  });

  // Nothing watched the chain: if one of its actions died, the batch said
  // "fetching" forever and the app's import screen never finished.
  test("an import whose worker died picks up where it left off", async () => {
    const t = setup();
    const batchId = await parsedOnly(t);
    await killWorker(t, batchId);
    await clockOn(t, 4);
    expect((await batchOf(t, batchId)).status).toBe("fetching"); // not stalled long enough yet
    expect(await workerOf(t, batchId)).toBe(1);

    await watchdog(t);
    const batch = await batchOf(t, batchId);
    expect(batch.status).toBe("done");
    expect(batch.counts).toMatchObject({ podcastsProcessed: 3, episodesMatched: 6, sessions: 6, upNextEpisodes: 3 });
    expect(await scratchRows(t)).toEqual([]);
  });

  // claimMatches deleted the shows' queue rows before matching them, so a worker
  // that died mid-match lost those shows: a restarted run found nothing left to
  // match and finished without their history.
  test("a worker that dies mid-match loses no shows and doubles no history", async () => {
    const t = setup();
    const batchId = await parsedOnly(t);
    const worker = await workerOf(t, batchId);
    // One worker run fetches all three feeds, then the chain dies just after
    // claiming shows to match, and once more part way through matching one.
    await t.action(internal.importActions.processBatch, { batchId, worker });
    await killWorker(t, batchId);
    await t.mutation(internal.overcastImport.claimMatches, { batchId, count: 6 });
    const [row] = await t.run(async (ctx) => await ctx.db.query("importQueue").collect());
    await t.mutation(internal.overcastImport.matchPodcast, { batchId, rowId: row!._id });
    await drain(t);

    await watchdog(t);
    const batch = await batchOf(t, batchId);
    expect(batch.status).toBe("done");
    expect(batch.counts).toMatchObject({ podcastsProcessed: 3, episodesMatched: 6, ghostEpisodes: 2, sessions: 6, playedEpisodes: 5 });
    const db = await snapshot(t);
    expect(db.sessions).toHaveLength(6);
    expect(await t.query(api.queue.upNext, {})).toHaveLength(3);
  });

  test("an import that keeps dying gives up, says so and clears its scratch rows", async () => {
    const t = setup();
    const batchId = await parsedOnly(t);
    await killWorker(t, batchId);
    // Each check finds nothing done, and each restart dies before it gets anywhere.
    let checks = 0;
    while ((await batchOf(t, batchId)).status === "fetching" && checks < 10) {
      await clockOn(t, 6); // one CHECK each time: they come every 5 minutes
      await killWorker(t, batchId);
      checks++;
    }
    expect(checks).toBe(4); // three restarts, then it gives up
    const batch = await batchOf(t, batchId);
    expect(batch.status).toBe("failed");
    expect(batch.error).toMatch(/stopped/);
    expect(batch.finishedAt).toBeDefined();
    await drain(t);
    expect(await scratchRows(t)).toEqual([]);

    // A late run of a worker from before it gave up changes nothing.
    const worker = await workerOf(t, batchId);
    await t.action(internal.importActions.processBatch, { batchId, worker });
    await t.mutation(internal.overcastImport.finishBatch, { batchId });
    expect(await batchOf(t, batchId)).toMatchObject({ status: "failed" });
    expect(await t.query(api.queue.upNext, {})).toEqual([]);
  });

  test("reading a file that never finishes fails the import instead of leaving it reading", async () => {
    const t = setup();
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { opml: fixture("overcast-all-data.opml"), assumedSpeed: 1.5 });
    // The parse action is lost before it runs.
    await lose(t, "parse");
    await clockOn(t, 10);
    expect((await batchOf(t, batchId)).status).toBe("parsing");
    const before = (await batchOf(t, batchId)).updatedAt;
    await clockOn(t, 6);
    // From a Codex review: sync pages by updatedAt, so failing has to move it.
    expect((await batchOf(t, batchId)).updatedAt).toBeGreaterThan(before);
    expect(await batchOf(t, batchId)).toMatchObject({ status: "failed", error: expect.stringMatching(/stopped/) });
  });

  test("finishing twice seeds Up Next once", async () => {
    const t = setup();
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { opml: fixture("overcast-all-data.opml"), assumedSpeed: 1.5 });
    await drain(t);
    await t.mutation(internal.overcastImport.finishBatch, { batchId });
    const batch = await batchOf(t, batchId);
    expect(batch.counts.upNextEpisodes).toBe(3);
    expect(await t.query(api.queue.upNext, {})).toHaveLength(3);
  });

  // From a cross-lab review: a run that was only slow reported a failed fetch after
  // a newer run had claimed the same show again, and its failure stuck.
  test("a slow run's late fetch report can't overwrite the newer run's", async () => {
    const t = setup();
    const batchId = await parsedOnly(t);
    const worker = await workerOf(t, batchId);
    const first = await t.mutation(internal.overcastImport.claimFetches, { batchId, count: 1, worker });
    vi.setSystemTime(Date.now() + 4 * MIN); // its claim goes stale
    const second = await t.mutation(internal.overcastImport.claimFetches, { batchId, count: 6, worker });
    const { rowId } = second.rows.find((r) => r.rowId === first.rows[0]!.rowId)!;

    await t.mutation(internal.overcastImport.feedFetched, { batchId, rowId, claimedAt: first.rows[0]!.claimedAt, ok: false, error: "timeout" });
    expect(await t.run(async (ctx) => (await ctx.db.get(rowId))?.state.kind)).toBe("fetching");
    await t.mutation(internal.overcastImport.feedFetched, { batchId, rowId, claimedAt: second.rows.find((r) => r.rowId === rowId)!.claimedAt, ok: true });
    expect(await t.run(async (ctx) => (await ctx.db.get(rowId))?.state)).toMatchObject({ kind: "fetched", feedOk: true });
    expect((await batchOf(t, batchId)).failedFeeds ?? []).toEqual([]);
  });

  /** A show with `n` played episodes, all gone from its feed (so all ghosts). */
  function bigExport(n: number) {
    const eps = Array.from({ length: n }, (_, i) => {
      const day = new Date(Date.UTC(2024, 0, 1) + i * 86_400_000).toISOString();
      return `<outline type="podcast-episode" overcastId="${9000 + i}" pubDate="${day}" title="Big ${i}" url="https://big.example.com/${i}" enclosureUrl="https://cdn.example.com/big/${i}.mp3" userUpdatedDate="${day}" played="1" userDeleted="1" />`;
    }).join("\n");
    return `<?xml version="1.0"?><opml version="1.0"><body><outline text="feeds">
      <outline type="rss" overcastId="900" text="Big" title="Big" xmlUrl="https://feeds.example.com/techtalk.xml" subscribed="1">${eps}</outline>
      </outline></body></opml>`;
  }

  test("a show interrupted part way through matching is finished once, with no history twice", async () => {
    const t = setup();
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { opml: bigExport(150), assumedSpeed: 1.5 });
    await clockOn(t, 0);
    const worker = await workerOf(t, batchId);
    await t.action(internal.importActions.processBatch, { batchId, worker });
    await killWorker(t, batchId);
    const [row] = await t.mutation(internal.overcastImport.claimMatches, { batchId, count: 6 });
    // The first page of 100, then the run dies with 50 to go.
    expect(await t.mutation(internal.overcastImport.matchPodcast, { batchId, rowId: row!.rowId })).toBe(false);
    await drain(t);

    await watchdog(t);
    // And the slow run wakes up and tries the same show once more.
    expect(await t.mutation(internal.overcastImport.matchPodcast, { batchId, rowId: row!.rowId })).toBe(true);
    const batch = await batchOf(t, batchId);
    expect(batch.status).toBe("done");
    expect(batch.counts).toMatchObject({ podcastsProcessed: 1, episodes: 150, ghostEpisodes: 150, playedEpisodes: 150, sessions: 150 });
    expect(await t.run(async (ctx) => (await ctx.db.query("listeningSessions").collect()).length)).toBe(150);
  });

  // An import the old code broke: claimMatches had deleted a show's queue row, and
  // the run died before matching it. Its staged episodes were left with nothing to
  // match them, and a restart would have finished without them.
  test("a show the old code dropped from the queue is queued again and matched", async () => {
    const t = setup();
    const batchId = await parsedOnly(t);
    const worker = await workerOf(t, batchId);
    await t.action(internal.importActions.processBatch, { batchId, worker });
    await killWorker(t, batchId);
    await t.run(async (ctx) => {
      for (const row of await ctx.db.query("importQueue").collect()) await ctx.db.delete(row._id);
    });
    await drain(t);

    await watchdog(t);
    const batch = await batchOf(t, batchId);
    expect(batch.status).toBe("done");
    expect(batch.counts).toMatchObject({ podcastsProcessed: 3, playedEpisodes: 5, sessions: 6 });
    expect(await scratchRows(t)).toEqual([]);
    // Including the episode published since his export, which only the show's dates find.
    expect((await t.query(api.queue.upNext, {})).map((q) => q.row.episode.title)).toEqual([
      "TTW 2: Halfway",
      "TTW 5: Barely started",
      "TTW 6: Brand new",
    ]);
  });
});

describe("the uploaded file", () => {
  beforeEach(() => void vi.stubEnv("CONVEX_SITE_URL", "http://127.0.0.1:3451"));
  afterEach(() => void vi.unstubAllEnvs());

  /** Uploads a file as the app does: asks for a URL, then posts the file to it. */
  async function upload(t: T, text = fixture("overcast-all-data.opml")) {
    const url = await t.mutation(api.overcastImport.generateUploadUrl, {});
    const response = await t.raw.fetch(new URL(url).pathname, { method: "POST", headers: { "Content-Type": "text/xml" }, body: text });
    return ((await response.json()) as { storageId: Id<"_storage"> }).storageId;
  }
  const isStored = async (t: T, storageId: Id<"_storage">) => await t.run(async (ctx) => (await ctx.storage.get(storageId)) !== null);

  test("a failed import's upload is deleted, so nobody can import it later", async () => {
    const t = setup();
    const storageId = await upload(t, "not an opml file");
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 1 });
    await drain(t);
    expect((await t.query(api.overcastImport.getImport, { batchId }))?.status).toBe("failed");
    expect(await isStored(t, storageId)).toBe(false);
  });

  test("an upload from more than an hour ago isn't imported", async () => {
    const t = setup();
    const storageId = await upload(t);
    vi.setSystemTime(NOW + 61 * 60_000);
    await expect(t.mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 1 })).rejects.toThrow(/expired/);
  });

  test("someone else's upload isn't imported, however fresh, and stays theirs to import", async () => {
    const t = setup();
    const storageId = await upload(t);
    await expect(
      t.as("someone-else@example.com").mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 1 }),
    ).rejects.toThrow(/expired/);
    await t.mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 1 });
  });

  test("an upload and pasted text together are refused, so nobody's upload can be deleted unread", async () => {
    const t = setup();
    const storageId = await upload(t);
    await expect(
      t.as("someone-else@example.com").mutation(api.overcastImport.startOvercastImport, { storageId, opml: "x", assumedSpeed: 1 }),
    ).rejects.toThrow(/storageId or opml/);
    expect(await isStored(t, storageId)).toBe(true);
  });

  test("a fresh upload imports and is deleted afterwards", async () => {
    const t = setup();
    const storageId = await upload(t);
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 1 });
    await drain(t);
    expect((await t.query(api.overcastImport.getImport, { batchId }))?.status).toBe("done");
    expect(await isStored(t, storageId)).toBe(false);
  });

  test("pasted text is held as a file until it's read, not in a job's arguments, which can be read for a week", async () => {
    const t = setup();
    const files = async () => (await t.run((ctx) => ctx.db.system.query("_storage").collect())).length;
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { opml: fixture("overcast-all-data.opml"), assumedSpeed: 1 });
    const jobs = await t.run((ctx) => ctx.db.system.query("_scheduled_functions").collect());
    expect(jobs.some((job) => job.name.includes("importActions"))).toBe(true);
    expect(JSON.stringify(jobs)).not.toContain("<opml");
    expect(await files()).toBe(1);
    await drain(t);
    expect((await t.query(api.overcastImport.getImport, { batchId }))?.status).toBe("done");
    expect(await files()).toBe(0);
  });

  test("an upload is deleted once it's read, before the rest of the import", async () => {
    const t = setup();
    // More shows than fit in one page, so the parser pauses part way through staging them.
    const shows = Array.from({ length: 26 }, (_, i) => `<outline type="rss" title="Show ${i}" xmlUrl="https://feeds.example.com/${i}.xml" subscribed="1"/>`);
    const storageId = await upload(t, `<opml version="1.0"><body><outline text="feeds">${shows.join("")}</outline></body></opml>`);
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 1 });
    await vi.advanceTimersByTimeAsync(1);
    const progress = async () => (await t.query(api.overcastImport.getImport, { batchId }))!;
    for (let i = 0; i < 1000 && (await progress()).counts.podcasts === 0; i++);
    expect(await progress()).toMatchObject({ status: "parsing", counts: { podcasts: 25 } });
    expect(await isStored(t, storageId)).toBe(false);
    await drain(t);
  });
});
