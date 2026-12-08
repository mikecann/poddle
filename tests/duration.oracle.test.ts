/*
 * This oracle owns `parseDuration`'s promise for podcast `itunes:duration`
 * values, checked on the number or `undefined` that `parseDuration(raw)`
 * returns. It owns `convex/lib/parse.ts#parseDuration` (along with `roundSecs`
 * and `MAX_DURATION_SECS`).
 *
 * ```ts
 * parseDuration("3600.5")       // → 3600.5 (bare seconds, string or number)
 * parseDuration("1:02:03.250")  // → 3723.25 (MM:SS or HH:MM:SS)
 * parseDuration("PT1H2M3S")     // → 3723 (ISO 8601 PT… duration, any case)
 * parseDuration("1h2m3s")       // → 3723 (human units, spaced, comma-separated, or compact)
 * parseDuration("0.0004")       // → undefined (rounds to 0; strictly positive ≤ 7 days only)
 * parseDuration("-5 min")       // → undefined (negatives, prose, ISO days, and > 7 days rejected)
 * parseDuration(d)              // → d for every number d returned by parseDuration
 * ```
 *
 * Spaced human strings like `"1h 2m 3s"` work under loose word-boundary
 * regexes, so it is easy to miss what breaks when feeds omit spaces or carry
 * signs: `"1h2m3s"` drops hours and minutes to return `3`, `"-5 min"` and
 * `"-PT5M"` return `300`, `"0.0004"` passes `n > 0` before rounding down to
 * `0` (breaking numeric round-trip), and `"Episode 2h special"` or
 * `"P1DT2H3M4S"` silently extract a partial duration.
 *
 * Three parts define the contract: the input representation (bare seconds as
 * string or number, `MM:SS` / `HH:MM:SS`, ISO 8601 `PT…`, or ordered human
 * units), the exact arithmetic total (`h * 3600 + m * 60 + s`, rounded to
 * milliseconds), and the plausibility window (strictly positive after rounding
 * and at most 7 days = `604800` seconds before rounding).
 *
 * For every input `raw`, `parseDuration(raw)` never throws, and any returned
 * number `d` is finite, strictly positive (`d > 0`), at most `604800`, and
 * rounded to at most 3 decimal places (`convex/lib/parse.ts:7,31-37`,
 * `tests/feedParser.test.ts:21-24`). For every non-negative `(h, m, s)` whose
 * total is `<= 604800` and rounds to `> 0`, formatting it as bare seconds,
 * `MM:SS` / `HH:MM:SS`, ISO `PT…`, or human units (`h`/`hr`/`hrs`/`hour`/`hours`,
 * `m`/`min`/`mins`/`minute`/`minutes`, `s`/`sec`/`secs`/`second`/`seconds`,
 * with spaces, commas, or compact, any case, optional surrounding whitespace)
 * parses to `Math.round(total * 1000) / 1000` (`convex/lib/parse.ts:4-5`,
 * `tests/feedParser.test.ts:7-19`). Blanks, `null`, `undefined`, non-finite
 * numbers, negatives in any format, zero or sub-0.0005s durations, over-7-day
 * durations, malformed strings, surrounding prose, duplicate units, and ISO
 * day strings (`P<n>D`) return `undefined`, short-circuiting immediately on
 * `null`, `undefined`, and blank strings (`convex/lib/parse.ts:31-36`,
 * `tests/feedParser.test.ts:21-24`, Decision by Mike Cann (GitHub mikecann),
 * 2026-12-08: require the entire trimmed string to be a valid duration and
 * reject surrounding prose, duplicate units, and ISO day strings). Whenever
 * `parseDuration(raw)` returns a number `d`, both `parseDuration(d)` and
 * `parseDuration(String(d))` return `d` unchanged.
 *
 * The oracle generates structured `(h, m, s)` tuples and renders them into
 * every supported format so the independent model computes expected seconds
 * straight from the tuple without parsing strings or calling `parse.ts`, while
 * a separate invalid-input grammar generates every rejected class. Constructed
 * histories force exact boundaries: `0.0004` vs `0.0005`, `604800` vs
 * `604800.0004` and `604799.9996`, compact `1h2m3s` / `1h30m`, negative human
 * and ISO forms, `P1DT2H3M4S`, prose, duplicate units, and `null`/`undefined`.
 *
 * Limits: the valid-format grammar generates ordered `h → m → s` human unit
 * strings and finite decimal fractions up to 4 decimal places; arbitrary
 * scientific notation like `"1e3"` is treated as malformed and rejected.
 */

