import fc from "fast-check";
import { afterEach, beforeEach, describe, expect, test, vi } from "vitest";
import { api } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { CLIENT_CLOCK_SLACK_MS } from "../convex/lib/state";
import { setup, type T } from "./helpers";
import { seedShow } from "./seed";

// Several devices on one account, each with its own clock and its own outbox, editing the same
// episodes while their changes reach the server late, out of step with each other, and sometimes
// twice. Whatever the timing, the server must end up where "the newest change wins" says
// (docs/api.md, "Offline and outbox contract"), worked out here by a small model of that rule.
//
// A failure prints the run as a story (which device did what, by its own clock, and when it
// arrived) plus the seed to replay it: SYNC_SIM_SEED=<seed> npx vitest run tests/syncSim.test.ts.
// SYNC_SIM_RUNS sets how many runs (the nightly can afford many more than `npm test`).

const START = Date.UTC(2026, 0, 10, 9);
const SEC = 1000;
const MIN = 60 * SEC;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
const EPISODES = 3;

// How far each device's clock is off. A year fast is a clock set by hand or booted without network time.
const CLOCKS = [0, 0, 20 * SEC, -45 * SEC, -10 * MIN, 365 * DAY] as const;
const DEVICES = ["phone", "ipad", "mac"] as const;

type Op =
  | { kind: "played" | "starred" | "archived"; ep: number; value: boolean }
  | { kind: "position"; ep: number; value: number }
  | { kind: "add"; ep: number; position: "top" | "next" | "bottom" }
  | { kind: "playNow" | "remove"; ep: number }
  | { kind: "move"; ep: number; after: number | null }
  | { kind: "speed"; value: number }
  | { kind: "order"; value: "manual" | "newestFirst" | "oldestFirst" };

/** One user action on one device: `gap` after the previous action (on any device), `delay` before its outbox sends it. */
type Action = { device: number; op: Op; gap: number; delay: number; resend: number | null };
type Run = { clocks: number[]; actions: Action[] };

const ep = fc.integer({ min: 0, max: EPISODES - 1 });
const opArb: fc.Arbitrary<Op> = fc.oneof(
  fc.record({ kind: fc.constantFrom("played" as const, "starred" as const, "archived" as const), ep, value: fc.boolean() }),
  fc.record({ kind: fc.constant("position" as const), ep, value: fc.integer({ min: 0, max: 3600 }) }),
  fc.record({ kind: fc.constant("add" as const), ep, position: fc.constantFrom("top" as const, "next" as const, "bottom" as const) }),
  fc.record({ kind: fc.constantFrom("playNow" as const, "remove" as const), ep }),
  fc.record({ kind: fc.constant("move" as const), ep, after: fc.option(ep, { nil: null }) }),
  fc.record({ kind: fc.constant("speed" as const), value: fc.constantFrom(1, 1.5, 2) }),
  fc.record({ kind: fc.constant("order" as const), value: fc.constantFrom("manual" as const, "newestFirst" as const, "oldestFirst" as const) }),
);
// Most changes send at once; some wait out a tunnel, a flight or a phone left in a drawer.
const delayArb = fc.oneof(
  { arbitrary: fc.constant(0), weight: 5 },
  { arbitrary: fc.integer({ min: 1, max: 30 }).map((s) => s * SEC), weight: 2 },
  { arbitrary: fc.integer({ min: 1, max: 48 }).map((h) => h * HOUR), weight: 1 },
);
const actionArb: fc.Arbitrary<Action> = fc.record({
  device: fc.integer({ min: 0, max: DEVICES.length - 1 }),
  op: opArb,
  gap: fc.oneof(fc.integer({ min: 0, max: 5 }).map((s) => s * SEC), fc.integer({ min: 1, max: 120 }).map((m) => m * MIN)),
  delay: delayArb,
  // The reply was lost, so the outbox sends the same change again this long after it first arrived.
  resend: fc.option(fc.integer({ min: 0, max: 600 }).map((s) => s * SEC), { freq: 6 }),
});
const runArb: fc.Arbitrary<Run> = fc.record({
  clocks: fc.array(fc.constantFrom(...CLOCKS), { minLength: DEVICES.length, maxLength: DEVICES.length }),
  actions: fc.array(actionArb, { minLength: 1, maxLength: 24 }),
});

