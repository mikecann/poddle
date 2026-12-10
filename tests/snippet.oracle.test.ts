/*
 * This oracle owns `snippet` and `truncate`'s promise for podcast show-notes
 * summaries, checked on what `snippet(html, max)` and `truncate(s, max)`
 * return. It owns `convex/lib/parse.ts#snippet` and
 * `convex/lib/parse.ts#truncate` (covering `htmlToText`, `decodeEntities`, and
 * `NAMED_ENTITIES`).
 *
 * ```ts
 * snippet('<p>Hello &amp; <b>world</b></p>')        // → 'Hello & world'
 * snippet('<script>bad()</script><p>Hi</p>')        // → 'Hi'
 * snippet('<p>Note &#1114112; &#55296; end</p>')    // → 'Note &#1114112; &#55296; end' (no throw, no lone surrogates)
 * snippet('<p>&foo; &constructor;</p>')             // → '&foo; &constructor;' (an unknown name stays as written)
 * snippet('<p>' + 'a'.repeat(278) + '🎙️ more</p>')  // → 'a'.repeat(278) + '…' (≤ 280 UTF-16 units, emoji intact)
 * truncate('ab🎙', 3)                               // → 'ab' (never splits a surrogate pair)
 * truncate('hello', -1)                             // → '' when max ≤ 0
 * snippet(snippet(html, max)!, max)                 // → snippet(html, max) when output has no <, >, or &
 * ```
 *
 * Truncating a literal emoji is the obvious surrogate trap, so it is easy to
 * miss the second way a lone surrogate or crash enters a summary: a numeric
 * HTML entity in show notes. `&#1114112;` overflows `String.fromCodePoint` and
 * crashes feed parsing with `RangeError`, and `&#55296;` decodes directly into
 * a lone high surrogate that Convex rejects on write.
 *
 * Three parts define the contract: the show-notes document (text, tags,
 * script/style blocks, named entities, and decimal/hex numeric entities), the
 * plain-text normalization (stripping script/style bodies and markup, decoding
 * valid entities, and collapsing whitespace onto one line), and the length
 * budget (default 280 UTF-16 code units, trimming trailing spaces before `…`
 * without splitting a surrogate pair, and returning `undefined` / `""` when
 * `max <= 0`).
 *
 * For every HTML input or `undefined` and every integer `max` (or omitted
 * default 280), `snippet(html, max)` returns without throwing
 * (`convex/lib/parse.ts:221`, invoked by `parseFeed` in
 * `convex/lib/feedParser.ts:187,195,227,235`). For every HTML input free of
 * raw lone surrogates, any returned string contains no lone UTF-16 surrogate
 * (`convex/lib/parse.ts:228`, `tests/feedParser.test.ts:167-174`). When
 * `max <= 0` or the visible plain text is empty, `snippet` returns `undefined`;
 * otherwise it returns a trimmed single-line string of length at most `max`
 * UTF-16 units, unchanged when within budget and ending in `…` when cut
 * (`docs/api.md:88`, `convex/lib/parse.ts:221-233`, Decision by Mike Cann
 * (GitHub mikecann), 2026-12-07: non-positive `max` returns `undefined` from
 * `snippet` and `""` from `truncate`). When the returned summary contains no
 * `<`, `>`, or `&`, passing it back to `snippet` with the same `max` returns
 * the exact same string. Supported named entities and valid Unicode scalar
 * numeric entities (`0..0x10FFFF` excluding `0xD800..0xDFFF`) decode to their
 * characters, while unknown named entities and out-of-range or surrogate
 * numeric entities stay literal text (Decision by Mike Cann (GitHub mikecann),
 * 2026-12-07: leave invalid and surrogate numeric entities as literal text).
 * A name is unknown whenever it is not one of the 13, including the names
 * every JavaScript object inherits: a table kept as a plain object answers
 * `&constructor;` with `Object` itself, and the summary reads
 * `function Object() { [native code] }`.
 * For every surrogate-free string `s` and integer `max`, `truncate(s, max)`
 * returns the longest whole-code-point prefix of `s` whose UTF-16 length is at
 * most `max` (or `""` when `max <= 0`), short-circuiting immediately at
 * `max <= 0`.
 *
 * The oracle generates structured HTML ASTs so the independent model computes
 * the expected summary straight from AST nodes and Unicode code points without
 * running HTML regexes or calling `parse.ts`, while the driver renders the AST
 * to an HTML string and calls `snippet` (and calls `truncate` directly for the
 * prefix law). Constructed histories force every boundary: out-of-range,
 * max-scalar (`0x10FFFF`), and surrogate numeric entities, all 13 named
 * entities, unknown names (`&foo;` and the inherited `&constructor;`,
 * `&toString;`), script/style blocks, break tags, the default 280 budget, exact-fit
 * lengths, astral surrogate boundaries (`U+10000` with high surrogate `0xD800`
 * and `U+10FFFF` with high surrogate `0xDBFF`), trailing whitespace before
 * truncation, and non-positive `max`.
 *
 * Limits: the grammar does not generate raw lone surrogates directly in text
 * nodes (only via numeric entities and valid astral pairs), unclosed HTML tags,
 * or non-integer `max` values.
 */

import fc from "fast-check";
import { differs, oracleProperty, pass, violation, type Observation } from "@tanstack/oracles";
import { snippet, truncate } from "../convex/lib/parse";

const DEFAULT_MAX = 280;

/**
 * The 13 supported names. A Map, so a name is known only when it is listed:
 * a plain object would also answer for every name it inherits (`constructor`).
 */
