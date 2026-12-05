import { v } from "convex/values";
import { importBatchView } from "./lib/validators";
import type { Doc, Id } from "./_generated/dataModel";
import { userQuery, type UserQueryCtx as QueryCtx } from "./lib/auth";
import { showCache } from "./lib/library";
import { podcastSummary } from "./lib/rows";
import { resolveGlobalSettings } from "./lib/settings";
import { globalSettingsDoc } from "./lib/settingsDb";
import {
  STREAK_MIN_SECONDS,
  type Streak,
  addDays,
  currentStreak,
  dayToUtcMs,
  listeningPersonality,
  localDay,
  longestStreak,
  type Period,
  periodRange,
  sessionMetrics,
  weekdayOf,
  zoneOffsetMinutes,
} from "./lib/statsMath";
import { vPodcastSummary } from "./lib/validators";

// Your stats screens (spec §2.9) and year in review. Reads the rollups kept by
// lib/rollups.ts; only "top episodes" for a bounded period reads raw sessions.
// All seconds are wall-clock unless named `content`.

const vPeriod = v.union(v.literal("week"), v.literal("month"), v.literal("year"), v.literal("all"));
const vStreak = v.object({ length: v.number(), startDay: v.optional(v.string()), endDay: v.optional(v.string()) });
const vTotals = v.object({
  wall: v.number(),
  content: v.number(),
  speedSaved: v.number(),
  smartSaved: v.number(),
  timeSaved: v.number(),
  estimatedWall: v.number(),
  sessions: v.number(),
  /** Content-weighted. Null if nothing was played. */
  averageSpeed: v.union(v.number(), v.null()),
});
const vCompletion = v.object({ started: v.number(), completed: v.number(), rate: v.union(v.number(), v.null()) });
const vTopShow = v.object({ podcast: vPodcastSummary, wall: v.number(), content: v.number(), sessions: v.number() });
const vTopEpisode = v.object({
  episodeId: v.id("episodes"),
  title: v.string(),
  artworkUrl: v.optional(v.string()),
  podcast: vPodcastSummary,
  wall: v.number(),
  sessions: v.number(),
  starred: v.boolean(),
});
const vSummary = v.object({
  period: vPeriod,
  startDay: v.string(),
  endDay: v.string(),
  totals: vTotals,
  completion: vCompletion,
  topShows: v.array(vTopShow),
  topEpisodes: v.array(vTopEpisode),
  longestStreak: vStreak,
  currentStreak: vStreak,
  /** 7 × 24 live wall seconds, Monday first: index = weekday * 24 + hour. */
  heatmap: v.array(v.number()),
  busiestDay: v.union(v.object({ day: v.string(), wall: v.number() }), v.null()),
  busiestMonth: v.union(v.object({ month: v.string(), wall: v.number() }), v.null()),
  /** Per-day wall seconds (week, month, year) for charts. */
  days: v.array(v.object({ day: v.string(), wall: v.number() })),
  /** Per-month wall seconds (year, all) for charts. */
  months: v.array(v.object({ month: v.string(), wall: v.number() })),
  includesEstimated: v.boolean(),
});

type Totalish = Pick<Doc<"statsDays">, "wall" | "content" | "speedSaved" | "smartSaved" | "rateContent" | "estimatedWall" | "sessions" | "episodesStarted" | "episodesCompleted">;

/** Totals and completion summed from a period's rollup rows (days or months). */
function totalsOf(rows: Totalish[]) {
  const t = { wall: 0, content: 0, speedSaved: 0, smartSaved: 0, rateContent: 0, estimatedWall: 0, sessions: 0, started: 0, completed: 0 };
  for (const r of rows) {
    t.wall += r.wall;
    t.content += r.content;
    t.speedSaved += r.speedSaved;
    t.smartSaved += r.smartSaved;
    t.rateContent += r.rateContent;
    t.estimatedWall += r.estimatedWall;
    t.sessions += r.sessions;
    t.started += r.episodesStarted;
    t.completed += r.episodesCompleted;
  }
  return {
    totals: {
      wall: t.wall,
      content: t.content,
      speedSaved: t.speedSaved,
      smartSaved: t.smartSaved,
      timeSaved: t.speedSaved + t.smartSaved,
      estimatedWall: t.estimatedWall,
      sessions: t.sessions,
      averageSpeed: t.content > 0 ? t.rateContent / t.content : null,
    },
    completion: { started: t.started, completed: t.completed, rate: t.started > 0 ? Math.min(1, t.completed / t.started) : null },
  };
}