type Delivery = { action: Action; index: number; at: number; arrives: number; resent: boolean };

/** When each change reaches the server. A device's outbox sends in order, one change at a time. */
function schedule(run: Run): Delivery[] {
  const out: Delivery[] = [];
  const outboxFree = run.clocks.map(() => 0);
  let now = START;
  run.actions.forEach((action, index) => {
    now += action.gap;
    const at = now + run.clocks[action.device]!;
    // Half a second off the whole seconds every stamp is on, so a stamp the server clamps (to its
    // time plus a minute) never ties with a device's own: convex-test's clock runs a millisecond
    // ahead inside a function, which would flip which side of a tie it lands.
    const arrives = Math.max(now + action.delay + 500, outboxFree[action.device]!);
    out.push({ action, index, at, arrives, resent: false });
    let last = arrives;
    if (action.resend !== null) {
      last = arrives + action.resend;
      out.push({ action, index, at, arrives: last, resent: true });
    }
    outboxFree[action.device] = last;
  });
  // Stable: same-millisecond arrivals keep the order they were made in.
  return out.sort((a, b) => a.arrives - b.arrives || a.index - b.index || Number(a.resent) - Number(b.resent));
}

// --- The model: what "the newest change wins" says the server should hold. -----------------------

type Reg<V> = { value: V; at: number };
type ModelEpisode = { played: Reg<boolean>; starred: Reg<boolean>; archived: Reg<boolean>; position: Reg<number>; queued: Reg<boolean> };
type Model = { eps: ModelEpisode[]; speed: Reg<number>; order: Reg<string> };

const reg = <V>(value: V): Reg<V> => ({ value, at: 0 });
// Equal times: the later arrival wins.
const write = <V>(r: Reg<V>, value: V, at: number) => {
  if (at < r.at) return false;
  r.value = value;
  r.at = at;
  return true;
};

function newModel(): Model {
  return {
    eps: Array.from({ length: EPISODES }, () => ({
      played: reg(false),
      starred: reg(false),
      archived: reg(false),
      position: reg(0),
      queued: reg(false),
    })),
    speed: reg(1),
    order: reg("manual"),
  };
}

/**
 * Up Next membership is one newest-wins register per episode: adding (or playing) puts it in,
 * removing or finishing it takes it out. A move changes the order, not membership: it can't bring
 * back an episode that's gone. (The app clears Up Next by removing what's on screen, one by one, so
 * `queue:clear` isn't simulated.)
 */
function applyToModel(m: Model, op: Op, at: number) {
  switch (op.kind) {
    case "played": {
      // Finishing takes it out of Up Next. When the played mark changes, that always moves Up
      // Next's clock on (a tombstone, even if it wasn't queued); a repeat or a stale finish only
      // touches an episode that's still queued. (So an add made between two finishes can still
      // win if it arrives late: a known gap, since moving the tombstone there would also move
      // the "a playing episode was removed" time hasNewerPin reads.)
      const e = m.eps[op.ep]!;
      const changes = at >= e.played.at && e.played.value !== op.value;
      write(e.played, op.value, at);
      if (op.value && (changes || e.queued.value)) write(e.queued, false, at);
      return;
    }
    case "starred":
    case "archived":
      write(m.eps[op.ep]![op.kind], op.value, at);
      return;
    case "position":
      write(m.eps[op.ep]!.position, op.value, at);
      return;
    case "add":
    case "playNow":
      write(m.eps[op.ep]!.queued, true, at);
      return;
    case "remove":
      write(m.eps[op.ep]!.queued, false, at);
      return;
    case "move": {
      // Only a move that lands somewhere counts: after the top, or after an episode still queued.
      const q = m.eps[op.ep]!.queued;
      const lands = op.after === null || (op.after !== op.ep && m.eps[op.after]!.queued.value);
      if (lands && q.value && at >= q.at) q.at = at;
      return;
    }
    case "speed":
      write(m.speed, op.value, at);
      return;
    case "order":
      write(m.order, op.value, at);
      return;
  }
}