const KNOWN_NAMED_ENTITIES: ReadonlyMap<string, string> = new Map([
  ["amp", "&"],
  ["lt", "<"],
  ["gt", ">"],
  ["quot", '"'],
  ["apos", "'"],
  ["nbsp", " "],
  ["rsquo", "’"],
  ["lsquo", "‘"],
  ["rdquo", "”"],
  ["ldquo", "“"],
  ["hellip", "…"],
  ["mdash", "—"],
  ["ndash", "–"],
]);

const ALL_NAMED_KEYS = [
  "amp",
  "lt",
  "gt",
  "quot",
  "apos",
  "nbsp",
  "rsquo",
  "lsquo",
  "rdquo",
  "ldquo",
  "hellip",
  "mdash",
  "ndash",
] as const;

/**
 * Unknown names that every plain JavaScript object inherits from
 * `Object.prototype`: the entity-shaped ones (letters only). `constructor` is
 * the one a lowercasing lookup reaches; the mixed-case ones are reached by a
 * lookup that keeps the name as written.
 */
const INHERITED_NAMES = [
  "constructor",
  "hasOwnProperty",
  "isPrototypeOf",
  "propertyIsEnumerable",
  "toLocaleString",
  "toString",
  "valueOf",
] as const;

/** Valid astral characters including exact high-surrogate endpoints 0xD800 (U+10000) and 0xDBFF (U+10FFFF). */
const ASTRAL_SAMPLES = ["🎙", "🎙️", "🎧", "🚀", "😀", "\uD800\uDC00", "\uDBFF\uDFFF"] as const;
type AstralSample = (typeof ASTRAL_SAMPLES)[number];

type DocPart =
  | { readonly kind: "text"; readonly value: string }
  | { readonly kind: "repeat"; readonly char: "a" | "b" | " " | "🎙"; readonly count: number }
  | { readonly kind: "emoji"; readonly value: AstralSample }
  | { readonly kind: "ws"; readonly value: " " | "  " | "\t" | "\r" | "\f" | "\v" | "\n" | "\n\n" }
  | { readonly kind: "named"; readonly name: string; readonly upper: boolean }
  | {
      readonly kind: "numeric";
      readonly code: number;
      readonly hex: boolean;
      readonly upperX: boolean;
      readonly upperHex: boolean;
    }
  | {
      readonly kind: "hiddenBlock";
      readonly tag: "script" | "style";
      readonly upper: boolean;
      readonly attrs: "" | ' type="text/javascript"' | ' media="screen"';
      readonly body: string;
    }
  | {
      readonly kind: "breakTag";
      readonly form: "<br>" | "<br/>" | "<br />" | "</p>" | "</li>" | "<BR />" | "</P>" | "</LI>";
    }
  | {
      readonly kind: "inlineTag";
      readonly tag: "p" | "b" | "i" | "a" | "span" | "div" | "li";
      readonly upper: boolean;
      readonly content: string;
    };

type SnippetHistory = {
  readonly isUndefined: boolean;
  readonly maxMode: "default" | "explicit";
  readonly max: number;
  readonly parts: ReadonlyArray<DocPart>;
};

type SnippetPlan = {
  readonly html: string | undefined;
  readonly max: number | undefined;
  readonly parts: ReadonlyArray<DocPart>;
  readonly isUndefined: boolean;
};

type SnippetObservation =
  | { readonly ok: true; readonly value: string | undefined }
  | { readonly ok: false; readonly error: string };

type IdempotenceObservation = {
  readonly first: SnippetObservation;
  readonly secondChecked: boolean;
  readonly second?: SnippetObservation;
};

type TruncateHistory = {
  readonly segments: ReadonlyArray<string>;
  readonly max: number;
};

type TruncatePlan = {
  readonly input: string;
  readonly max: number;
};

type TruncateObservation =
  | { readonly ok: true; readonly value: string }
  | { readonly ok: false; readonly error: string };

const SAFE_TEXT_CHARS: ReadonlyArray<string> = Array.from({ length: 0x7f - 0x20 }, (_, i) =>
  String.fromCharCode(0x20 + i),
).filter((ch) => ch !== "<" && ch !== ">" && ch !== "&");

const safeTextArb = fc.string({ unit: fc.constantFrom(...SAFE_TEXT_CHARS), minLength: 0, maxLength: 24 });

const partArb: fc.Arbitrary<DocPart> = fc.oneof(
  {
    weight: 4,
    arbitrary: fc.record({
      kind: fc.constant("text" as const),
      value: safeTextArb,
    }),
  },
  {
    weight: 1,
    arbitrary: fc.record({
      kind: fc.constant("repeat" as const),
      char: fc.constantFrom("a" as const, "b" as const, " " as const, "🎙" as const),
      count: fc.integer({ min: 1, max: 290 }),
    }),
  },
  {
    weight: 2,
    arbitrary: fc.record({
      kind: fc.constant("emoji" as const),
      value: fc.constantFrom(...ASTRAL_SAMPLES),
    }),
  },
  {
    weight: 2,
    arbitrary: fc.record({
      kind: fc.constant("ws" as const),
      value: fc.constantFrom(
        " " as const,
        "  " as const,
        "\t" as const,
        "\r" as const,
        "\f" as const,
        "\v" as const,
        "\n" as const,
        "\n\n" as const,
      ),
    }),
  },
  {
    weight: 3,
    arbitrary: fc.record({
      kind: fc.constant("named" as const),
      name: fc.constantFrom(...ALL_NAMED_KEYS, "foo", "unknown", ...INHERITED_NAMES),
      upper: fc.boolean(),
    }),
  },
  {
    weight: 3,
    arbitrary: fc.record({
      kind: fc.constant("numeric" as const),
      code: fc.oneof(
        fc.integer({ min: 32, max: 126 }),
        fc.integer({ min: 0x00a1, max: 0x26ff }),
        fc.integer({ min: 0x10000, max: 0x10ffff }),
        fc.integer({ min: 0xd800, max: 0xdfff }),
        fc.integer({ min: 0x110000, max: 0x999999 }),
      ),
      hex: fc.boolean(),
      upperX: fc.boolean(),
      upperHex: fc.boolean(),
    }),
  },
  {
    weight: 2,
    arbitrary: fc.record({
      kind: fc.constant("hiddenBlock" as const),
      tag: fc.constantFrom("script" as const, "style" as const),
      upper: fc.boolean(),
      attrs: fc.constantFrom("" as const, ' type="text/javascript"' as const, ' media="screen"' as const),
      body: safeTextArb,
    }),
  },
  {
    weight: 2,
    arbitrary: fc.record({
      kind: fc.constant("breakTag" as const),
      form: fc.constantFrom(
        "<br>" as const,
        "<br/>" as const,
        "<br />" as const,
        "</p>" as const,
        "</li>" as const,
        "<BR />" as const,
        "</P>" as const,
        "</LI>" as const,
      ),
    }),
  },
  {
    weight: 2,
    arbitrary: fc.record({
      kind: fc.constant("inlineTag" as const),
      tag: fc.constantFrom(
        "p" as const,
        "b" as const,
        "i" as const,
        "a" as const,
        "span" as const,
        "div" as const,
        "li" as const,
      ),
      upper: fc.boolean(),
      content: safeTextArb,
    }),
  },
);