async function daysIn(ctx: QueryCtx, startDay: string, endDay: string) {
  return await ctx.db
    .query("statsDays")
    .withIndex("by_user_day", (q) => q.eq("userId", ctx.userId).gte("day", startDay).lte("day", endDay))
    .collect();
}

async function monthsIn(ctx: QueryCtx, startDay: string, endDay: string) {
  return await ctx.db
    .query("statsMonths")
    .withIndex("by_user_month", (q) => q.eq("userId", ctx.userId).gte("month", startDay.slice(0, 7)).lte("month", endDay.slice(0, 7)))
    .collect();
}

/** Weeks and months total their days; years and all time total their months. */
const totalsFromDays = (period: Period) => period === "week" || period === "month";

async function todayFor(ctx: QueryCtx): Promise<string> {
  const tz = resolveGlobalSettings(await globalSettingsDoc(ctx)).timeZone;
  const now = Date.now();
  return localDay(now, zoneOffsetMinutes(tz, now));
}

/**
 * The `limit` shows with the most wall time, plus `listened`: how many shows had
 * any (over half a second) in the period, for year in review's "+ N other shows".
 */
/** A year's per-show rows: one per show heard, rather than one per show per month. */
async function showYearRows(ctx: QueryCtx, year: string) {
  const rows: Doc<"statsShowYears">[] = [];
  for await (const r of ctx.db
    .query("statsShowYears")
    .withIndex("by_user_year_podcast", (q) => q.eq("userId", ctx.userId).eq("year", year))) {
    rows.push(r);
  }
  return rows;
}

async function topShows(
  ctx: QueryCtx,
  period: Period,
  startDay: string,
  endDay: string,
  limit: number,
  rollupsReady: boolean,
  showYearsReady: boolean,
) {
  const show = showCache(ctx);
  if (period === "all" && rollupsReady) {
    const totals = await ctx.db
      .query("statsShowTotals")
      .withIndex("by_user_wall", (q) => q.eq("userId", ctx.userId))
      .order("desc")
      .take(limit * 2 + 10);
    const out = [];
    for (const r of totals) {
      if (r.wall <= 0.5 || out.length >= limit) break;
      const podcast = await show(r.podcastId);
      if (podcast) out.push({ podcast: podcastSummary(podcast), wall: r.wall, content: r.content, sessions: r.sessions });
    }
    return { top: out, listened: out.length };
  }
  const byShow = new Map<Id<"podcasts">, { wall: number; content: number; sessions: number }>();
  const rows =
    period === "year" && showYearsReady
      ? await showYearRows(ctx, startDay.slice(0, 4))
      : period === "week"
      ? await ctx.db
          .query("statsShowDays")
          .withIndex("by_user_day_podcast", (q) => q.eq("userId", ctx.userId).gte("day", startDay).lte("day", endDay))
          .collect()
      : await ctx.db
          .query("statsShowMonths")
          .withIndex("by_user_month_podcast", (q) =>
            q.eq("userId", ctx.userId).gte("month", startDay.slice(0, 7)).lte("month", endDay.slice(0, 7)),
          )
          .collect();
  for (const r of rows) {
    const acc = byShow.get(r.podcastId) ?? { wall: 0, content: 0, sessions: 0 };
    acc.wall += r.wall;
    acc.content += r.content;
    acc.sessions += r.sessions;
    byShow.set(r.podcastId, acc);
  }
  const ranked = [...byShow.entries()].filter(([, a]) => a.wall > 0.5).sort((a, b) => b[1].wall - a[1].wall);
  const out = [];
  for (const [podcastId, acc] of ranked) {
    if (out.length >= limit) break;
    const podcast = await show(podcastId);
    if (podcast) out.push({ podcast: podcastSummary(podcast), ...acc });
  }
  return { top: out, listened: ranked.length };
}