import fc from "fast-check";
import { differs, oracleProperty, pass, violation, type Observation } from "@tanstack/oracles";
import { parseDuration } from "../convex/lib/parse";

const MAX_SECS = 7 * 86_400;

const H_UNITS = ["h", "hr", "hrs", "hour", "hours"] as const;
const M_UNITS = ["m", "min", "mins", "minute", "minutes"] as const;
const S_UNITS = ["s", "sec", "secs", "second", "seconds"] as const;

type FormatKind =
  | "bareString"
  | "bareNumber"
  | "mmss"
  | "hhmmss"
  | "iso"
  | "humanSpaced"
  | "humanComma"
  | "humanCompact";

type ValidDurationHistory = {
  readonly format: FormatKind;
  readonly hours: number;
  readonly minutes: number;
  readonly secondsInt: number;
  readonly secondsTenthsMs: number; // 0..9999 representing .0000 .. .9999 seconds
  readonly includeH: boolean;
  readonly includeM: boolean;
  readonly includeS: boolean;
  readonly hUnit: (typeof H_UNITS)[number];
  readonly mUnit: (typeof M_UNITS)[number];
  readonly sUnit: (typeof S_UNITS)[number];
  readonly spaceBeforeUnit: boolean;
  readonly uppercase: boolean;
  readonly padOuter: boolean;
  readonly leadingZeros: boolean;
};

type InvalidKind =
  | "undefined"
  | "null"
  | "empty"
  | "whitespace"
  | "nan"
  | "posInf"
  | "negInf"
  | "boolTrue"
  | "boolFalse"
  | "plainObj"
  | "negBare"
  | "negNumber"
  | "negColon"
  | "negIso"
  | "negHuman"
  | "zeroBare"
  | "zeroNumber"
  | "subMsBare"
  | "subMsColon"
  | "subMsIso"
  | "subMsHuman"
  | "overWeekBare"
  | "overWeekColon"
  | "overWeekIso"
  | "overWeekHuman"
  | "hugeDigits"
  | "isoDays"
  | "barePt"
  | "fourPartColon"
  | "duplicateUnit"
  | "proseWrapped"
  | "leadingComma"
  | "trailingComma"
  | "scientific"
  | "garbage";

type InvalidDurationHistory = {
  readonly kind: InvalidKind;
  readonly amount: number;
};

type AnyInputHistory =
  | { readonly group: "valid"; readonly value: ValidDurationHistory }
  | { readonly group: "invalid"; readonly value: InvalidDurationHistory };

type DurationPlan = {
  readonly raw: unknown;
  readonly expected: number | undefined;
  readonly label: string;
};

type DurationObservation =
  | { readonly ok: true; readonly value: number | undefined }
  | { readonly ok: false; readonly error: string };

type RoundTripObservation = {
  readonly first: DurationObservation;
  readonly fromNumber?: DurationObservation;
  readonly fromString?: DurationObservation;
};

const validDurationArb: fc.Arbitrary<ValidDurationHistory> = fc.record({
  format: fc.constantFrom<FormatKind>(
    "bareString",
    "bareNumber",
    "mmss",
    "hhmmss",
    "iso",
    "humanSpaced",
    "humanComma",
    "humanCompact",
  ),
  hours: fc.integer({ min: 0, max: 170 }),
  minutes: fc.integer({ min: 0, max: 95 }),
  secondsInt: fc.integer({ min: 0, max: 95 }),
  secondsTenthsMs: fc.oneof(
    fc.constant(0),
    fc.constant(4),
    fc.constant(5),
    fc.constant(2500),
    fc.constant(5000),
    fc.constant(9996),
    fc.integer({ min: 0, max: 9999 }),
  ),
  includeH: fc.boolean(),
  includeM: fc.boolean(),
  includeS: fc.boolean(),
  hUnit: fc.constantFrom(...H_UNITS),
  mUnit: fc.constantFrom(...M_UNITS),
  sUnit: fc.constantFrom(...S_UNITS),
  spaceBeforeUnit: fc.boolean(),
  uppercase: fc.boolean(),
  padOuter: fc.boolean(),
  leadingZeros: fc.boolean(),
});