/**
 * Grammar controls (ORC-004):
 * - Reconstruction: every fixture in `tests/feedParser.test.ts` (plain text,
 *   `<p>` / `<a>` / `<b>`, named & numeric entities, `a.repeat(278) + "🎙️ more"`,
 *   default 280 budget, explicit `max`) is expressible as `SnippetHistory`.
 * - Exclusion: raw lone surrogates in text nodes and non-integer `max` values
 *   cannot be generated by `historyArb`.
 */
const historyArb: fc.Arbitrary<SnippetHistory> = fc.record({
  isUndefined: fc.boolean(),
  maxMode: fc.constantFrom("default" as const, "explicit" as const),
  max: fc.integer({ min: -5, max: 300 }),
  parts: fc.array(partArb, { minLength: 0, maxLength: 16 }),
});

const truncateHistoryArb: fc.Arbitrary<TruncateHistory> = fc.record({
  segments: fc.array(fc.oneof(safeTextArb, fc.constantFrom(...ASTRAL_SAMPLES)), { minLength: 0, maxLength: 8 }),
  max: fc.integer({ min: -5, max: 30 }),
});

function formatNumericEntity(part: Extract<DocPart, { kind: "numeric" }>): string {
  if (!part.hex) return `&#${part.code};`;
  const digits = part.code.toString(16);
  const formatted = part.upperHex ? digits.toUpperCase() : digits;
  return `&#${part.upperX ? "X" : "x"}${formatted};`;
}

/** Render an AST node into the HTML string handed to production `snippet`. */
function renderPart(part: DocPart): string {
  switch (part.kind) {
    case "text":
      return part.value;
    case "repeat":
      return part.char.repeat(part.count);
    case "emoji":
      return part.value;
    case "ws":
      return part.value;
    case "named":
      return `&${part.upper ? part.name.toUpperCase() : part.name};`;
    case "numeric":
      return formatNumericEntity(part);
    case "hiddenBlock": {
      const t = part.upper ? part.tag.toUpperCase() : part.tag;
      return `<${t}${part.attrs}>${part.body}</${t}>`;
    }
    case "breakTag":
      return part.form;
    case "inlineTag": {
      const t = part.upper ? part.tag.toUpperCase() : part.tag;
      return `<${t}>${part.content}</${t}>`;
    }
  }
}

function resolveHistory(history: SnippetHistory): SnippetPlan {
  return {
    html: history.isUndefined ? undefined : history.parts.map(renderPart).join(""),
    max: history.maxMode === "default" ? undefined : history.max,
    parts: history.parts,
    isUndefined: history.isUndefined,
  };
}

function isValidUnicodeScalar(code: number): boolean {
  return Number.isInteger(code) && code >= 0 && code <= 0x10ffff && (code < 0xd800 || code > 0xdfff);
}

/** Independent whole-code-point prefix within `budget` UTF-16 code units. */
function expectedPrefix(plain: string, budget: number): string {
  if (budget <= 0) return "";
  let prefix = "";
  for (const cp of plain) {
    if (prefix.length + cp.length > budget) break;
    prefix += cp;
  }
  return prefix;
}

/**
 * Independent AST model: computes the expected summary straight from the
 * structured nodes and Unicode code points, never running HTML regexes or
 * calling `convex/lib/parse.ts`.
 */
function expectedSummary(plan: SnippetPlan): string | undefined {
  if (plan.isUndefined) return undefined;
  const effectiveMax = plan.max ?? DEFAULT_MAX;
  if (effectiveMax <= 0) return undefined;

  const chunks: string[] = [];
  for (const part of plan.parts) {
    switch (part.kind) {
      case "text":
        chunks.push(part.value);
        break;
      case "repeat":
        chunks.push(part.char.repeat(part.count));
        break;
      case "emoji":
        chunks.push(part.value);
        break;
      case "ws":
        chunks.push(part.value);
        break;
      case "named": {
        const mapped = KNOWN_NAMED_ENTITIES.get(part.name.toLowerCase());
        chunks.push(mapped ?? `&${part.upper ? part.name.toUpperCase() : part.name};`);
        break;
      }
      case "numeric":
        chunks.push(isValidUnicodeScalar(part.code) ? String.fromCodePoint(part.code) : formatNumericEntity(part));
        break;
      case "hiddenBlock":
        chunks.push(" ");
        break;
      case "breakTag":
        chunks.push("\n");
        break;
      case "inlineTag":
        chunks.push(" ", part.content, " ");
        break;
    }
  }

  // Collapse lines independently of regex tag stripping: each line trims and
  // collapses horizontal ASCII whitespace, then non-empty lines join with " ".
  const raw = chunks.join("");
  const lines = raw
    .split("\n")
    .map((line) => line.replace(/[ \t\f\v\r]+/g, " ").trim())
    .filter((line) => line.length > 0);
  const plain = lines.join(" ");
  if (plain.length === 0) return undefined;
  if (plain.length <= effectiveMax) return plain;
  return `${expectedPrefix(plain, effectiveMax - 1).trimEnd()}…`;
}