const MAX_SESSIONS_READ = 8000;

async function sessionsInRange(ctx: QueryCtx, startDay: string, endDay: string) {
  const pad = 14 * 3600_000;
  const sessions = await ctx.db
    .query("listeningSessions")
    .withIndex("by_user_startedAt", (q) =>
      q.eq("userId", ctx.userId).gte("startedAt", dayToUtcMs(startDay) - pad).lt("startedAt", dayToUtcMs(addDays(endDay, 1)) + pad),
    )
    .take(MAX_SESSIONS_READ);
  return sessions.filter((s) => {
    const d = localDay(s.startedAt, s.utcOffsetMinutes);
    return d >= startDay && d <= endDay;
  });
}

async function topEpisodes(ctx: QueryCtx, period: Period, startDay: string, endDay: string, limit: number, rollupsReady: boolean) {
  // Rank first, then look things up only for episodes that can still make the
  // list. A year can have thousands of episodes, and reading each one's state
  // put the playing episode's row (patched every few seconds) in every Stats
  // subscription's read set.
  //
  // Walking down by wall time, once `limit` rows are kept with the lowest at
  // wall W, a later episode can only overtake a kept row through the star
  // tie-break below: it must be starred and less than 60 s under W. So past
  // that point only starred episodes get looked up, and the walk stops at the
  // first one 60 s or more under W. The sort is stable, so equal walls keep
  // the order they had before, and the final sort sees the same ties.
  const rows: {
    episodeId: Id<"episodes">;
    title: string;
    artworkUrl: string | undefined;
    podcast: ReturnType<typeof podcastSummary>;
    wall: number;
    sessions: number;
    starred: boolean;
  }[] = [];
  const show = showCache(ctx);
  // Cap how many near-tied candidates past `limit` we inspect for the star tie-break so huge
  // equal-duration tie groups (e.g. estimated Overcast imports) stay well inside Convex's read budget.
  const MAX_TIE_CANDIDATES = 200;
  let inspectedPastCutoff = 0;
  const consider = async (r: { episodeId: Id<"episodes">; wall: number; sessions: number }) => {
    if (r.wall <= 0.5) return false;
    const cutoff = rows[limit - 1];
    if (cutoff && cutoff.wall - r.wall >= 60) return false;
    if (cutoff && ++inspectedPastCutoff > MAX_TIE_CANDIDATES) return false;
    const state = await ctx.db
      .query("episodeStates")
      .withIndex("by_user_episode", (q) => q.eq("userId", ctx.userId).eq("episodeId", r.episodeId))
      .unique();
    if (cutoff && !state?.starred) return true;
    const episode = await ctx.db.get("episodes", r.episodeId);
    const podcast = episode && (await show(episode.podcastId));
    if (!episode || !podcast) return true;
    rows.push({
      episodeId: episode._id,
      title: episode.title,
      artworkUrl: episode.artworkUrl ?? podcast.artworkUrl,
      podcast: podcastSummary(podcast),
      wall: r.wall,
      sessions: r.sessions,
      starred: state?.starred ?? false,
    });
    return true;
  };

  if (period === "all") {
    for await (const t of ctx.db
      .query("episodeTotals")
      .withIndex("by_user_wall", (q) => q.eq("userId", ctx.userId))
      .order("desc")) {
      if (!(await consider(t))) break;
    }
  } else if (period === "year" && rollupsReady) {
    const year = startDay.slice(0, 4);
    for await (const t of ctx.db
      .query("statsEpisodeYears")
      .withIndex("by_user_year_wall", (q) => q.eq("userId", ctx.userId).eq("year", year))
      .order("desc")) {
      if (!(await consider(t))) break;
    }
  } else {
    const byEpisode = new Map<Id<"episodes">, { wall: number; sessions: number }>();
    for (const s of await sessionsInRange(ctx, startDay, endDay)) {
      const acc = byEpisode.get(s.episodeId) ?? { wall: 0, sessions: 0 };
      acc.wall += sessionMetrics(s).wall;
      acc.sessions += 1;
      byEpisode.set(s.episodeId, acc);
    }
    const ranked = [...byEpisode.entries()]
      .map(([episodeId, a]) => ({ episodeId, ...a }))
      .sort((a, b) => b.wall - a.wall);
    for (const r of ranked) {
      if (!(await consider(r))) break;
    }
  }
  // Wall time first; stars break near-ties (within a minute).
  rows.sort((a, b) => (Math.abs(b.wall - a.wall) < 60 ? Number(b.starred) - Number(a.starred) : 0) || b.wall - a.wall);
  return rows.slice(0, limit);
}