const invalidDurationArb: fc.Arbitrary<InvalidDurationHistory> = fc.record({
  kind: fc.constantFrom<InvalidKind>(
    "undefined",
    "null",
    "empty",
    "whitespace",
    "nan",
    "posInf",
    "negInf",
    "boolTrue",
    "boolFalse",
    "plainObj",
    "negBare",
    "negNumber",
    "negColon",
    "negIso",
    "negHuman",
    "zeroBare",
    "zeroNumber",
    "subMsBare",
    "subMsColon",
    "subMsIso",
    "subMsHuman",
    "overWeekBare",
    "overWeekColon",
    "overWeekIso",
    "overWeekHuman",
    "hugeDigits",
    "isoDays",
    "barePt",
    "fourPartColon",
    "duplicateUnit",
    "proseWrapped",
    "leadingComma",
    "trailingComma",
    "scientific",
    "garbage",
  ),
  amount: fc.integer({ min: 1, max: 500 }),
});

const anyInputArb: fc.Arbitrary<AnyInputHistory> = fc.oneof(
  fc.record({ group: fc.constant("valid" as const), value: validDurationArb }),
  fc.record({ group: fc.constant("invalid" as const), value: invalidDurationArb }),
);

function formatDecimalSeconds(secondsInt: number, tenthsMs: number, pad2: boolean): string {
  const whole = pad2 ? String(secondsInt).padStart(2, "0") : String(secondsInt);
  if (tenthsMs === 0) return whole;
  const frac = String(tenthsMs).padStart(4, "0").replace(/0+$/, "");
  return `${whole}.${frac}`;
}

/** Independent model arithmetic: total seconds bounded to (0, 7 days] and rounded to ms. */
function expectedFromTotal(total: number): number | undefined {
  if (!Number.isFinite(total) || total > MAX_SECS) return undefined;
  const rounded = Math.round(total * 1000) / 1000;
  return rounded > 0 ? rounded : undefined;
}

/** Resolve a structured valid-duration history into the raw input and independent expected seconds. */
function resolveValid(h: ValidDurationHistory): DurationPlan {
  const secVal = h.secondsInt + h.secondsTenthsMs / 10_000;
  const wrap = (s: string) => {
    const cased = h.uppercase ? s.toUpperCase() : s;
    return h.padOuter ? `  ${cased} \t` : cased;
  };

  switch (h.format) {
    case "bareNumber": {
      const total = h.hours * 3600 + h.minutes * 60 + secVal;
      return { raw: total, expected: expectedFromTotal(total), label: "bareNumber" };
    }
    case "bareString": {
      const whole = h.hours * 3600 + h.minutes * 60 + h.secondsInt;
      const total = whole + h.secondsTenthsMs / 10_000;
      const s = formatDecimalSeconds(whole, h.secondsTenthsMs, false);
      return { raw: wrap(s), expected: expectedFromTotal(total), label: "bareString" };
    }
    case "mmss": {
      const mins = h.minutes;
      const total = mins * 60 + secVal;
      const mStr = h.leadingZeros ? String(mins).padStart(2, "0") : String(mins);
      const sStr = formatDecimalSeconds(h.secondsInt, h.secondsTenthsMs, h.leadingZeros);
      return { raw: wrap(`${mStr}:${sStr}`), expected: expectedFromTotal(total), label: "mmss" };
    }
    case "hhmmss": {
      const total = h.hours * 3600 + h.minutes * 60 + secVal;
      const hStr = h.leadingZeros ? String(h.hours).padStart(2, "0") : String(h.hours);
      const mStr = h.leadingZeros ? String(h.minutes).padStart(2, "0") : String(h.minutes);
      const sStr = formatDecimalSeconds(h.secondsInt, h.secondsTenthsMs, h.leadingZeros);
      return { raw: wrap(`${hStr}:${mStr}:${sStr}`), expected: expectedFromTotal(total), label: "hhmmss" };
    }
    case "iso": {
      const useH = h.includeH;
      const useM = h.includeM;
      const useS = h.includeS || (!useH && !useM);
      const parts: string[] = [];
      let total = 0;
      if (useH) {
        parts.push(`${h.hours}h`);
        total += h.hours * 3600;
      }
      if (useM) {
        parts.push(`${h.minutes}m`);
        total += h.minutes * 60;
      }
      if (useS) {
        parts.push(`${formatDecimalSeconds(h.secondsInt, h.secondsTenthsMs, false)}s`);
        total += secVal;
      }
      return { raw: wrap(`pt${parts.join("")}`), expected: expectedFromTotal(total), label: "iso" };
    }
    case "humanSpaced":
    case "humanComma":
    case "humanCompact": {
      const useH = h.includeH;
      const useM = h.includeM;
      const useS = h.includeS || (!useH && !useM);
      const sp = h.spaceBeforeUnit ? " " : "";
      const parts: string[] = [];
      let total = 0;
      if (useH) {
        parts.push(`${h.hours}${sp}${h.hUnit}`);
        total += h.hours * 3600;
      }
      if (useM) {
        parts.push(`${h.minutes}${sp}${h.mUnit}`);
        total += h.minutes * 60;
      }
      if (useS) {
        parts.push(`${formatDecimalSeconds(h.secondsInt, h.secondsTenthsMs, false)}${sp}${h.sUnit}`);
        total += secVal;
      }
      const sep = h.format === "humanSpaced" ? " " : h.format === "humanComma" ? ", " : "";
      return { raw: wrap(parts.join(sep)), expected: expectedFromTotal(total), label: h.format };
    }
  }
}