// --- The real backend. -----------------------------------------------------------------------------

async function send(t: T, ids: Id<"episodes">[], device: string, op: Op, at: number) {
  switch (op.kind) {
    case "played":
      return await t.mutation(api.episodes.setPlayedState, { episodeId: ids[op.ep]!, played: op.value, at });
    case "starred":
      return await t.mutation(api.episodes.setStarredState, { episodeId: ids[op.ep]!, starred: op.value, at });
    case "archived":
      return await t.mutation(api.episodes.setArchivedState, { episodeId: ids[op.ep]!, archived: op.value, at });
    case "position":
      return await t.mutation(api.episodes.updatePosition, { episodeId: ids[op.ep]!, position: op.value, positionUpdatedAt: at, deviceId: device });
    case "add":
      return await t.mutation(api.queue.add, { episodeId: ids[op.ep]!, position: op.position, at });
    case "playNow":
      return await t.mutation(api.queue.playNow, { episodeId: ids[op.ep]!, at });
    case "remove":
      return await t.mutation(api.queue.remove, { episodeId: ids[op.ep]!, at });
    case "move":
      return await t.mutation(api.queue.move, { episodeId: ids[op.ep]!, afterEpisodeId: op.after === null ? null : ids[op.after]!, at });
    case "speed":
      return await t.mutation(api.settings.updateGlobal, { patch: { playbackSpeed: op.value }, at });
    case "order":
      return await t.mutation(api.settings.updateGlobal, { patch: { queueOrder: op.value }, at });
  }
}

async function serverState(t: T, ids: Id<"episodes">[]) {
  const userId = await t.userId();
  return await t.run(async (ctx) => {
    const states = await ctx.db.query("episodeStates").collect();
    const queue = await ctx.db.query("queueItems").collect();
    const days = await ctx.db.query("statsDays").collect();
    const global = await ctx.db.query("globalSettings").first();
    return {
      eps: ids.map((id) => {
        const s = states.find((x) => x.episodeId === id && x.userId === userId);
        return {
          played: s?.played ?? false,
          starred: s?.starred ?? false,
          archived: s?.archived ?? false,
          position: s?.position ?? 0,
          queued: queue.some((q) => q.episodeId === id),
        };
      }),
      pinned: queue.filter((q) => q.pinned).length,
      completedInStats: days.reduce((n, d) => n + d.episodesCompleted, 0),
      completedEpisodes: states.filter((s) => s.played && s.countedCompletion !== false).length,
      speed: global?.playbackSpeed ?? 1,
      order: global?.queueOrder ?? "manual",
      pinnedId: queue.find((q) => q.pinned)?.episodeId,
    };
  });
}

// --- Reading a failure. --------------------------------------------------------------------------

const clock = (ms: number) => {
  const d = ms - START;
  const sign = d < 0 ? "-" : "";
  const a = Math.abs(d);
  if (a >= 30 * DAY) return `${sign}${Math.round(a / DAY)}d`;
  const h = Math.floor(a / HOUR);
  const m = Math.floor((a % HOUR) / MIN);
  const s = Math.floor((a % MIN) / SEC);
  return `${sign}${h}:${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`;
};
const describeOp = (op: Op) => {
  const e = "ep" in op ? ` ep${op.ep}` : "";
  switch (op.kind) {
    case "played":
    case "starred":
    case "archived":
      return `${op.value ? "" : "un"}${op.kind}${e}`;
    case "position":
      return `position${e} = ${op.value}s`;
    case "add":
      return `add${e} at ${op.position}`;
    case "move":
      return `move${e} after ${op.after === null ? "the top" : `ep${op.after}`}`;
    case "speed":
      return `speed ${op.value}x`;
    case "order":
      return `Up Next order ${op.value}`;
    default:
      return `${op.kind}${e}`;
  }
};
const story = (run: Run, deliveries: Delivery[]) =>
  [
    `clocks: ${DEVICES.map((d, i) => `${d} ${clock(START + run.clocks[i]!)}`).join(", ")}`,
    ...deliveries.map(
      (d) =>
        `  arrives ${clock(d.arrives)}: ${DEVICES[d.action.device]} ${describeOp(d.action.op)}, stamped ${clock(d.at)}${d.resent ? " (sent again)" : ""}`,
    ),
  ].join("\n");