/** Walks backwards from `today`, stopping as soon as the streak breaks instead of reading 400 days. */
async function currentStreakFrom(ctx: QueryCtx, today: string) {
  const yesterday = addDays(today, -1);
  const recent: { day: string; wall: number }[] = [];
  let needDay: string | null = null;
  for await (const d of ctx.db
    .query("statsDays")
    .withIndex("by_user_day", (q) => q.eq("userId", ctx.userId).lte("day", today))
    .order("desc")) {
    if (d.day === today) {
      if (d.wall >= STREAK_MIN_SECONDS) {
        recent.push(d);
        needDay = yesterday;
      }
      continue;
    }
    if (needDay === null) {
      if (d.day !== yesterday || d.wall < STREAK_MIN_SECONDS) break;
      recent.push(d);
      needDay = addDays(yesterday, -1);
      continue;
    }
    if (d.day !== needDay || d.wall < STREAK_MIN_SECONDS) break;
    recent.push(d);
    needDay = addDays(needDay, -1);
    if (recent.length >= 400) break;
  }
  return currentStreak(recent, today);
}

export async function computeSummary(ctx: QueryCtx, period: Period, anchorDay: string | undefined, limit = 10) {
  const today = await todayFor(ctx);
  const { startDay, endDay } = periodRange(period, anchorDay ?? today);
  const allTime = await ctx.db
    .query("statsAllTime")
    .withIndex("by_user", (q) => q.eq("userId", ctx.userId))
    .unique();
  const rollupsReady = allTime?.rollupsReady === true;

  const useAllTimeFastPath = period === "all" && rollupsReady;
  const days = useAllTimeFastPath ? [] : await daysIn(ctx, startDay, endDay);
  const months = totalsFromDays(period) ? [] : await monthsIn(ctx, startDay, endDay);
  const { totals, completion } = totalsOf(totalsFromDays(period) ? days : months);

  let heatmap = new Array<number>(7 * 24).fill(0);
  if (totalsFromDays(period)) {
    for (const d of days) {
      const wd = weekdayOf(d.day);
      d.liveHours.forEach((secs, h) => (heatmap[wd * 24 + h]! += secs));
    }
  } else {
    for (const m of months) heatmap = heatmap.map((x, i) => x + (m.heatmap[i] ?? 0));
  }

  const shows = await topShows(ctx, period, startDay, endDay, limit, rollupsReady, allTime?.showYearsReady === true);
  let busiestDay: { day: string; wall: number } | null;
  let longest: Streak;
  if (useAllTimeFastPath) {
    busiestDay = null;
    for await (const d of ctx.db
      .query("statsDays")
      .withIndex("by_user_wall", (q) => q.eq("userId", ctx.userId))
      .order("desc")) {
      if (d.wall <= 0) break;
      if (!busiestDay) busiestDay = { day: d.day, wall: d.wall };
      else if (d.wall === busiestDay.wall) {
        if (d.day < busiestDay.day) busiestDay = { day: d.day, wall: d.wall };
      } else break;
    }
    longest =
      allTime.longestStreakLength > 0
        ? {
            length: allTime.longestStreakLength,
            startDay: allTime.longestStreakStartDay,
            endDay: allTime.longestStreakEndDay,
          }
        : { length: 0 };
  } else {
    busiestDay = days.reduce<{ day: string; wall: number } | null>(
      (best, d) => (d.wall > (best?.wall ?? 0) ? { day: d.day, wall: d.wall } : best),
      null,
    );
    longest = longestStreak(days);
  }
  const busiestMonth =
    period === "year" || period === "all"
      ? months.reduce<{ month: string; wall: number } | null>(
          (best, m) => (m.wall > (best?.wall ?? 0) ? { month: m.month, wall: m.wall } : best),
          null,
        )
      : null;

  let current: Streak;
  if (!useAllTimeFastPath && startDay <= today && endDay >= today) {
    const inRange = currentStreak(days, today);
    const touchesStart = inRange.startDay === startDay || (inRange.length === 0 && startDay === today);
    current = touchesStart ? await currentStreakFrom(ctx, today) : inRange;
  } else {
    current = await currentStreakFrom(ctx, today);
  }

  return {
    period,
    startDay,
    endDay,
    totals,
    completion,
    topShows: shows.top,
    /** Not in `vSummary`: only year in review uses it, and `summary` drops it. */
    showsListened: shows.listened,
    topEpisodes: await topEpisodes(ctx, period, startDay, endDay, limit, rollupsReady),
    longestStreak: longest,
    currentStreak: current,
    heatmap,
    busiestDay,
    busiestMonth,
    days: period === "all" ? [] : days.map((d) => ({ day: d.day, wall: d.wall })),
    months: period === "year" || period === "all" ? months.map((m) => ({ month: m.month, wall: m.wall })) : [],
    includesEstimated: totals.estimatedWall > 0,
  };
}