function resolveInvalid(h: InvalidDurationHistory): DurationPlan {
  const n = h.amount;
  const rawByKind: Record<InvalidKind, unknown> = {
    undefined: undefined,
    null: null,
    empty: "",
    whitespace: "   \t\n  ",
    nan: Number.NaN,
    posInf: Number.POSITIVE_INFINITY,
    negInf: Number.NEGATIVE_INFINITY,
    boolTrue: true,
    boolFalse: false,
    plainObj: { seconds: n },
    negBare: `-${n}`,
    negNumber: -n,
    negColon: `-1:${String(n % 60).padStart(2, "0")}`,
    negIso: `-PT${n}M`,
    negHuman: `-${n} min`,
    zeroBare: "0",
    zeroNumber: 0,
    subMsBare: "0.0004",
    subMsColon: "0:00:00.0004",
    subMsIso: "PT0.0004S",
    subMsHuman: "0h 0m 0.0004s",
    overWeekBare: String(MAX_SECS + n),
    overWeekColon: `${168 + n}:00:01`,
    overWeekIso: `PT${168 + n}H1S`,
    overWeekHuman: `${168 + n}h 1s`,
    hugeDigits: "9".repeat(310),
    isoDays: `P${Math.min(n, 6)}DT2H3M4S`,
    barePt: "PT",
    fourPartColon: `1:02:03:${String(n % 60).padStart(2, "0")}`,
    duplicateUnit: `${n}h ${n}h`,
    proseWrapped: `Episode ${n}h special`,
    leadingComma: `, ${n} min`,
    trailingComma: `${n} min,`,
    scientific: `${n}e3`,
    garbage: `abc${n}xyz`,
  };
  return { raw: rawByKind[h.kind], expected: undefined, label: h.kind };
}

function resolveAny(h: AnyInputHistory): DurationPlan {
  return h.group === "valid" ? resolveValid(h.value) : resolveInvalid(h.value);
}

function callParseSafely(raw: unknown): DurationObservation {
  try {
    return { ok: true, value: parseDuration(raw) };
  } catch (err) {
    const e = err as Error;
    return { ok: false, error: `${e.name}: ${e.message}` };
  }
}

function readResult(trace: ReadonlyArray<Observation>): DurationObservation {
  return trace.find((o) => o.checkpoint === "result")?.value as DurationObservation;
}

const FIXED_SEEDS = [20261208] as const;

const BASE_VALID: ValidDurationHistory = {
  format: "humanCompact",
  hours: 1,
  minutes: 2,
  secondsInt: 3,
  secondsTenthsMs: 0,
  includeH: true,
  includeM: true,
  includeS: true,
  hUnit: "h",
  mUnit: "m",
  sUnit: "s",
  spaceBeforeUnit: false,
  uppercase: false,
  padOuter: false,
  leadingZeros: false,
};

// ---------------------------------------------------------------------------
// Law 1: No throw & strict output bounds
// ---------------------------------------------------------------------------