function hasLoneSurrogate(s: string): boolean {
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = i + 1 < s.length ? s.charCodeAt(i + 1) : 0;
      if (next < 0xdc00 || next > 0xdfff) return true;
      i++;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      return true;
    }
  }
  return false;
}

function callSnippetSafely(html: string | undefined, max: number | undefined): SnippetObservation {
  try {
    const value = max === undefined ? snippet(html) : snippet(html, max);
    return { ok: true, value };
  } catch (err) {
    const e = err as Error;
    return { ok: false, error: `${e.name}: ${e.message}` };
  }
}

function callTruncateSafely(input: string, max: number): TruncateObservation {
  try {
    return { ok: true, value: truncate(input, max) };
  } catch (err) {
    const e = err as Error;
    return { ok: false, error: `${e.name}: ${e.message}` };
  }
}

function readResult(trace: ReadonlyArray<Observation>): SnippetObservation {
  const entry = trace.find((o) => o.checkpoint === "result");
  return entry?.value as SnippetObservation;
}

const FIXED_SEEDS = [20261207] as const;

// ---------------------------------------------------------------------------
// Law 1: No throw on untrusted show notes
// ---------------------------------------------------------------------------

oracleProperty({
  id: "snippet.no-throw",
  owns: ["convex/lib/parse.ts#snippet"],
  law: {
    statement:
      "For every HTML string or undefined (including out-of-range and surrogate numeric entities) and every integer max (or default 280), snippet returns a string or undefined without throwing.",
    authority:
      "convex/lib/parse.ts:221 (return type string | undefined, invoked unguarded by parseFeed in convex/lib/feedParser.ts:187,195,227,235)",
    limits: "Does not cover raw lone surrogates in text nodes or non-integer max values.",
  },
  histories: {
    arbitrary: historyArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: ["out-of-range-decimal", "out-of-range-hex", "surrogate-entity", "undefined-input"],
    constructed: [
      {
        name: "out-of-range-decimal-entity",
        enters: ["out-of-range-decimal"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 80,
          parts: [
            { kind: "text", value: "Note " },
            { kind: "numeric", code: 0x110000, hex: false, upperX: false, upperHex: false },
            { kind: "text", value: " end" },
          ],
        }),
      },
      {
        name: "out-of-range-hex-entity",
        enters: ["out-of-range-hex"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 80,
          parts: [{ kind: "numeric", code: 0x200000, hex: true, upperX: true, upperHex: true }],
        }),
      },
      {
        name: "surrogate-numeric-entity",
        enters: ["surrogate-entity"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 80,
          parts: [{ kind: "numeric", code: 0xd800, hex: false, upperX: false, upperHex: false }],
        }),
      },
      {
        name: "undefined-show-notes",
        enters: ["undefined-input"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: true,
        }),
      },
    ],
  },
  resolve: resolveHistory,
  model: () => ({ mustReturn: true }),
  reached: (plan) => {
    const r: string[] = [];
    if (plan.isUndefined) r.push("undefined-input");
    for (const p of plan.parts) {
      if (p.kind === "numeric") {
        if (p.code > 0x10ffff) r.push(p.hex ? "out-of-range-hex" : "out-of-range-decimal");
        if (p.code >= 0xd800 && p.code <= 0xdfff) r.push("surrogate-entity");
      }
    }
    return r;
  },
  driver: (plan, observe) => {
    observe("result", callSnippetSafely(plan.html, plan.max));
  },
  check: (_plan, trace) => {
    const obs = readResult(trace);
    if (!obs.ok) {
      return violation("result", `snippet threw ${obs.error}`, "no-throw", {
        actual: obs,
        expected: { ok: true },
      });
    }
    if (obs.value !== undefined && typeof obs.value !== "string") {
      return violation("result", `unexpected return type ${typeof obs.value}`, "no-throw", {
        actual: obs.value,
        expected: "string | undefined",
      });
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects thrown RangeError on out-of-range numeric entity",
      law: "no-throw",
      history: { constructed: "out-of-range-decimal-entity" },
      corrupt: () => [{ checkpoint: "result", value: { ok: false, error: "RangeError: Invalid code point 1114112" } }],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 2: Surrogate-safe output
// ---------------------------------------------------------------------------

oracleProperty({
  id: "snippet.surrogate-safe",
  owns: ["convex/lib/parse.ts#snippet"],
  law: {
    statement:
      "For every HTML input free of raw lone surrogates and every integer max (or default 280), whenever snippet returns a string, it contains no lone UTF-16 surrogate.",
    authority:
      "convex/lib/parse.ts:228 ('never splitting an emoji's surrogate pair (Convex rejects lone surrogates)'), tests/feedParser.test.ts:167-174",
    limits: "Input text nodes do not contain raw lone surrogates; tests surrogate entities and truncation boundaries.",
  },
  histories: {
    arbitrary: historyArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: ["surrogate-entity-high", "surrogate-entity-low", "emoji-boundary-cut"],
    constructed: [
      {
        name: "high-surrogate-entity",
        enters: ["surrogate-entity-high"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 80,
          parts: [
            { kind: "text", value: "Note " },
            { kind: "numeric", code: 0xd800, hex: false, upperX: false, upperHex: false },
            { kind: "text", value: " end" },
          ],
        }),
      },
      {
        name: "low-surrogate-entity",
        enters: ["surrogate-entity-low"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 80,
          parts: [{ kind: "numeric", code: 0xdfff, hex: true, upperX: false, upperHex: true }],
        }),
      },
      {
        name: "emoji-cut-at-280",
        enters: ["emoji-boundary-cut"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "default",
          max: 280,
          parts: [
            { kind: "repeat", char: "a", count: 278 },
            { kind: "emoji", value: "🎙️" },
            { kind: "text", value: " and more" },
          ],
        }),
      },
    ],
  },
  resolve: resolveHistory,
  model: () => ({ surrogateSafe: true }),
  reached: (plan) => {
    const r: string[] = [];
    for (const p of plan.parts) {
      if (p.kind === "numeric") {
        if (p.code >= 0xd800 && p.code <= 0xdbff) r.push("surrogate-entity-high");
        if (p.code >= 0xdc00 && p.code <= 0xdfff) r.push("surrogate-entity-low");
      }
    }
    const exp = expectedSummary(plan);
    const effectiveMax = plan.max ?? DEFAULT_MAX;
    if (
      exp !== undefined &&
      effectiveMax > 1 &&
      plan.parts.some((p) => p.kind === "emoji" || (p.kind === "repeat" && p.char === "🎙")) &&
      exp.endsWith("…")
    ) {
      r.push("emoji-boundary-cut");
    }
    return r;
  },
  driver: (plan, observe) => {
    observe("result", callSnippetSafely(plan.html, plan.max));
  },
  check: (_plan, trace) => {
    const obs = readResult(trace);
    if (!obs.ok) {
      return violation("result", `snippet threw ${obs.error}`, "surrogate-safe", {
        actual: obs,
        expected: { ok: true },
      });
    }
    if (typeof obs.value === "string" && hasLoneSurrogate(obs.value)) {
      return violation("result", "returned string contains a lone UTF-16 surrogate", "surrogate-safe", {
        actual: obs.value,
        expected: "string without lone surrogates",
      });
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects lone high surrogate from entity or bad slice",
      law: "surrogate-safe",
      history: { constructed: "high-surrogate-entity" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: "Note \ud800 end" } }],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 3: Length bound, exact-fit preservation, single-line normalization, and idempotence
// ---------------------------------------------------------------------------

oracleProperty({
  id: "snippet.bounds-and-idempotence",
  owns: ["convex/lib/parse.ts#snippet"],
  law: {
    statement:
      "For every HTML input and integer max (or default 280), snippet returns undefined when max <= 0 or visible text is empty; otherwise a trimmed single-line string of length <= effectiveMax (unchanged when within budget, ending with '…' when truncated), and reparsing any returned summary containing no '<', '>', or '&' with the same max returns it unchanged.",
    authority:
      "docs/api.md:88 ('summary? (plain text, ≤280 chars)'), convex/lib/parse.ts:221-233, tests/feedParser.test.ts:91,167-174; Decision by Mike Cann (GitHub mikecann), 2026-12-07: non-positive max returns undefined",
    limits: "Idempotence applies only when the returned summary has no literal '<', '>', or '&' (which HTML parsing would interpret on a second pass).",
  },
  histories: {
    arbitrary: historyArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: ["non-positive-max", "empty-visible", "exact-fit", "truncated", "default-max-280", "idempotent"],
    constructed: [
      {
        name: "zero-max-budget",
        enters: ["non-positive-max"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 0,
          parts: [{ kind: "text", value: "hello world" }],
        }),
      },
      {
        name: "negative-max-budget",
        enters: ["non-positive-max"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: -3,
          parts: [{ kind: "text", value: "hello world" }],
        }),
      },
      {
        name: "only-script-and-whitespace",
        enters: ["empty-visible"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 50,
          parts: [
            { kind: "hiddenBlock", tag: "script", upper: false, attrs: "", body: "secret()" },
            { kind: "ws", value: "\n\n" },
          ],
        }),
      },
      {
        name: "exact-280-fit-default-max",
        enters: ["exact-fit", "default-max-280", "idempotent"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "default",
          max: 280,
          parts: [{ kind: "repeat", char: "a", count: 280 }],
        }),
      },
      {
        name: "over-280-truncated-default-max",
        enters: ["truncated", "default-max-280", "idempotent"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "default",
          max: 280,
          parts: [
            { kind: "repeat", char: "a", count: 279 },
            { kind: "text", value: "bc" },
          ],
        }),
      },
    ],
  },
  resolve: resolveHistory,
  model: (plan) => {
    const expected = expectedSummary(plan);
    const effectiveMax = plan.max ?? DEFAULT_MAX;
    return {
      effectiveMax,
      expected,
    };
  },
  reached: (plan, _trace, expected) => {
    const r: string[] = [];
    if (expected.effectiveMax <= 0 && !plan.isUndefined) r.push("non-positive-max");
    if (expected.effectiveMax > 0 && expected.expected === undefined && !plan.isUndefined) r.push("empty-visible");
    if (plan.max === undefined) r.push("default-max-280");
    if (expected.expected !== undefined) {
      if (expected.expected.length === expected.effectiveMax && !expected.expected.endsWith("…")) r.push("exact-fit");
      if (expected.expected.endsWith("…")) r.push("truncated");
      if (!/[<>&]/.test(expected.expected)) r.push("idempotent");
    }
    return r;
  },
  driver: (plan, observe) => {
    const first = callSnippetSafely(plan.html, plan.max);
    if (first.ok && typeof first.value === "string" && !/[<>&]/.test(first.value)) {
      const second = callSnippetSafely(first.value, plan.max);
      observe("idempotence", { first, secondChecked: true, second } satisfies IdempotenceObservation);
    } else {
      observe("idempotence", { first, secondChecked: false } satisfies IdempotenceObservation);
    }
  },
  check: (_plan, trace, expected) => {
    const obs = trace.find((o) => o.checkpoint === "idempotence")?.value as IdempotenceObservation;
    if (!obs.first.ok) {
      return violation("idempotence", `snippet threw ${obs.first.error}`, "bounds-and-idempotence", {
        actual: obs.first,
        expected: { ok: true },
      });
    }
    const val = obs.first.value;
    if (expected.expected === undefined) {
      return differs("idempotence", "bounds-and-idempotence", val, undefined, "expected undefined for empty or non-positive budget") ?? pass;
    }
    if (typeof val !== "string" || val.length === 0) {
      return violation("idempotence", "expected non-empty summary string", "bounds-and-idempotence", {
        actual: val,
        expected: "non-empty string",
      });
    }
    if (val.length > expected.effectiveMax) {
      return violation("idempotence", `length ${val.length} exceeds max ${expected.effectiveMax}`, "bounds-and-idempotence", {
        actual: val.length,
        expected: `<= ${expected.effectiveMax}`,
      });
    }
    if (/[\r\n]/.test(val) || val !== val.trim()) {
      return violation("idempotence", "summary is not trimmed single-line text", "bounds-and-idempotence", {
        actual: val,
        expected: "trimmed single-line string",
      });
    }
    const exactMatch = differs("idempotence", "bounds-and-idempotence", val, expected.expected, "summary did not match expected fit/truncation");
    if (exactMatch) return exactMatch;
    if (obs.secondChecked) {
      if (!obs.second?.ok) {
        return violation("idempotence", `re-calling snippet threw ${obs.second?.error}`, "bounds-and-idempotence");
      }
      const idemp = differs("idempotence", "bounds-and-idempotence", obs.second.value, val, "snippet was not idempotent on plain output");
      if (idemp) return idemp;
    }
    return pass;
  },
  calibrations: [
    {
      name: "rejects non-undefined result when max <= 0",
      law: "bounds-and-idempotence",
      history: { constructed: "zero-max-budget" },
      corrupt: () => [
        {
          checkpoint: "idempotence",
          value: { first: { ok: true, value: "hell…" }, secondChecked: false } satisfies IdempotenceObservation,
        },
      ],
    },
    {
      name: "rejects length exceeding max",
      law: "bounds-and-idempotence",
      history: { constructed: "over-280-truncated-default-max" },
      corrupt: () => [
        {
          checkpoint: "idempotence",
          value: { first: { ok: true, value: "a".repeat(281) }, secondChecked: false } satisfies IdempotenceObservation,
        },
      ],
    },
    {
      name: "rejects non-idempotent second pass",
      law: "bounds-and-idempotence",
      history: { constructed: "exact-280-fit-default-max" },
      corrupt: () => [
        {
          checkpoint: "idempotence",
          value: {
            first: { ok: true, value: "a".repeat(280) },
            secondChecked: true,
            second: { ok: true, value: "a".repeat(279) + "…" },
          } satisfies IdempotenceObservation,
        },
      ],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 4: HTML stripping, entity decoding, and exact summary equivalence
// ---------------------------------------------------------------------------

oracleProperty({
  id: "snippet.html-and-entities",
  owns: ["convex/lib/parse.ts#snippet"],
  law: {
    statement:
      "For every HTML document of text, script/style blocks, HTML tags, named entities, and decimal/hex numeric entities, snippet(html, max) equals the independent AST model's summary: script/style bodies and tags stripped, known named entities and valid Unicode scalar numeric entities (0..0x10FFFF excluding surrogates) decoded, unknown/out-of-range/surrogate entities kept literal, whitespace collapsed, and truncated surrogate-safely with '…'.",
    authority:
      "docs/api.md:88, convex/lib/parse.ts:183-233, tests/feedParser.test.ts:91,167-174; Decision by Mike Cann (GitHub mikecann), 2026-12-07: keep invalid/surrogate numeric entities literal and return undefined when max <= 0",
    limits: "Does not cover raw lone surrogates in text nodes, unclosed HTML tags, or non-integer max values.",
  },
  histories: {
    arbitrary: historyArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: [
      "all-named-entities",
      "unknown-named-entity",
      "inherited-name-entity",
      "script-block",
      "style-block",
      "break-tags",
      "valid-numeric-dec",
      "valid-numeric-hex",
      "max-unicode-scalar",
      "invalid-numeric-entity",
      "surrogate-numeric-entity",
      "trailing-space-before-cut",
      "exact-fit-no-ellipsis",
      "high-surrogate-min-cut",
      "high-surrogate-max-cut",
      "exact-max-1",
    ],
    constructed: [
      {
        name: "every-supported-named-entity",
        enters: ["all-named-entities"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 200,
          parts: ALL_NAMED_KEYS.map((name, i) => ({
            kind: "named" as const,
            name,
            upper: i % 2 === 1,
          })),
        }),
      },
      {
        name: "unknown-named-entity-literal",
        enters: ["unknown-named-entity"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 80,
          parts: [
            { kind: "text", value: "Keep " },
            { kind: "named", name: "foo", upper: false },
            { kind: "text", value: " here" },
          ],
        }),
      },
      {
        // Unknown like `&foo;`, but a plain-object table has an answer for each.
        name: "inherited-object-names-literal",
        enters: ["unknown-named-entity", "inherited-name-entity"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 200,
          parts: [
            { kind: "named", name: "constructor", upper: true },
            { kind: "ws", value: " " },
            ...INHERITED_NAMES.flatMap((name): DocPart[] => [
              { kind: "named", name, upper: false },
              { kind: "ws", value: " " },
            ]),
          ],
        }),
      },
      {
        name: "script-and-style-stripped",
        enters: ["script-block", "style-block"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 120,
          parts: [
            { kind: "text", value: "Intro" },
            { kind: "hiddenBlock", tag: "script", upper: true, attrs: ' type="text/javascript"', body: "alert(1)" },
            { kind: "text", value: "Mid" },
            { kind: "hiddenBlock", tag: "style", upper: false, attrs: ' media="screen"', body: "p{color:red}" },
            { kind: "text", value: "End" },
          ],
        }),
      },
      {
        name: "break-tags-join-lines",
        enters: ["break-tags"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 120,
          parts: [
            { kind: "inlineTag", tag: "p", upper: false, content: "One" },
            { kind: "breakTag", form: "<br />" },
            { kind: "text", value: "Two" },
            { kind: "breakTag", form: "</p>" },
            { kind: "text", value: "Three" },
            { kind: "breakTag", form: "</li>" },
            { kind: "text", value: "Four" },
          ],
        }),
      },
      {
        name: "numeric-entities-valid-boundary-and-invalid",
        enters: [
          "valid-numeric-dec",
          "valid-numeric-hex",
          "max-unicode-scalar",
          "invalid-numeric-entity",
          "surrogate-numeric-entity",
        ],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 200,
          parts: [
            { kind: "numeric", code: 65, hex: false, upperX: false, upperHex: false },
            { kind: "ws", value: " " },
            { kind: "numeric", code: 0x10ffff, hex: true, upperX: false, upperHex: true },
            { kind: "ws", value: " " },
            { kind: "numeric", code: 0x110000, hex: false, upperX: false, upperHex: false },
            { kind: "ws", value: " " },
            { kind: "numeric", code: 0xd800, hex: true, upperX: true, upperHex: true },
          ],
        }),
      },
      {
        name: "trailing-space-trimmed-before-ellipsis",
        enters: ["trailing-space-before-cut"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 6,
          parts: [{ kind: "text", value: "abcd efgh" }],
        }),
      },
      {
        name: "exact-fit-keeps-full-text",
        enters: ["exact-fit-no-ellipsis"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 5,
          parts: [{ kind: "text", value: "hello" }],
        }),
      },
      {
        name: "cut-at-min-high-surrogate-0xd800",
        enters: ["high-surrogate-min-cut"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 4,
          parts: [
            { kind: "text", value: "ab" },
            { kind: "emoji", value: "\uD800\uDC00" },
            { kind: "text", value: "z" },
          ],
        }),
      },
      {
        name: "cut-at-max-high-surrogate-0xdbff",
        enters: ["high-surrogate-max-cut"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 4,
          parts: [
            { kind: "text", value: "ab" },
            { kind: "emoji", value: "\uDBFF\uDFFF" },
            { kind: "text", value: "z" },
          ],
        }),
      },
      {
        name: "single-unit-max-budget",
        enters: ["exact-max-1"],
        build: (base): SnippetHistory => ({
          ...base,
          isUndefined: false,
          maxMode: "explicit",
          max: 1,
          parts: [{ kind: "text", value: "hello" }],
        }),
      },
    ],
  },
  resolve: resolveHistory,
  model: (plan) => expectedSummary(plan),
  reached: (plan) => {
    const r: string[] = [];
    const seenNamed = new Set<string>();
    for (const p of plan.parts) {
      if (p.kind === "named") {
        const lower = p.name.toLowerCase();
        if (KNOWN_NAMED_ENTITIES.has(lower)) seenNamed.add(lower);
        else r.push("unknown-named-entity");
        if ((INHERITED_NAMES as ReadonlyArray<string>).includes(p.name)) r.push("inherited-name-entity");
      } else if (p.kind === "hiddenBlock") {
        r.push(p.tag === "script" ? "script-block" : "style-block");
      } else if (p.kind === "breakTag") {
        r.push("break-tags");
      } else if (p.kind === "numeric") {
        if (p.code === 0x10ffff) r.push("max-unicode-scalar");
        if (p.code > 0x10ffff) r.push("invalid-numeric-entity");
        else if (p.code >= 0xd800 && p.code <= 0xdfff) r.push("surrogate-numeric-entity");
        else r.push(p.hex ? "valid-numeric-hex" : "valid-numeric-dec");
      }
    }
    if (seenNamed.size === ALL_NAMED_KEYS.length) r.push("all-named-entities");
    const effectiveMax = plan.max ?? DEFAULT_MAX;
    const exp = expectedSummary(plan);
    if (effectiveMax === 1 && !plan.isUndefined && exp === "…") r.push("exact-max-1");
    if (effectiveMax === 5 && !plan.isUndefined && exp === "hello") r.push("exact-fit-no-ellipsis");
    if (
      effectiveMax === 6 &&
      !plan.isUndefined &&
      plan.parts.length === 1 &&
      plan.parts[0]?.kind === "text" &&
      plan.parts[0].value === "abcd efgh"
    ) {
      r.push("trailing-space-before-cut");
    }
    if (effectiveMax === 4 && !plan.isUndefined && exp === "ab…") {
      if (plan.parts.some((p) => p.kind === "emoji" && p.value === "\uD800\uDC00")) r.push("high-surrogate-min-cut");
      if (plan.parts.some((p) => p.kind === "emoji" && p.value === "\uDBFF\uDFFF")) r.push("high-surrogate-max-cut");
    }
    return r;
  },
  driver: (plan, observe) => {
    observe("result", callSnippetSafely(plan.html, plan.max));
  },
  check: (_plan, trace, expected) => {
    const obs = readResult(trace);
    return differs("result", "html-and-entities", obs, { ok: true, value: expected }) ?? pass;
  },
  calibrations: [
    {
      name: "rejects keeping script body in output",
      law: "html-and-entities",
      history: { constructed: "script-and-style-stripped" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: "Intro alert(1) Mid End" } }],
    },
    {
      name: "rejects an inherited object member decoded in place of an unknown name",
      law: "html-and-entities",
      history: { constructed: "inherited-object-names-literal" },
      // What a plain-object table returns: `Object` itself, printed, for either case of the name.
      corrupt: (_trace, plan) => [
        {
          checkpoint: "result",
          value: { ok: true, value: expectedSummary(plan)?.replace(/&constructor;/gi, "function Object() { [native code] }") },
        },
      ],
    },
    {
      name: "rejects leaving trailing space before ellipsis",
      law: "html-and-entities",
      history: { constructed: "trailing-space-trimmed-before-ellipsis" },
      corrupt: () => [{ checkpoint: "result", value: { ok: true, value: "abcd …" } }],
    },
  ],
});