export async function computeTotals(ctx: QueryCtx, period: Period, anchorDay: string | undefined) {
  const { startDay, endDay } = periodRange(period, anchorDay ?? (await todayFor(ctx)));
  return totalsOf(totalsFromDays(period) ? await daysIn(ctx, startDay, endDay) : await monthsIn(ctx, startDay, endDay));
}

/**
 * Stats for a calendar period containing `anchorDay` (local YYYY-MM-DD,
 * default today in the global time zone). Weeks start on Monday.
 */
export const summary = userQuery({
  args: { period: vPeriod, anchorDay: v.optional(v.string()) },
  returns: vSummary,
  handler: async (ctx, { period, anchorDay }) => {
    const { showsListened: _, ...summary } = await computeSummary(ctx, period, anchorDay);
    return summary;
  },
});

/**
 * Just the totals and completion for a period, from the day or month rollups
 * alone. For the website's stat cards: unlike `summary`, it never reads
 * sessions, episodes or episode state, so the app saving its position every
 * few seconds doesn't re-run it.
 */
export const totals = userQuery({
  args: { period: vPeriod, anchorDay: v.optional(v.string()) },
  returns: v.object({ totals: vTotals, completion: vCompletion }),
  handler: async (ctx, { period, anchorDay }) => await computeTotals(ctx, period, anchorDay),
});

/** Years with any listening, newest first. One short walk per year rather than every month row. */
async function yearsWithListening(ctx: QueryCtx): Promise<number[]> {
  const years: number[] = [];
  let from = "";
  for (;;) {
    let found: number | null = null;
    for await (const m of ctx.db
      .query("statsMonths")
      .withIndex("by_user_month", (q) => q.eq("userId", ctx.userId).gte("month", from))) {
      if (m.wall > 0) {
        found = Number(m.month.slice(0, 4));
        break;
      }
    }
    if (found === null) break;
    years.push(found);
    from = `${found + 1}-01`;
  }
  return years.reverse();
}

/**
 * Just what the app's Stats screen shows, for the year containing `anchorDay`.
 * The app used to subscribe to `summary` for the year and for all time, which
 * read every day of the year and every month ever, and both re-ran on each
 * playback save while Stats was open.
 */