oracleProperty({
  id: "duration.no-throw-and-bounds",
  owns: ["convex/lib/parse.ts#parseDuration"],
  law: {
    statement:
      "For every input raw, parseDuration(raw) returns without throwing, and whenever it returns a number d, d is finite, strictly positive (d > 0), at most 604800 seconds (7 days), and rounded to at most 3 decimal places.",
    authority: "convex/lib/parse.ts:7,31-37; tests/feedParser.test.ts:21-24",
    limits: "Non-string objects are limited to plain JSON-serializable objects without custom throwing toString.",
  },
  histories: {
    arbitrary: anyInputArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: ["sub-ms-zero-boundary", "exact-week-cap", "over-week-cap", "non-string-input"],
    constructed: [
      {
        name: "sub-ms-positive-bare",
        enters: ["sub-ms-zero-boundary"],
        build: (): AnyInputHistory => ({
          group: "valid",
          value: {
            ...BASE_VALID,
            format: "bareString",
            hours: 0,
            minutes: 0,
            secondsInt: 0,
            secondsTenthsMs: 4,
          },
        }),
      },
      {
        name: "exact-7-day-boundary",
        enters: ["exact-week-cap"],
        build: (): AnyInputHistory => ({
          group: "valid",
          value: {
            ...BASE_VALID,
            format: "bareString",
            hours: 168,
            minutes: 0,
            secondsInt: 0,
            secondsTenthsMs: 0,
          },
        }),
      },
      {
        name: "just-over-7-day-boundary",
        enters: ["over-week-cap"],
        build: (): AnyInputHistory => ({
          group: "valid",
          value: {
            ...BASE_VALID,
            format: "bareString",
            hours: 168,
            minutes: 0,
            secondsInt: 0,
            secondsTenthsMs: 4,
          },
        }),
      },
      {
        name: "null-and-huge-digits",
        enters: ["non-string-input"],
        build: (): AnyInputHistory => ({
          group: "invalid",
          value: { kind: "hugeDigits", amount: 1 },
        }),
      },
    ],
  },
  resolve: resolveAny,
  model: () => ({ bounded: true }),
  reached: (plan) => {
    const r: string[] = [];
    if (plan.raw === "0.0004") r.push("sub-ms-zero-boundary");
    if (plan.expected === MAX_SECS) r.push("exact-week-cap");
    if (plan.raw === "604800.0004") r.push("over-week-cap");
    if (typeof plan.raw !== "string" || plan.label === "hugeDigits") r.push("non-string-input");
    return r;
  },
  driver: (plan, observe) => {
    observe("result", callParseSafely(plan.raw));
  },
  check: (_plan, trace) => {
    const obs = readResult(trace);
    if (!obs.ok) {
      return violation("result", `parseDuration threw ${obs.error}`, "no-throw-and-bounds", {
        actual: obs,
        expected: { ok: true },
      });
    }
    const d = obs.value;
    if (d === undefined) return pass;
    if (typeof d !== "number" || !Number.isFinite(d) || d <= 0 || d > MAX_SECS) {
      return violation("result", `duration ${String(d)} is outside (0, ${MAX_SECS}]`, "no-throw-and-bounds", {
        actual: d,
        expected: `finite number in (0, ${MAX_SECS}]`,
      });
    }
    if (Math.round(d * 1000) / 1000 !== d) {
      return violation("result", `duration ${d} has more than 3 decimal places`, "no-throw-and-bounds", {
        actual: d,
        expected: Math.round(d * 1000) / 1000,
      });
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects 0 returned for sub-millisecond duration",
      law: "no-throw-and-bounds",
      history: { constructed: "sub-ms-positive-bare" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: 0 } }],
    },
    {
      name: "rejects duration over 7-day cap",
      law: "no-throw-and-bounds",
      history: { constructed: "just-over-7-day-boundary" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: MAX_SECS + 1 } }],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 2: Format equivalence across bare, colon, ISO PT, and human units
// ---------------------------------------------------------------------------

