import { afterEach, beforeEach, expect, test, vi } from "vitest";
import { internal } from "../convex/_generated/api";
import { drain, setup } from "./helpers";

const NOW = Date.UTC(2025, 9, 15);
const DAY = 86_400_000;

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(NOW);
});
afterEach(() => {
  vi.useRealTimers();
});

test("housekeeping clears stale search results a page at a time and keeps fresh ones", async () => {
  const t = setup();
  await t.run(async (ctx) => {
    for (let i = 0; i < 250; i++) await ctx.db.insert("directoryCache", { key: `old-${i}`, json: "[]", fetchedAt: NOW - 3 * DAY });
    await ctx.db.insert("directoryCache", { key: "fresh", json: "[]", fetchedAt: NOW - DAY });
  });
  const result = await t.raw.mutation(internal.maintenance.daily, {});
  expect(result.cache).toBe(100);
  await drain(t);
  const left = await t.run(async (ctx) => await ctx.db.query("directoryCache").collect());
  expect(left.map((c) => c.key)).toEqual(["fresh"]);
});