export async function computeScreen(ctx: QueryCtx, anchorDay: string | undefined) {
  const today = await todayFor(ctx);
  const { startDay, endDay } = periodRange("year", anchorDay ?? today);
  const allTime = await ctx.db
    .query("statsAllTime")
    .withIndex("by_user", (q) => q.eq("userId", ctx.userId))
    .unique();
  const rollupsReady = allTime?.rollupsReady === true;

  const months = await monthsIn(ctx, startDay, endDay);
  const { totals, completion } = totalsOf(months);
  let heatmap = new Array<number>(7 * 24).fill(0);
  for (const m of months) heatmap = heatmap.map((x, i) => x + (m.heatmap[i] ?? 0));

  const lastDay = endDay < today ? endDay : today;
  const recent = await ctx.db
    .query("statsDays")
    .withIndex("by_user_day", (q) => q.eq("userId", ctx.userId).gte("day", startDay).lte("day", lastDay))
    .order("desc")
    .take(10);

  let longest: Streak;
  if (rollupsReady) {
    longest =
      allTime.longestStreakLength > 0
        ? { length: allTime.longestStreakLength, startDay: allTime.longestStreakStartDay, endDay: allTime.longestStreakEndDay }
        : { length: 0 };
  } else {
    const all: { day: string; wall: number }[] = [];
    for await (const d of ctx.db.query("statsDays").withIndex("by_user_day", (q) => q.eq("userId", ctx.userId))) {
      all.push({ day: d.day, wall: d.wall });
    }
    longest = longestStreak(all);
  }

  return {
    startDay,
    endDay,
    totals,
    completion,
    topShows: (await topShows(ctx, "year", startDay, endDay, 10, rollupsReady, allTime?.showYearsReady === true)).top,
    heatmap,
    recentDays: recent.reverse().map((d) => ({ day: d.day, wall: d.wall })),
    currentStreak: await currentStreakFrom(ctx, today),
    longestStreak: longest,
    years: await yearsWithListening(ctx),
    includesEstimated: totals.estimatedWall > 0,
  };
}

export const screen = userQuery({
  args: { anchorDay: v.optional(v.string()) },
  returns: v.object({
    startDay: v.string(),
    endDay: v.string(),
    totals: vTotals,
    completion: vCompletion,
    topShows: v.array(vTopShow),
    heatmap: v.array(v.number()),
    /** The last 10 days with a rollup row in the year, up to today, oldest first. */
    recentDays: v.array(v.object({ day: v.string(), wall: v.number() })),
    currentStreak: vStreak,
    /** All time, not just this year. */
    longestStreak: vStreak,
    /** Years with any listening, newest first. */
    years: v.array(v.number()),
    includesEstimated: v.boolean(),
  }),
  handler: async (ctx, { anchorDay }) => await computeScreen(ctx, anchorDay),
});

/** One show's all-time and per-month listening. */
export const forPodcast = userQuery({
  args: { podcastId: v.id("podcasts") },
  returns: v.object({
    wall: v.number(),
    content: v.number(),
    timeSaved: v.number(),
    sessions: v.number(),
    months: v.array(v.object({ month: v.string(), wall: v.number() })),
  }),
  handler: async (ctx, { podcastId }) => {
    const months = await ctx.db
      .query("statsShowMonths")
      .withIndex("by_user_podcast_month", (q) => q.eq("userId", ctx.userId).eq("podcastId", podcastId))
      .collect();
    return {
      wall: months.reduce((a, m) => a + m.wall, 0),
      content: months.reduce((a, m) => a + m.content, 0),
      timeSaved: months.reduce((a, m) => a + m.speedSaved + m.smartSaved, 0),
      sessions: months.reduce((a, m) => a + m.sessions, 0),
      months: months.map((m) => ({ month: m.month, wall: m.wall })),
    };
  },
});

const vEpisodeRef = v.object({
  episodeId: v.id("episodes"),
  title: v.string(),
  podcast: vPodcastSummary,
  at: v.number(),
});

/**
 * Everything the year-in-review cards need. Private shows are left out of the
 * show lists unless `includePrivate` is true.
 */