oracleProperty({
  id: "duration.format-equivalence",
  owns: ["convex/lib/parse.ts#parseDuration"],
  law: {
    statement:
      "For every non-negative (h, m, s) tuple formatted as bare seconds (string or number), MM:SS, HH:MM:SS, ISO 8601 PT…, or human units (spaced, comma-separated, or compact, any case, optional outer whitespace), parseDuration returns Math.round(total * 1000) / 1000 when total <= 604800 and rounded > 0, and undefined otherwise.",
    authority: "convex/lib/parse.ts:4-5,31-37; tests/feedParser.test.ts:7-19",
    limits: "Human unit formats use ordered hours → minutes → seconds with up to 4 fractional digits.",
  },
  histories: {
    arbitrary: validDurationArb,
    runs: 120,
    fixedSeeds: FIXED_SEEDS,
    states: [
      "bare-string",
      "bare-number",
      "colon-mmss",
      "colon-hhmmss",
      "iso-pt",
      "human-spaced",
      "human-comma",
      "human-compact",
      "min-rounded-0001",
      "exact-week-604800",
      "just-under-week-rounds-to-cap",
    ],
    constructed: [
      {
        name: "bare-string-decimal",
        enters: ["bare-string"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "bareString",
          hours: 1,
          minutes: 0,
          secondsInt: 0,
          secondsTenthsMs: 5000,
        }),
      },
      {
        name: "bare-number-seconds",
        enters: ["bare-number"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "bareNumber",
          hours: 0,
          minutes: 45,
          secondsInt: 30,
          secondsTenthsMs: 0,
        }),
      },
      {
        name: "colon-mmss-leading-zeros",
        enters: ["colon-mmss"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "mmss",
          hours: 0,
          minutes: 59,
          secondsInt: 59,
          secondsTenthsMs: 0,
          leadingZeros: true,
        }),
      },
      {
        name: "colon-hhmmss-fractional",
        enters: ["colon-hhmmss"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "hhmmss",
          hours: 1,
          minutes: 2,
          secondsInt: 3,
          secondsTenthsMs: 2500,
          leadingZeros: true,
        }),
      },
      {
        name: "iso-pt-uppercase",
        enters: ["iso-pt"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "iso",
          hours: 1,
          minutes: 2,
          secondsInt: 3,
          secondsTenthsMs: 0,
          includeH: true,
          includeM: true,
          includeS: true,
          uppercase: true,
        }),
      },
      {
        name: "human-spaced-full-words",
        enters: ["human-spaced"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "humanSpaced",
          hours: 1,
          minutes: 2,
          secondsInt: 3,
          secondsTenthsMs: 0,
          hUnit: "hours",
          mUnit: "minutes",
          sUnit: "seconds",
          spaceBeforeUnit: true,
        }),
      },
      {
        name: "human-comma-abbreviated",
        enters: ["human-comma"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "humanComma",
          hours: 2,
          minutes: 15,
          secondsInt: 40,
          secondsTenthsMs: 0,
          hUnit: "hrs",
          mUnit: "mins",
          sUnit: "secs",
          spaceBeforeUnit: true,
          padOuter: true,
        }),
      },
      {
        name: "human-compact-1h2m3s",
        enters: ["human-compact"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "humanCompact",
          hours: 1,
          minutes: 2,
          secondsInt: 3,
          secondsTenthsMs: 0,
          includeH: true,
          includeM: true,
          includeS: true,
        }),
      },
      {
        name: "min-positive-rounded-0005",
        enters: ["min-rounded-0001"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "bareString",
          hours: 0,
          minutes: 0,
          secondsInt: 0,
          secondsTenthsMs: 5,
        }),
      },
      {
        name: "exact-week-168h",
        enters: ["exact-week-604800"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "iso",
          hours: 168,
          minutes: 0,
          secondsInt: 0,
          secondsTenthsMs: 0,
          includeH: true,
          includeM: false,
          includeS: false,
          uppercase: true,
        }),
      },
      {
        name: "just-under-week-rounds-to-604800",
        enters: ["just-under-week-rounds-to-cap"],
        build: (): ValidDurationHistory => ({
          ...BASE_VALID,
          format: "bareString",
          hours: 167,
          minutes: 59,
          secondsInt: 59,
          secondsTenthsMs: 9996,
        }),
      },
    ],
  },
  resolve: resolveValid,
  model: (plan) => plan.expected,
  reached: (plan) => {
    const r: string[] = [];
    if (plan.label === "bareString") r.push("bare-string");
    if (plan.label === "bareNumber") r.push("bare-number");
    if (plan.label === "mmss") r.push("colon-mmss");
    if (plan.label === "hhmmss") r.push("colon-hhmmss");
    if (plan.label === "iso") r.push("iso-pt");
    if (plan.label === "humanSpaced") r.push("human-spaced");
    if (plan.label === "humanComma") r.push("human-comma");
    if (plan.label === "humanCompact") r.push("human-compact");
    if (plan.expected === 0.001) r.push("min-rounded-0001");
    if (plan.expected === MAX_SECS && plan.raw === "PT168H") r.push("exact-week-604800");
    if (plan.raw === "604799.9996") r.push("just-under-week-rounds-to-cap");
    return r;
  },
  driver: (plan, observe) => {
    observe("result", callParseSafely(plan.raw));
  },
  check: (_plan, trace, expected) => {
    const obs = readResult(trace);
    return differs("result", "format-equivalence", obs, { ok: true, value: expected }) ?? pass;
  },
  calibrations: [
    {
      name: "rejects dropped hours and minutes in compact 1h2m3s",
      law: "format-equivalence",
      history: { constructed: "human-compact-1h2m3s" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: 3 } }],
    },
    {
      name: "rejects wrong multiplier on hh:mm:ss",
      law: "format-equivalence",
      history: { constructed: "colon-hhmmss-fractional" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: 3600 } }],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 3: Invalid, zero, negative, prose, ISO-day, and over-week rejection
