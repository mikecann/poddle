import { XMLParser } from "fast-xml-parser";
import { decodeEntities, parseByteLength, parseDate, parseDuration, parseIntOrUndefined, snippet, stripQuery } from "./parse";

// RSS 2.0 (+ iTunes and Podcasting 2.0 namespaces) and Atom. Pure: no Convex imports.

export type ParsedTranscript = { url: string; type: string; language?: string; rel?: string };

export type ParsedEpisode = {
  guid?: string;
  enclosureUrl: string;
  enclosureType?: string;
  enclosureLength?: number;
  title: string;
  showNotesHtml?: string;
  summary?: string;
  link?: string;
  pubDate?: number;
  duration?: number;
  chaptersUrl?: string;
  chaptersType?: string;
  transcripts: ParsedTranscript[];
  artworkUrl?: string;
  season?: number;
  episodeNumber?: number;
  episodeType?: string;
  explicit?: boolean;
};

export type ParsedFeed = {
  format: "rss" | "atom";
  title: string;
  author?: string;
  description?: string;
  artworkUrl?: string;
  link?: string;
  language?: string;
  /** `itunes:new-feed-url`: the publisher moved the feed. */
  newFeedUrl?: string;
  /** Newest first. Items without an audio enclosure are dropped. */
  episodes: ParsedEpisode[];
};

export class FeedParseError extends Error {}

const ARRAY_TAGS = new Set([
  "item",
  "entry",
  "link",
  "podcast:transcript",
  "enclosure",
  "media:content",
  "itunes:category",
  "category",
  "atom:link",
]);

const PARSER_OPTIONS = {
  ignoreAttributes: false,
  attributeNamePrefix: "@_",
  parseTagValue: false,
  parseAttributeValue: false,
  trimValues: true,
  processEntities: true,
  htmlEntities: true,
  isArray: (name: string) => ARRAY_TAGS.has(name),
};
const parser = new XMLParser(PARSER_OPTIONS);

/** Elements read as text: a title's words, or the HTML of notes and descriptions. */
const TITLE_ELEMENTS = new Set(["title", "itunes:title"]);
const TEXT_ELEMENTS = new Set([...TITLE_ELEMENTS, "description", "content:encoded", "content", "summary", "subtitle", "itunes:summary", "itunes:subtitle"]);

/** The same parse, but each text element comes back as the source between its tags, untouched. */
const rawTextParser = new XMLParser({ ...PARSER_OPTIONS, stopNodes: [...TEXT_ELEMENTS].map((name) => `*.${name}`) });

type Node = Record<string, unknown>;

function asNode(x: unknown): Node | undefined {
  if (Array.isArray(x)) return asNode(x[0]);
  return x && typeof x === "object" ? (x as Node) : undefined;
}

function asArray(x: unknown): unknown[] {
  if (x === undefined || x === null) return [];
  return Array.isArray(x) ? x : [x];
}

/** Text content of an element whether it parsed as a string or as {#text, @_attrs}. */
function text(x: unknown): string | undefined {
  if (Array.isArray(x)) {
    for (const item of x) {
      const t = text(item);
      if (t) return t;
    }
    return undefined;
  }
  if (typeof x === "string") return x.trim() || undefined;
  if (typeof x === "number" || typeof x === "boolean") return String(x);
  const n = asNode(x);
  if (n && "#text" in n) return text(n["#text"]);
  return undefined;
}

/** Child elements, that is: not its text, its attributes or a processing instruction (`?name`). Comments leave nothing behind. */
const hasChildElements = (x: unknown) => typeof x === "object" && x !== null && Object.keys(x).some((key) => key !== "#text" && !key.startsWith("@_") && !key.startsWith("?"));

/**
 * Markup a publisher wrote straight into a text element (`<title>Hello <b>World</b></title>`,
 * Atom's `type="xhtml"`) parses as child elements and loses its place among the words. Each such
 * element is put back from its source, which `findRaw` reads at the same place in a parse that
 * kept it. Everything that parsed as plain text is left exactly as it was.
 */