// --- The property. -------------------------------------------------------------------------------

async function simulate(run: Run) {
  // Back to the start before seeding: the backend's clock never runs backwards past its last commit.
  vi.setSystemTime(START);
  const t = setup();
  const { episodeIds: ids } = await seedShow(t, EPISODES);
  const model = newModel();
  const deliveries = schedule(run);
  for (const d of deliveries) {
    vi.setSystemTime(d.arrives);
    // The server clamps a stamp from a clock that runs fast (lib/state.ts); so does the model.
    const at = Math.min(d.at, d.arrives + CLIENT_CLOCK_SLACK_MS);
    await send(t, ids, DEVICES[d.action.device]!, d.action.op, d.at);
    applyToModel(model, d.action.op, at);
  }
  const server = await serverState(t, ids);
  const expected = model.eps.map((e) => ({
    played: e.played.value,
    starred: e.starred.value,
    archived: e.archived.value,
    position: e.position.value,
    queued: e.queued.value,
  }));
  const where = story(run, deliveries);
  expect(server.eps, `episodes differ from newest-wins\n${where}`).toEqual(expected);
  expect(server.speed, `speed differs from newest-wins\n${where}`).toBe(model.speed.value);
  expect(server.order, `Up Next order differs from newest-wins\n${where}`).toBe(model.order.value);
  expect(server.pinned, `more than one episode pinned as playing\n${where}`).toBeLessThanOrEqual(1);
  // In Auto order the episode pinned as playing is the one every device shows at the top
  // (docs/api.md, queue:upNext). Manual order is the stored order, pins aside.
  if (server.pinnedId && server.order !== "manual") {
    const upNext = await t.query(api.queue.upNext, {});
    expect(upNext[0]?.item.episodeId, `the playing episode isn't at the top of Up Next\n${where}`).toBe(server.pinnedId);
  }
  expect(server.completedInStats, `Stats' finished count doesn't match the played episodes\n${where}`).toBe(server.completedEpisodes);
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(START);
});
afterEach(() => vi.useRealTimers());

describe("devices editing at once", () => {
  test("end where the newest change wins, whatever the timing", async () => {
    const seed = process.env.SYNC_SIM_SEED ? Number(process.env.SYNC_SIM_SEED) : undefined;
    const path = process.env.SYNC_SIM_PATH;
    await fc.assert(fc.asyncProperty(runArb, simulate), {
      numRuns: Number(process.env.SYNC_SIM_RUNS ?? 150),
      ...(seed !== undefined ? { seed } : {}),
      ...(path ? { path } : {}),
    });
  }, 300_000);
});

// Runs the property found, kept as stories so each stays fixed.
describe("stories it found", () => {
  const story = (actions: [device: number, op: Op, gap: number, delay: number][]) =>
    simulate({ clocks: [0, 0, 0], actions: actions.map(([device, op, gap, delay]) => ({ device, op, gap, delay, resend: null })) });

  test("an episode finished on an offline phone leaves Up Next even if the iPad marked it unplayed first", async () => {
    await story([
      [0, { kind: "add", ep: 0, position: "bottom" }, 0, 0],
      [0, { kind: "played", ep: 0, value: true }, 10 * SEC, 2 * HOUR],
      [1, { kind: "played", ep: 0, value: false }, 10 * SEC, 0],
    ]);
  });
});