// ---------------------------------------------------------------------------

oracleProperty({
  id: "duration.reject-invalid",
  owns: ["convex/lib/parse.ts#parseDuration"],
  work: { ratio: 1.02 },
  law: {
    statement:
      "For every null, undefined, blank, non-finite number, negative duration (in any format), zero or sub-0.0005s duration, over-7-day duration, ISO day duration (P<n>D), duplicate-unit string, surrounding prose, or malformed string, parseDuration returns undefined.",
    authority:
      "convex/lib/parse.ts:31-36; tests/feedParser.test.ts:21-24; Decision by Mike Cann (GitHub mikecann), 2026-12-08: require the entire trimmed string to be a valid duration and reject surrounding prose, duplicate units, and ISO day strings",
    limits: "Enumerates structured invalid classes rather than arbitrary Unicode noise.",
  },
  histories: {
    arbitrary: invalidDurationArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: [
      "null-or-undefined",
      "blank",
      "negative-human",
      "negative-iso",
      "sub-ms-zero",
      "over-week",
      "iso-days",
      "prose",
      "duplicate-unit",
      "bare-pt",
      "bad-comma",
    ],
    constructed: [
      {
        name: "null-input",
        enters: ["null-or-undefined"],
        build: (): InvalidDurationHistory => ({ kind: "null", amount: 1 }),
      },
      {
        name: "undefined-input",
        enters: ["null-or-undefined"],
        build: (): InvalidDurationHistory => ({ kind: "undefined", amount: 1 }),
      },
      {
        name: "whitespace-only",
        enters: ["blank"],
        build: (): InvalidDurationHistory => ({ kind: "whitespace", amount: 1 }),
      },
      {
        name: "negative-human-duration",
        enters: ["negative-human"],
        build: (): InvalidDurationHistory => ({ kind: "negHuman", amount: 5 }),
      },
      {
        name: "negative-iso-duration",
        enters: ["negative-iso"],
        build: (): InvalidDurationHistory => ({ kind: "negIso", amount: 5 }),
      },
      {
        name: "sub-ms-human-zero",
        enters: ["sub-ms-zero"],
        build: (): InvalidDurationHistory => ({ kind: "subMsHuman", amount: 1 }),
      },
      {
        name: "over-week-colon",
        enters: ["over-week"],
        build: (): InvalidDurationHistory => ({ kind: "overWeekColon", amount: 1 }),
      },
      {
        name: "iso-days-rejected",
        enters: ["iso-days"],
        build: (): InvalidDurationHistory => ({ kind: "isoDays", amount: 1 }),
      },
      {
        name: "prose-wrapped-rejected",
        enters: ["prose"],
        build: (): InvalidDurationHistory => ({ kind: "proseWrapped", amount: 2 }),
      },
      {
        name: "duplicate-unit-rejected",
        enters: ["duplicate-unit"],
        build: (): InvalidDurationHistory => ({ kind: "duplicateUnit", amount: 1 }),
      },
      {
        name: "bare-pt-rejected",
        enters: ["bare-pt"],
        build: (): InvalidDurationHistory => ({ kind: "barePt", amount: 1 }),
      },
      {
        name: "leading-comma-rejected",
        enters: ["bad-comma"],
        build: (): InvalidDurationHistory => ({ kind: "leadingComma", amount: 5 }),
      },
      {
        name: "trailing-comma-rejected",
        enters: ["bad-comma"],
        build: (): InvalidDurationHistory => ({ kind: "trailingComma", amount: 5 }),
      },
    ],
  },
  resolve: resolveInvalid,
  model: () => undefined,
  reached: (plan) => {
    const r: string[] = [];
    if (plan.label === "null" || plan.label === "undefined") r.push("null-or-undefined");
    if (plan.label === "empty" || plan.label === "whitespace") r.push("blank");
    if (plan.label === "negHuman") r.push("negative-human");
    if (plan.label === "negIso") r.push("negative-iso");
    if (plan.label.startsWith("subMs")) r.push("sub-ms-zero");
    if (plan.label.startsWith("overWeek") || plan.label === "hugeDigits") r.push("over-week");
    if (plan.label === "isoDays") r.push("iso-days");
    if (plan.label === "proseWrapped") r.push("prose");
    if (plan.label === "duplicateUnit") r.push("duplicate-unit");
    if (plan.label === "barePt") r.push("bare-pt");
    if (plan.label === "leadingComma" || plan.label === "trailingComma") r.push("bad-comma");
    return r;
  },
  driver: (plan, observe) => {
    observe("result", callParseSafely(plan.raw));
  },
  check: (_plan, trace, expected) => {
    const obs = readResult(trace);
    return differs("result", "reject-invalid", obs, { ok: true, value: expected }) ?? pass;
  },
  calibrations: [
    {
      name: "rejects positive seconds returned for negative human duration",
      law: "reject-invalid",
      history: { constructed: "negative-human-duration" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: 300 } }],
    },
    {
      name: "rejects partial match on ISO days string",
      law: "reject-invalid",
      history: { constructed: "iso-days-rejected" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: 4 } }],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 4: Numeric round-trip