function restoreInlineMarkup(node: unknown, findRaw: () => unknown): void {
  if (Array.isArray(node)) return node.forEach((child, i) => restoreInlineMarkup(child, () => asArray(findRaw())[i]));
  if (typeof node !== "object" || node === null) return;
  for (const [key, value] of Object.entries(node)) {
    const findRawChild = () => (findRaw() as Node | undefined)?.[key];
    if (!TEXT_ELEMENTS.has(key)) {
      restoreInlineMarkup(value, findRawChild);
      continue;
    }
    const elements = asArray(value);
    if (!elements.some(hasChildElements)) continue;
    const restored = elements.map((element, i) => {
      if (!hasChildElements(element)) return element;
      const source = asArray(findRawChild())[i];
      const raw = text(source);
      if (raw === undefined) return element;
      const holds = TITLE_ELEMENTS.has(key) ? "words" : attr(source, "type")?.toLowerCase() === "xhtml" ? "xhtml" : "html";
      const read = readInlineMarkup(raw, holds);
      return read === null ? element : read;
    });
    (node as Node)[key] = Array.isArray(value) ? restored : restored[0];
  }
}

/** What opens with these closes with these. Anything else that opens with `<` is a tag. */
const NOT_TAGS = [
  { open: "<!--", close: "-->" },
  { open: "<![CDATA[", close: "]]>" },
  { open: "<?", close: "?>" },
];
/** A tag from its `<` to its `>`, quoted attribute values and all. */
const TAG = /<(?:[^>"']|"[^"]*"|'[^']*')*>/y;

const escapeMarkup = (s: string) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

/**
 * A text element's source, read as what it holds:
 * - `words`: a title. The tags go and their words stay.
 * - `html`: escaped HTML with tags written among it. The tags stay, and the text round them
 *   decodes exactly as it would with no tags there.
 * - `xhtml`: Atom's inline XHTML, which already is the HTML it means, kept as written.
 * Comments and processing instructions go, and CDATA is text, in all three.
 *
 * One pass from start to end: each `<` is followed to its close, and the first one that has no
 * close ends the reading with `null`, as this isn't the source it was taken for.
 */
function readInlineMarkup(raw: string, holds: "words" | "html" | "xhtml"): string | undefined | null {
  let kept = "";
  let from = 0;
  for (let open = raw.indexOf("<"); open >= 0; open = raw.indexOf("<", from)) {
    kept += raw.slice(from, open);
    const other = NOT_TAGS.find((kind) => raw.startsWith(kind.open, open));
    if (other) {
      const close = raw.indexOf(other.close, open + other.open.length);
      if (close < 0) return null;
      if (other.open === "<![CDATA[") kept += escapeMarkup(raw.slice(open + other.open.length, close));
      from = close + other.close.length;
      continue;
    }
    TAG.lastIndex = open;
    if (!TAG.test(raw)) return null;
    from = TAG.lastIndex;
    const tag = raw.slice(open, from);
    if (holds !== "words") kept += holds === "xhtml" ? tag : escapeMarkup(tag);
  }
  kept += raw.slice(from);
  if (holds === "xhtml") return kept;
  // Now text with entities and nothing else, which the parser decodes as it does any other text.
  return text((parser.parse(`<t>${kept}</t>`) as Node).t);
}

function attr(x: unknown, name: string): string | undefined {
  const n = asNode(x);
  const val = n?.[`@_${name}`];
  return typeof val === "string" && val.trim() ? val.trim() : undefined;
}

const OTHER_TYPE = /^(image|text)\/|^application\/(pdf|zip|gzip|epub|json|xml)\b|\+(json|xml)$/i;
const MEDIA_FILE = /\.(mp3|m4a|m4b|aac|ogg|oga|opus|wav|flac|mp4|m4v|mov|webm)$/i;

/** A media type without its parameters: the `audio/mpeg` of `audio/mpeg; codecs=mp3`. */
const readEssence = (type: string) => type.split(";")[0]!.trim();

/** A URL's path alone: no host, no query, no fragment. */
function readPath(url: string): string {
  try {
    return new URL(url, "https://feed.invalid/").pathname;
  } catch {
    return stripQuery(url) ?? "";
  }
}

/**
 * What has always counted as playable, and so is always the first choice: a type that says audio
 * or video, or with no type at all a file name ending the URL.
 */
function isAudioOrVideo(type: string | undefined, url: string): boolean {
  if (type) return /^(audio|video)\/|octet-stream|x-m4a|mpeg/i.test(readEssence(type));
  return /\.(mp3|m4a|aac|ogg|opus|wav|flac|mp4|m4v|mov)(\?|$)/i.test(url);
}

/**
 * Worth playing when nothing surely playable is there. A type that says something else (an
 * image, a page, a PDF) never is, whatever the URL looks like. Otherwise a media file's extension
 * on the URL's path is. When that doesn't say either, `ifUnclear`.
 */
function isPossiblyAudioOrVideo(type: string | undefined, url: string, ifUnclear: boolean): boolean {
  if (type && OTHER_TYPE.test(readEssence(type))) return false;
  return MEDIA_FILE.test(readPath(url)) || ifUnclear;
}

type Enclosure = { node: unknown; url: string; type: string | undefined };

/** The first enclosure that is surely playable. Only when there is none, the first that may be. */
function findPlayable(nodes: unknown[], urlAttribute: "url" | "href", ifUnclear: boolean): Enclosure | undefined {
  const enclosures = nodes.flatMap((node): Enclosure[] => {
    const url = attr(node, urlAttribute);
    return url ? [{ node, url, type: attr(node, "type") }] : [];
  });
  return enclosures.find((e) => isAudioOrVideo(e.type, e.url)) ?? enclosures.find((e) => isPossiblyAudioOrVideo(e.type, e.url, ifUnclear));
}

function parseExplicit(raw: string | undefined): boolean | undefined {
  if (!raw) return undefined;
  const s = raw.toLowerCase();
  if (["yes", "true", "explicit"].includes(s)) return true;
  if (["no", "false", "clean"].includes(s)) return false;
  return undefined;
}

function resolveUrl(url: string | undefined, base: string | undefined): string | undefined {
  if (!url) return undefined;
  try {
    return new URL(url, base).toString();
  } catch {
    return url;
  }
}

export function parseFeed(xml: string, feedUrl?: string): ParsedFeed {
  let doc: Node;
  try {
    doc = parser.parse(xml) as Node;
  } catch (e) {
    throw new FeedParseError(`Not valid XML: ${(e as Error).message}`);
  }
  let raw: unknown;
  try {
    // A feed that declares entities of its own is left as first read: an element's source can't be decoded apart from them.
    if (!xml.includes("<!ENTITY")) restoreInlineMarkup(doc, () => (raw ??= rawTextParser.parse(xml)));
  } catch {
    // The raw read refuses a feed cut off inside such an element, which the parse above takes: keep that parse.
  }
  const rss = asNode(doc.rss) ?? asNode(doc["rdf:RDF"]);
  if (rss) return parseRss(rss, feedUrl);
  const atom = asNode(doc.feed);
  if (atom) return parseAtom(atom, feedUrl);
  throw new FeedParseError("Not an RSS or Atom feed");
}

function parseRss(rss: Node, feedUrl?: string): ParsedFeed {
  const channel = asNode(rss.channel);
  if (!channel) throw new FeedParseError("RSS feed has no <channel>");
  const items = asArray(channel.item ?? rss.item);
  const feedArtwork =
    attr(channel["itunes:image"], "href") ?? text(asNode(channel.image)?.url) ?? attr(channel["media:thumbnail"], "url");
  const channelLink = asArray(channel.link)
    .map((l) => text(l) ?? attr(l, "href"))
    .find((l) => l && /^https?:/i.test(l));

  const episodes: ParsedEpisode[] = [];
  for (const raw of items) {
    const item = asNode(raw);
    if (!item) continue;
    const ep = parseRssItem(item, feedUrl);
    if (ep) episodes.push(ep);
  }
  return {
    format: "rss",
    title: text(channel.title) ?? text(channel["itunes:title"]) ?? "Untitled podcast",
    author: text(channel["itunes:author"]) ?? text(channel["managingEditor"]) ?? text(asNode(channel["itunes:owner"])?.["itunes:name"]),
    description: text(channel.description) ?? text(channel["itunes:summary"]),
    artworkUrl: resolveUrl(feedArtwork, feedUrl),
    link: channelLink,
    language: text(channel.language),
    newFeedUrl: text(channel["itunes:new-feed-url"]),
    episodes: sortAndDedupe(episodes),
  };
}

function parseRssItem(item: Node, feedUrl?: string): ParsedEpisode | undefined {
  const enclosure = findPlayable([...asArray(item.enclosure), ...asArray(item["media:content"])], "url", false);
  const enclosureUrl = resolveUrl(enclosure?.url, feedUrl);
  if (!enclosure || !enclosureUrl) return undefined;
  const enclosureType = enclosure.type;
  const enclosureLength = parseByteLength(attr(enclosure.node, "length") ?? attr(enclosure.node, "fileSize"));

  const showNotesHtml = text(item["content:encoded"]) ?? text(item.description) ?? text(item["itunes:summary"]);
  const chapters = asNode(item["podcast:chapters"]);
  const title = text(item.title) ?? text(item["itunes:title"]) ?? snippet(showNotesHtml, 80) ?? "Untitled episode";
  return {
    guid: text(item.guid),
    enclosureUrl,
    enclosureType,
    enclosureLength,
    title,
    showNotesHtml,
    summary: snippet(text(item["itunes:subtitle"]) ?? showNotesHtml),
    link: text(item.link),
    pubDate: parseDate(text(item.pubDate) ?? text(item["dc:date"]) ?? text(item.published)),
    duration: parseDuration(text(item["itunes:duration"])),
    chaptersUrl: resolveUrl(attr(chapters, "url"), feedUrl),
    chaptersType: attr(chapters, "type"),
    transcripts: asArray(item["podcast:transcript"]).flatMap((t) => {
      const url = resolveUrl(attr(t, "url"), feedUrl);
      if (!url) return [];
      return [{ url, type: attr(t, "type") ?? "text/plain", language: attr(t, "language"), rel: attr(t, "rel") }];
    }),
    artworkUrl: resolveUrl(attr(item["itunes:image"], "href") ?? attr(item["media:thumbnail"], "url"), feedUrl),
    season: parseIntOrUndefined(text(item["itunes:season"])),
    episodeNumber: parseIntOrUndefined(text(item["itunes:episode"])),
    episodeType: text(item["itunes:episodeType"])?.toLowerCase(),
    explicit: parseExplicit(text(item["itunes:explicit"])),
  };
}

function parseAtom(feed: Node, feedUrl?: string): ParsedFeed {
  const links = asArray(feed.link);
  const alternate = links.find((l) => (attr(l, "rel") ?? "alternate") === "alternate");
  const episodes: ParsedEpisode[] = [];
  for (const raw of asArray(feed.entry)) {
    const entry = asNode(raw);
    if (!entry) continue;
    const entryLinks = asArray(entry.link);
    // An Atom enclosure with nothing to say what it is has always been taken as the audio.
    const enc = findPlayable(
      entryLinks.filter((l) => attr(l, "rel") === "enclosure"),
      "href",
      true,
    )?.node;
    const href = attr(enc, "href");
    if (!href) continue;
    const showNotesHtml = text(entry.content) ?? text(entry.summary);
    const page = entryLinks.find((l) => (attr(l, "rel") ?? "alternate") === "alternate");
    const title = text(entry.title) ?? snippet(showNotesHtml, 80) ?? "Untitled episode";
    episodes.push({
      guid: text(entry.id),
      enclosureUrl: resolveUrl(href, feedUrl)!,
      enclosureType: attr(enc, "type"),
      enclosureLength: parseByteLength(attr(enc, "length")),
      title,
      showNotesHtml,
      summary: snippet(text(entry.summary) ?? showNotesHtml),
      link: resolveUrl(attr(page, "href"), feedUrl),
      pubDate: parseDate(text(entry.published) ?? text(entry.updated)),
      duration: parseDuration(text(entry["itunes:duration"])),
      chaptersUrl: resolveUrl(attr(entry["podcast:chapters"], "url"), feedUrl),
      chaptersType: attr(entry["podcast:chapters"], "type"),
      transcripts: asArray(entry["podcast:transcript"]).flatMap((t) => {
        const url = resolveUrl(attr(t, "url"), feedUrl);
        return url ? [{ url, type: attr(t, "type") ?? "text/plain", language: attr(t, "language"), rel: attr(t, "rel") }] : [];
      }),
      artworkUrl: resolveUrl(attr(entry["itunes:image"], "href"), feedUrl),
    });
  }
  const author = asNode(feed.author);
  return {
    format: "atom",
    title: text(feed.title) ?? "Untitled podcast",
    author: text(author?.name) ?? text(feed["itunes:author"]),
    description: text(feed.subtitle) ?? text(feed["itunes:summary"]),
    artworkUrl: resolveUrl(attr(feed["itunes:image"], "href") ?? text(feed.logo) ?? text(feed.icon), feedUrl),
    link: resolveUrl(attr(alternate, "href"), feedUrl),
    language: attr(feed, "xml:lang"),
    newFeedUrl: text(feed["itunes:new-feed-url"]),
    episodes: sortAndDedupe(episodes),
  };
}

/** Newest first; drop repeats of the same GUID (or enclosure when there's no GUID). */
function sortAndDedupe(episodes: ParsedEpisode[]): ParsedEpisode[] {
  const seen = new Set<string>();
  const out: ParsedEpisode[] = [];
  for (const ep of episodes) {
    const key = ep.guid ? `g:${ep.guid}` : `u:${ep.enclosureUrl}`;
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(ep);
  }
  return out
    .map((ep, i) => ({ ep, i }))
    .sort((a, b) => (b.ep.pubDate ?? -Infinity) - (a.ep.pubDate ?? -Infinity) || a.i - b.i)
    .map(({ ep }) => ep);
}

const START_TAG = /<([a-z][^\s/><]*)/iy;
/**
 * Past any spaces and slashes: an attribute's name, then `=` and its value (quoted, or up to the
 * next space or `>`) if it has one. A `<` is in neither a name nor an unquoted value: it starts the next tag.
 */
const ATTRIBUTE = /[\s/]*(?:([^\s/><][^\s/><=]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s><]*)))?)?/y;