// ---------------------------------------------------------------------------
// Law 5: Direct `truncate` prefix and boundary contract
// ---------------------------------------------------------------------------

oracleProperty({
  id: "snippet.truncate",
  owns: ["convex/lib/parse.ts#truncate"],
  work: { ratio: 1.0 },
  law: {
    statement:
      "For every surrogate-free string s and integer max, truncate(s, max) returns '' immediately when max <= 0, s unchanged when s.length <= max, and otherwise the longest whole-code-point prefix of s whose UTF-16 length is at most max.",
    authority:
      "convex/lib/parse.ts:228-233, tests/feedParser.test.ts:172-173; Decision by Mike Cann (GitHub mikecann), 2026-12-07: non-positive max returns ''",
    limits: "Input strings contain valid Unicode scalar values (no raw lone surrogates) and integer max values.",
  },
  histories: {
    arbitrary: truncateHistoryArb,
    runs: 100,
    fixedSeeds: FIXED_SEEDS,
    states: [
      "negative-max",
      "zero-max",
      "shorter-than-max",
      "exact-length-max",
      "surrogate-min-boundary",
      "surrogate-max-boundary",
    ],
    constructed: [
      {
        name: "truncate-negative-max",
        enters: ["negative-max"],
        build: (base): TruncateHistory => ({
          ...base,
          segments: ["hello world"],
          max: -1,
        }),
      },
      {
        name: "truncate-zero-max",
        enters: ["zero-max"],
        build: (base): TruncateHistory => ({
          ...base,
          segments: ["hello world"],
          max: 0,
        }),
      },
      {
        name: "truncate-shorter-than-max",
        enters: ["shorter-than-max"],
        build: (base): TruncateHistory => ({
          ...base,
          segments: ["ab", "🎙"],
          max: 10,
        }),
      },
      {
        name: "truncate-exact-length-max",
        enters: ["exact-length-max"],
        build: (base): TruncateHistory => ({
          ...base,
          segments: ["ab", "🎙"],
          max: 4,
        }),
      },
      {
        name: "truncate-min-high-surrogate",
        enters: ["surrogate-min-boundary"],
        build: (base): TruncateHistory => ({
          ...base,
          segments: ["ab", "\uD800\uDC00", "z"],
          max: 3,
        }),
      },
      {
        name: "truncate-max-high-surrogate",
        enters: ["surrogate-max-boundary"],
        build: (base): TruncateHistory => ({
          ...base,
          segments: ["ab", "\uDBFF\uDFFF", "z"],
          max: 3,
        }),
      },
    ],
  },
  resolve: (history): TruncatePlan => ({
    input: history.segments.join(""),
    max: history.max,
  }),
  model: (plan) => expectedPrefix(plan.input, plan.max),
  reached: (plan) => {
    const r: string[] = [];
    if (plan.max < 0 && plan.input.length > 0) r.push("negative-max");
    if (plan.max === 0 && plan.input.length > 0) r.push("zero-max");
    if (plan.max > 0 && plan.input.length < plan.max) r.push("shorter-than-max");
    if (plan.max > 0 && plan.input.length === plan.max) r.push("exact-length-max");
    if (plan.max === 3 && plan.input === "ab\uD800\uDC00z") r.push("surrogate-min-boundary");
    if (plan.max === 3 && plan.input === "ab\uDBFF\uDFFFz") r.push("surrogate-max-boundary");
    return r;
  },
  driver: (plan, observe) => {
    observe("truncate", callTruncateSafely(plan.input, plan.max));
  },
  check: (_plan, trace, expected) => {
    const obs = trace.find((o) => o.checkpoint === "truncate")?.value as TruncateObservation;
    return differs("truncate", "truncate-prefix", obs, { ok: true, value: expected }) ?? pass;
  },
  calibrations: [
    {
      name: "rejects slicing from end when max is negative",
      law: "truncate-prefix",
      history: { constructed: "truncate-negative-max" },
      corrupt: () => [{ checkpoint: "truncate", value: { ok: true, value: "hello worl" } }],
    },
    {
      name: "rejects splitting an astral surrogate pair",
      law: "truncate-prefix",
      history: { constructed: "truncate-min-high-surrogate" },
      corrupt: () => [{ checkpoint: "truncate", value: { ok: true, value: "ab\uD800" } }],
    },
  ],
});