export const yearInReview = userQuery({
  args: { year: v.number(), includePrivate: v.optional(v.boolean()) },
  returns: v.object({
    year: v.number(),
    /** 1 December of that year (local), when the app should start offering it. */
    availableFrom: v.string(),
    totals: vTotals,
    episodesCompleted: v.number(),
    topShows: v.array(vTopShow),
    /**
     * Shows listened to that year that aren't in `topShows` (private ones it
     * leaves out count here), for the receipt's "+ N other shows". Added after
     * 1.0.3; older apps ignore it.
     */
    otherShowCount: v.number(),
    topEpisode: v.union(vTopEpisode, v.null()),
    longestStreak: vStreak,
    biggestDay: v.union(v.object({ day: v.string(), wall: v.number() }), v.null()),
    busiestMonth: v.union(v.object({ month: v.string(), wall: v.number() }), v.null()),
    personality: v.union(v.object({ key: v.string(), label: v.string(), percent: v.number() }), v.null()),
    firstEpisode: v.union(vEpisodeRef, v.null()),
    lastEpisode: v.union(vEpisodeRef, v.null()),
    newShows: v.array(vPodcastSummary),
    heatmap: v.array(v.number()),
    months: v.array(v.object({ month: v.string(), wall: v.number() })),
    includesEstimated: v.boolean(),
    /** When the most recent import finished, for "includes estimated history before …". */
    estimatedBefore: v.union(v.number(), v.null()),
    /** The account's name (Apple only sends it on first sign-in, so it can be missing). Added after 1.0.3. */
    listenerName: v.union(v.string(), v.null()),
  }),
  handler: async (ctx, { year, includePrivate }) => {
    const anchor = `${year}-06-01`;
    const s = await computeSummary(ctx, "year", anchor, 30);
    const keep = (p: { isPrivate: boolean }) => includePrivate || !p.isPrivate;

    const yearSessions = await sessionsInRange(ctx, s.startDay, s.endDay);
    const show = showCache(ctx);
    const ref = async (sess: Doc<"listeningSessions"> | undefined) => {
      if (!sess) return null;
      const episode = await ctx.db.get("episodes", sess.episodeId);
      const podcast = episode && (await show(episode.podcastId));
      if (!episode || !podcast) return null;
      return { episodeId: episode._id, title: episode.title, podcast: podcastSummary(podcast), at: sess.startedAt };
    };
    const firstVisible = async (list: Doc<"listeningSessions">[]) => {
      for (const sess of list) {
        const p = await show(sess.podcastId);
        if (p && keep(p)) return sess;
      }
      return undefined;
    };

    const start = dayToUtcMs(s.startDay) - 14 * 3600_000;
    const end = dayToUtcMs(addDays(s.endDay, 1)) + 14 * 3600_000;
    const addedSubs = await ctx.db
      .query("subscriptions")
      .withIndex("by_user_subscribedAt", (q) => q.eq("userId", ctx.userId).gte("subscribedAt", start).lt("subscribedAt", end))
      .collect();
    const added = [];
    for (const sub of addedSubs) {
      const p = await show(sub.podcastId);
      if (p) added.push(p);
    }
    const lastImport = await ctx.db
      .query("importBatches")
      .withIndex("by_user_startedAt", (q) => q.eq("userId", ctx.userId))
      .order("desc")
      .first();

    const top = s.topShows.filter((t) => keep(t.podcast)).slice(0, 5);
    const user = await ctx.db.get("users", ctx.userId);

    return {
      year,
      availableFrom: `${year}-12-01`,
      totals: s.totals,
      episodesCompleted: s.completion.completed,
      topShows: top,
      otherShowCount: Math.max(0, s.showsListened - top.length),
      topEpisode: s.topEpisodes.find((e) => keep(e.podcast)) ?? null,
      longestStreak: s.longestStreak,
      biggestDay: s.busiestDay,
      busiestMonth: s.busiestMonth,
      personality: listeningPersonality(s.heatmap),
      firstEpisode: await ref(await firstVisible(yearSessions)),
      lastEpisode: await ref(await firstVisible([...yearSessions].reverse())),
      newShows: added.filter((p) => keep(p)).map(podcastSummary),
      heatmap: s.heatmap,
      months: s.months,
      includesEstimated: s.includesEstimated,
      estimatedBefore: s.includesEstimated ? (lastImport ? (importBatchView(lastImport).finishedAt ?? lastImport.startedAt) : null) : null,
      listenerName: user?.name ?? null,
    };
  },
});