/**
 * A start tag's attributes from `from`, just past its name, read as a browser reads them: by
 * lowercased name, a quote meaning something only where a value starts (one that never closes is
 * part of the value), up to the tag's `>` (`closed`) or to where it breaks off.
 */
function readAttributes(html: string, from: number): { attributes: Map<string, string>; end: number; closed: boolean } {
  const attributes = new Map<string, string>();
  ATTRIBUTE.lastIndex = from;
  for (;;) {
    const [, key, double, single, bare] = ATTRIBUTE.exec(html)!;
    if (key === undefined) break;
    if (!attributes.has(key.toLowerCase())) attributes.set(key.toLowerCase(), double ?? single ?? bare ?? "");
  }
  const closed = html[ATTRIBUTE.lastIndex] === ">";
  return { attributes, end: ATTRIBUTE.lastIndex + (closed ? 1 : 0), closed };
}

const COMMENT_START = /<!--(-?>)?/y;
const COMMENT_END = /-->/g;
/** Elements whose content is text whatever it looks like, and where that text ends. */
const TEXT_ONLY: Record<string, RegExp | undefined> = { script: /<\/script/gi, style: /<\/style/gi };

/**
 * The first feed link in one walk through the page, tag by tag, so what's inside a tag is never
 * taken for a comment and the other way round. `asBrowser` reads every tag and passes over
 * scripts and styles; without it only `link` tags are read, wherever they are written.
 */