// ---------------------------------------------------------------------------

oracleProperty({
  id: "duration.numeric-round-trip",
  owns: ["convex/lib/parse.ts#parseDuration"],
  law: {
    statement:
      "For every input raw where parseDuration(raw) returns a number d, calling parseDuration(d) and parseDuration(String(d)) both return d unchanged.",
    authority: "convex/lib/parse.ts:4-5,11,34-37 (bare seconds parsing and positive millisecond-rounded range)",
    limits: "Only applies when parseDuration(raw) returns a number (undefined outputs have no numeric round-trip).",
  },
  histories: {
    arbitrary: anyInputArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: ["round-tripped", "undefined-skipped"],
    constructed: [
      {
        name: "round-trip-fractional-colon",
        enters: ["round-tripped"],
        build: (): AnyInputHistory => ({
          group: "valid",
          value: {
            ...BASE_VALID,
            format: "hhmmss",
            hours: 1,
            minutes: 2,
            secondsInt: 3,
            secondsTenthsMs: 2500,
          },
        }),
      },
      {
        name: "round-trip-sub-ms-returns-undefined",
        enters: ["undefined-skipped"],
        build: (): AnyInputHistory => ({
          group: "valid",
          value: {
            ...BASE_VALID,
            format: "bareString",
            hours: 0,
            minutes: 0,
            secondsInt: 0,
            secondsTenthsMs: 4,
          },
        }),
      },
    ],
  },
  resolve: resolveAny,
  model: (plan) => ({ expected: plan.expected }),
  reached: (plan) => (plan.expected !== undefined ? ["round-tripped"] : ["undefined-skipped"]),
  driver: (plan, observe) => {
    const first = callParseSafely(plan.raw);
    if (first.ok && typeof first.value === "number") {
      const fromNumber = callParseSafely(first.value);
      const fromString = callParseSafely(String(first.value));
      observe("round-trip", { first, fromNumber, fromString } satisfies RoundTripObservation);
    } else {
      observe("round-trip", { first } satisfies RoundTripObservation);
    }
  },
  check: (_plan, trace) => {
    const obs = trace.find((o) => o.checkpoint === "round-trip")?.value as RoundTripObservation;
    if (!obs.first.ok) {
      return violation("round-trip", `parseDuration threw ${obs.first.error}`, "numeric-round-trip");
    }
    if (obs.first.value === undefined) return pass;
    const numDiff = differs(
      "round-trip",
      "numeric-round-trip",
      obs.fromNumber,
      { ok: true, value: obs.first.value },
      "parseDuration(d) did not return d",
    );
    if (numDiff) return numDiff;
    const strDiff = differs(
      "round-trip",
      "numeric-round-trip",
      obs.fromString,
      { ok: true, value: obs.first.value },
      "parseDuration(String(d)) did not return d",
    );
    if (strDiff) return strDiff;
    return pass;
  },
  calibrations: [
    {
      name: "rejects value that fails numeric round-trip",
      law: "numeric-round-trip",
      history: { constructed: "round-trip-fractional-colon" },
      corrupt: () => [
        {
          checkpoint: "round-trip",
          value: {
            first: { ok: true, value: 0 },
            fromNumber: { ok: true, value: undefined },
            fromString: { ok: true, value: undefined },
          } satisfies RoundTripObservation,
        },
      ],
    },
  ],
});