function findFeedLink(html: string, pageUrl: string, asBrowser: boolean): string | undefined {
  // An ending looked for and not found is never looked for again.
  const absent = new Set<RegExp>();
  const findEnd = (ending: RegExp, from: number) => {
    ending.lastIndex = from;
    if (!absent.has(ending) && ending.test(html)) return ending.lastIndex;
    absent.add(ending);
    return undefined;
  };
  for (let at = html.indexOf("<"); at >= 0; at = html.indexOf("<", at)) {
    COMMENT_START.lastIndex = at;
    const comment = COMMENT_START.exec(html);
    if (comment) {
      // `<!-->` and `<!--->` are whole comments. One that never closes hides nothing: it's skipped as four characters.
      at = comment[1] === undefined ? (findEnd(COMMENT_END, at + 4) ?? at + 4) : COMMENT_START.lastIndex;
      continue;
    }
    START_TAG.lastIndex = at;
    const name = START_TAG.exec(html)?.[1]?.toLowerCase();
    if (name === undefined || !(asBrowser || name === "link")) {
      at++;
      continue;
    }
    const tag = readAttributes(html, START_TAG.lastIndex);
    const textEnd = asBrowser ? TEXT_ONLY[name] : undefined;
    at = (tag.closed && textEnd && findEnd(textEnd, tag.end)) || tag.end;
    if (!tag.closed || name !== "link") continue;
    if (!(tag.attributes.get("rel") ?? "").toLowerCase().split(/\s+/).includes("alternate")) continue;
    if (!/^application\/(rss|atom)\+xml\s*(;|$)/i.test((tag.attributes.get("type") ?? "").trim())) continue;
    const href = tag.attributes.get("href");
    if (href) return resolveUrl(decodeEntities(href), pageUrl);
  }
  return undefined;
}

/**
 * Find `<link rel="alternate" type="application/rss+xml" href="…">` in an HTML page: the first a
 * browser would see, or on a page with none (a tag left open before it, a script that writes it)
 * the first written anywhere outside a comment.
 */
export function discoverFeedLink(html: string, pageUrl: string): string | undefined {
  return findFeedLink(html, pageUrl, true) ?? findFeedLink(html, pageUrl, false);
}
