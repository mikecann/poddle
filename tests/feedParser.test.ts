import { describe, expect, test } from "vitest";
import { discoverFeedLink, parseFeed } from "../convex/lib/feedParser";
import { enclosureKey, normalizeFeedUrl, parseAppleId, parseByteLength, parseDate, parseDuration, snippet, truncate } from "../convex/lib/parse";
import { fixture } from "./helpers";

describe("parseDuration", () => {
  test.each([
    ["3600", 3600],
    ["2732", 2732],
    ["3600.5", 3600.5],
    ["45:30", 2730],
    ["1:05", 65],
    ["01:02:03", 3723],
    ["1:02:03.250", 3723.25],
    ["1h 2m 3s", 3723],
    ["45 min", 2700],
    ["PT1H2M", 3720],
    [" 00:45:00 ", 2700],
  ])("%s → %d", (raw, secs) => expect(parseDuration(raw)).toBe(secs));

  test.each(["", "0", "abc", "-5", undefined])("%s → undefined", (raw) => expect(parseDuration(raw)).toBeUndefined());

  // A 21-digit duration crashed the app's clock formatting (Int of 1e21).
  test.each(["999999999999999999999", "200:00:00", "PT9999H"])("implausible %s → undefined", (raw) => expect(parseDuration(raw)).toBeUndefined());
});

describe("parseByteLength", () => {
  test.each([
    ["52428800", 52428800],
    ["0", undefined],
    ["-5", undefined],
    ["9999999999999999999999999", undefined],
    ["", undefined],
    [undefined, undefined],
  ])("%s → %s", (raw, bytes) => expect(parseByteLength(raw)).toBe(bytes));
});

describe("parseDate", () => {
  test("RFC 822, ISO and Australian zone abbreviations", () => {
    expect(parseDate("Tue, 14 Oct 2025 18:00:00 +0000")).toBe(Date.UTC(2025, 9, 14, 18));
    expect(parseDate("2025-09-22T05:00:00Z")).toBe(Date.UTC(2025, 8, 22, 5));
    expect(parseDate("Mon, 29 Sep 2025 05:00:00 AEST")).toBe(Date.UTC(2025, 8, 28, 19));
    expect(parseDate("Thurs, 02 Jan 2025 00:00:00 GMT")).toBe(Date.UTC(2025, 0, 2));
    expect(parseDate("not a date")).toBeUndefined();
  });
});

describe("RSS with iTunes and Podcasting 2.0", () => {
  const feed = parseFeed(fixture("odd-feed.xml"), "https://feeds.example.com/odd.xml");

  test("show metadata, preferring itunes:image for artwork", () => {
    expect(feed).toMatchObject({
      format: "rss",
      title: "The Odd Show",
      author: "Odd Person",
      link: "https://odd.example.com",
      language: "en-au",
      artworkUrl: "https://cdn.example.com/odd-3000.jpg",
    });
    expect(feed.description).toContain("<b>odd</b>");
  });

  test("drops items without audio and duplicate GUIDs, newest first", () => {
    expect(feed.episodes.map((e) => e.title)).toEqual([
      "Episode 4: Chapters & Transcripts",
      "Episode 3: Seconds",
      "Episode 2: No GUID",
      "Episode 1: Minutes",
    ]);
  });

  test("chapters, transcripts, artwork, season and HH:MM:SS duration", () => {
    const ep = feed.episodes[0]!;
    expect(ep).toMatchObject({
      guid: "odd-ep-4",
      duration: 3723,
      season: 2,
      episodeNumber: 4,
      episodeType: "full",
      artworkUrl: "https://cdn.example.com/odd/ep4.jpg",
      chaptersUrl: "https://cdn.example.com/odd/ep4-chapters.json",
      chaptersType: "application/json+chapters",
      enclosureType: "audio/mpeg",
      enclosureLength: 58923000,
    });
    expect(ep.transcripts).toEqual([
      { url: "https://cdn.example.com/odd/ep4.vtt", type: "text/vtt", language: "en", rel: undefined },
      { url: "https://cdn.example.com/odd/ep4.json", type: "application/json", language: undefined, rel: "captions" },
    ]);
    expect(ep.showNotesHtml).toContain('<a href="https://example.com">show notes</a>');
    expect(ep.summary).toBe("Full show notes for episode 4.");
  });

  test("seconds and MM:SS durations, missing GUIDs, zero length", () => {
    const [, ep3, ep2, ep1] = feed.episodes;
    expect(ep3).toMatchObject({ duration: 2732, guid: "https://odd.example.com/episodes/3", enclosureLength: undefined });
    expect(ep2).toMatchObject({ duration: 2730, guid: undefined, explicit: true });
    expect(ep2!.pubDate).toBe(Date.UTC(2025, 8, 28, 19));
    expect(ep1).toMatchObject({ duration: 65, guid: undefined, pubDate: Date.UTC(2025, 8, 22, 5) });
  });
});

describe("Atom", () => {
  const feed = parseFeed(fixture("atom-feed.xml"), "https://atom.example.com/feed.atom");

  test("feed and entries with enclosure links", () => {
    expect(feed).toMatchObject({
      format: "atom",
      title: "Atom Cast",
      author: "Atom Author",
      description: "An Atom-only podcast",
      link: "https://atom.example.com/",
      artworkUrl: "https://atom.example.com/logo.png",
      language: "en",
    });
    expect(feed.episodes).toHaveLength(2);
    expect(feed.episodes[0]).toMatchObject({
      guid: "urn:uuid:entry-2",
      title: "Second entry",
      enclosureUrl: "https://atom.example.com/2.mp3",
      link: "https://atom.example.com/2",
      duration: 1800,
      pubDate: Date.UTC(2025, 9, 10, 10),
    });
    expect(feed.episodes[0]!.showNotesHtml).toBe("<p>Second <b>content</b></p>");
    expect(feed.episodes[1]).toMatchObject({ title: "First entry", pubDate: Date.UTC(2025, 9, 1, 10) });
  });
});

const rss = (items: string) => `<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
<channel><title>Show</title>${items}</channel></rss>`;
const atom = (entries: string, head = "") => `<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
<title>Atom Show</title>${head}${entries}</feed>`;
const audio = (url: string) => `<enclosure url="${url}" type="audio/mpeg"/>`;

describe("which enclosures are playable", () => {
  test.each([
    ["application/ogg", "a.ogg"],
    ["application/x-mp3", "a.mp3"],
    ["application/mp3", "a.mp3"],
    ["application/mp4", "a.mp4"],
    ["mp3", "a.mp3"],
    ["audio", "a.mp3"],
  ])("an unrecognised type %s falls back to the file extension of %s", (type, file) => {
    const url = `https://c.example.com/${file}`;
    const feed = parseFeed(rss(`<item><title>t</title><enclosure url="${url}" type="${type}"/></item>`));
    expect(feed.episodes.map((e) => e.enclosureUrl)).toEqual([url]);
  });

  test.each([
    ["image/jpeg", "cover.jpg"],
    ["application/pdf", "notes.pdf"],
    ["text/html", "page"],
  ])("%s that isn't an audio file is still dropped", (type, file) => {
    const feed = parseFeed(rss(`<item><title>t</title><enclosure url="https://c.example.com/${file}" type="${type}"/></item>`));
    expect(feed.episodes).toEqual([]);
  });

  test("a recognised type needs no file extension", () => {
    const feed = parseFeed(rss(`<item><title>t</title>${audio("https://c.example.com/play?id=1")}</item>`));
    expect(feed.episodes).toHaveLength(1);
  });

  test("an Atom entry takes its first playable enclosure, not its cover image", () => {
    const feed = parseFeed(
      atom(`<entry><title>e</title><id>1</id>
        <link rel="enclosure" type="image/jpeg" href="https://a.example.com/cover.jpg"/>
        <link rel="enclosure" type="audio/mpeg" href="https://a.example.com/1.mp3" length="10"/>
      </entry>`),
    );
    expect(feed.episodes).toHaveLength(1);
    expect(feed.episodes[0]).toMatchObject({ enclosureUrl: "https://a.example.com/1.mp3", enclosureType: "audio/mpeg", enclosureLength: 10 });
  });

  test("an Atom entry with nothing playable is dropped", () => {
    const feed = parseFeed(atom(`<entry><title>e</title><id>1</id><link rel="enclosure" type="application/pdf" href="https://a.example.com/doc.pdf"/></entry>`));
    expect(feed.episodes).toEqual([]);
  });

  test("an Atom enclosure with an unrecognised type falls back to the file extension", () => {
    const feed = parseFeed(atom(`<entry><title>e</title><id>1</id><link rel="enclosure" type="application/ogg" href="https://a.example.com/1.ogg"/></entry>`));
    expect(feed.episodes.map((e) => e.enclosureUrl)).toEqual(["https://a.example.com/1.ogg"]);
  });

  const rssUrls = (enclosure: string) => parseFeed(rss(`<item><title>t</title>${enclosure}</item>`)).episodes.map((e) => e.enclosureUrl);
  const atomUrls = (...links: string[]) => parseFeed(atom(`<entry><title>e</title><id>1</id>${links.join("")}</entry>`)).episodes.map((e) => e.enclosureUrl);
  const atomLink = (href: string, type?: string) => `<link rel="enclosure"${type ? ` type="${type}"` : ""} href="${href}"/>`;

  test.each([
    ["text/html", "https://c.example.com/a.mp3"],
    ["text/html", "https://c.example.com/login?next=episode.mp3"],
    ["application/pdf", "https://c.example.com/download.mp3"],
    ["image/png", "https://c.example.com/cover.mp4"],
    ["application/json+chapters", "https://c.example.com/chapters.mp3"],
  ])("a type that says it isn't media (%s) isn't playable, whatever the URL looks like", (type, url) => {
    expect(rssUrls(`<enclosure url="${url}" type="${type}"/>`)).toEqual([]);
    expect(atomUrls(atomLink(url, type))).toEqual([]);
  });

  test("an Atom page link that mentions an audio file doesn't win over the audio", () => {
    expect(atomUrls(atomLink("https://a.example.com/login?next=episode.mp3", "text/html"), atomLink("https://a.example.com/1.mp3", "audio/mpeg"))).toEqual([
      "https://a.example.com/1.mp3",
    ]);
  });

  test.each(["book.m4b", "ep.mp3#t=30", "ep.webm", "ep.oga", "ep.MP3?download=1"])("with no type, the extension of the path decides: %s", (file) => {
    const url = `https://c.example.com/${file}`;
    expect(rssUrls(`<enclosure url="${url}"/>`)).toEqual([url]);
    expect(atomUrls(atomLink(url))).toEqual([url]);
  });

  test("an unknown type goes by the path's extension only, not by a file name in the query", () => {
    expect(rssUrls(`<enclosure url="https://c.example.com/page?next=episode.mp3" type="application/x-thing"/>`)).toEqual([]);
    expect(rssUrls(`<enclosure url="https://c.example.com/episode.mp3?from=page.html" type="application/x-thing"/>`)).toHaveLength(1);
  });

  test("what was accepted before still is", () => {
    // RSS with no type: a file name anywhere the old whole-URL check found it.
    expect(rssUrls(`<enclosure url="https://c.example.com/download.php?file=ep1.mp3"/>`)).toHaveLength(1);
    expect(rssUrls(`<enclosure url="https://c.example.com/stream" type="application/octet-stream"/>`)).toHaveLength(1);
    expect(rssUrls(`<enclosure url="https://c.example.com/stream"/>`)).toEqual([]);
    // Atom: any enclosure link whose type doesn't rule it out, with or without a file name.
    expect(atomUrls(atomLink("https://a.example.com/play/123"))).toHaveLength(1);
    expect(atomUrls(atomLink("https://a.example.com/play/123", "application/x-thing"))).toHaveLength(1);
  });

  test("a type is judged by what comes before its parameters", () => {
    const page = `type='text/html; x-label="mpeg"'`;
    expect(rssUrls(`<enclosure url="https://c.example.com/login" ${page}/>`)).toEqual([]);
    expect(atomUrls(`<link rel="enclosure" ${page} href="https://a.example.com/login"/>`)).toEqual([]);
    expect(rssUrls(`<enclosure url="https://c.example.com/login" ${page}/>${audio("https://c.example.com/1.mp3")}`)).toEqual(["https://c.example.com/1.mp3"]);
    expect(atomUrls(`<link rel="enclosure" ${page} href="https://a.example.com/login"/>`, atomLink("https://a.example.com/1.mp3", "audio/mpeg"))).toEqual(["https://a.example.com/1.mp3"]);
    expect(rssUrls(`<enclosure url="https://c.example.com/play" type="audio/mpeg; codecs=mp3"/>`)).toHaveLength(1);
  });

  test.each([
    ["an archive named like audio", "application/gzip", "https://c.example.com/archive.mp3"],
    ["a host named like audio", "application/x-thing", "https://station.mp3"],
    ["an untyped file the old check didn't know", undefined, "https://c.example.com/book.m4b"],
  ])("%s never wins over an enclosure that says it's audio", (_name, type, url) => {
    const real = "https://c.example.com/real/1.mp3";
    expect(rssUrls(`<enclosure url="${url}"${type ? ` type="${type}"` : ""}/>${audio(real)}`)).toEqual([real]);
    expect(atomUrls(atomLink(url, type), atomLink(real, "audio/mpeg"))).toEqual([real]);
  });

  test("a file extension is looked for in the path, not the host", () => {
    expect(rssUrls(`<enclosure url="https://station.mp3" type="application/x-thing"/>`)).toEqual([]);
    expect(rssUrls(`<enclosure url="https://station.mp3/live" type="application/x-thing"/>`)).toEqual([]);
    expect(rssUrls(`<enclosure url="//station.mp3" type="application/x-thing"/>`)).toEqual([]);
    expect(rssUrls(`<enclosure url="https://station.mp3/live.mp3" type="application/x-thing"/>`)).toHaveLength(1);
    expect(rssUrls(`<enclosure url="episodes/1.mp3" type="application/x-thing"/>`)).toHaveLength(1);
  });

  // What decided "playable" before any of these fixes: a recognised type, or with no type a file name ending the URL.
  const wasPlayable = (type: string | undefined, url: string) =>
    type ? /^(audio|video)\//i.test(type) || /octet-stream|x-m4a|mpeg/i.test(type) : /\.(mp3|m4a|aac|ogg|opus|wav|flac|mp4|m4v|mov)(\?|$)/i.test(url);

  test("of two enclosures, the one the old rule would have played is always the one chosen", () => {
    const types = [undefined, "audio/mpeg", "video/mp4", "audio/x-m4a", "application/octet-stream", "application/x-mpegURL", "audio/mpeg; codecs=mp3", "application/ogg", "application/gzip", "application/x-thing", "mp3", "text/html", "image/jpeg", "application/pdf", "application/json", "text/html; charset=utf-8"];
    const addresses = ["c.example.com/a.mp3", "c.example.com/stream", "c.example.com/d.php?file=a.mp3", "c.example.com/a.mp3?x=1", "c.example.com/a.webm", "c.example.com/page.html", "station.mp3", "c.example.com/a.mp3#t=1"];
    // Each candidate gets its own host, so which of a pair was chosen can be read off the URL.
    const candidates = types.flatMap((type, t) => addresses.map((address, a) => ({ type, url: `https://n${t}x${a}.${address}` })));
    const typeAttribute = (type: string | undefined) => (type ? ` type="${type}"` : "");
    const pairs = candidates.flatMap((first) => candidates.filter((second) => second !== first).map((second) => [first, second] as const));
    const asRss = parseFeed(
      rss(pairs.map(([a, b], i) => `<item><title>t</title><guid>${i}</guid><enclosure url="${a.url}"${typeAttribute(a.type)}/><enclosure url="${b.url}"${typeAttribute(b.type)}/></item>`).join("")),
    );
    const asAtom = parseFeed(atom(pairs.map(([a, b], i) => `<entry><title>e</title><id>${i}</id>${atomLink(a.url, a.type)}${atomLink(b.url, b.type)}</entry>`).join("")));
    const wrong: string[] = [];
    for (const [format, feed] of [["rss", asRss], ["atom", asAtom]] as const) {
      const chosen = new Map(feed.episodes.map((e) => [e.guid, e.enclosureUrl]));
      pairs.forEach(([a, b], i) => {
        const old = [a, b].find((c) => wasPlayable(c.type, c.url));
        const got = chosen.get(String(i));
        const picked = [a, b].find((c) => new URL(c.url).toString() === got);
        if (old && got !== new URL(old.url).toString()) wrong.push(`${format}: [${a.type} ${a.url}] [${b.type} ${b.url}] chose ${got}, the old rule ${old.url}`);
        if (picked?.type && /^(text|image)\/|pdf|json/.test(picked.type)) wrong.push(`${format}: chose ${picked.type} ${picked.url}`);
      });
    }
    expect(wrong.slice(0, 20)).toEqual([]);
    expect(pairs.length).toBeGreaterThan(16000);
  });
});

describe("markup written straight into a text element", () => {
  test("an RSS title keeps its words and the description keeps its markup", () => {
    const feed = parseFeed(
      rss(`<item><title>Hello <b>World</b> bye</title><description>Hi <b>there</b> friend</description>${audio("https://c.example.com/a.mp3")}</item>`),
    );
    expect(feed.episodes[0]).toMatchObject({ title: "Hello World bye", showNotesHtml: "Hi <b>there</b> friend", summary: "Hi there friend" });
  });

  test("entities beside the markup still decode", () => {
    const feed = parseFeed(rss(`<item><title>Tom &amp; <i>Jerry</i></title><description>Tom &amp; <i>Jerry</i></description>${audio("https://c.example.com/a.mp3")}</item>`));
    expect(feed.episodes[0]).toMatchObject({ title: "Tom & Jerry", showNotesHtml: "Tom & <i>Jerry</i>", summary: "Tom & Jerry" });
  });

  test("Atom xhtml content becomes the show notes", () => {
    const feed = parseFeed(
      atom(`<entry><title type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml">Hello <b>World</b></div></title><id>1</id>
        <link rel="enclosure" type="audio/mpeg" href="https://a.example.com/1.mp3"/>
        <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Hello <b>world</b></p></div></content>
      </entry>`),
    );
    expect(feed.episodes[0]).toMatchObject({
      title: "Hello World",
      showNotesHtml: '<div xmlns="http://www.w3.org/1999/xhtml"><p>Hello <b>world</b></p></div>',
      summary: "Hello world",
    });
  });

  test("CDATA and escaped text come through as before, whatever tags they mention", () => {
    const feed = parseFeed(
      rss(`<item><title><![CDATA[1 <b>2</b> 3]]></title>
        <description><![CDATA[<details><summary>More <b>here</b></summary><title>x <i>y</i></title></details>]]></description>
        ${audio("https://c.example.com/a.mp3")}</item>
      <item><title>Plain &lt;b&gt;title&lt;/b&gt;</title><description>&lt;p&gt;Escaped &lt;b&gt;notes&lt;/b&gt;&lt;/p&gt;</description>${audio("https://c.example.com/b.mp3")}</item>`),
    );
    expect(feed.episodes.map((e) => [e.title, e.showNotesHtml])).toEqual([
      ["1 <b>2</b> 3", "<details><summary>More <b>here</b></summary><title>x <i>y</i></title></details>"],
      ["Plain <b>title</b>", "<p>Escaped <b>notes</b></p>"],
    ]);
  });

  test("a comment or a quoted attribute that mentions a tag isn't mistaken for one", () => {
    const feed = parseFeed(
      rss(`<item><title>Before<!-- example: <b> -->After</title>${audio("https://c.example.com/a.mp3")}</item>
        <item><title>Two <b title="2 > 1">is</b> more</title><description>Hi <!-- <i>not this</i> --><b title="2 > 1">there</b></description>${audio("https://c.example.com/b.mp3")}</item>`),
    );
    expect(feed.episodes.map((e) => [e.title, e.showNotesHtml])).toEqual([
      ["BeforeAfter", undefined],
      ["Two is more", 'Hi <b title="2 > 1">there</b>'],
    ]);
  });

  test("CDATA beside the markup is kept as the text it is", () => {
    const feed = parseFeed(
      atom(`<entry><title>A <![CDATA[<& B>]]> <i>C</i></title><id>1</id><link rel="enclosure" type="audio/mpeg" href="https://a.example.com/1.mp3"/>
        <content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml">Before <![CDATA[& as <text>]]><b>After</b></div></content>
      </entry>`),
    );
    expect(feed.episodes[0]).toMatchObject({
      title: "A <& B> C",
      showNotesHtml: '<div xmlns="http://www.w3.org/1999/xhtml">Before &amp; as &lt;text&gt;<b>After</b></div>',
      summary: "Before & as <text> After",
    });
  });

  test("markup holding an element of the same name is kept whole", () => {
    const feed = parseFeed(
      atom(`<entry><title>e</title><id>1</id><link rel="enclosure" type="audio/mpeg" href="https://a.example.com/1.mp3"/>
        <summary type="xhtml"><details><summary>More</summary>Body <!-- </summary> --></details></summary>
      </entry>`),
    );
    expect(feed.episodes[0]!.showNotesHtml).toBe("<details><summary>More</summary>Body </details>");
  });

  test("escaped HTML with a tag written among it decodes as it did before, and keeps the tag", () => {
    const feed = parseFeed(
      rss(`<item><title>&lt;b&gt;Bold&lt;/b&gt; &amp;amp; <i>x</i></title>
        <description>&lt;p&gt;Hi &amp;amp; &amp;lt;b&amp;gt; &lt;a href="?a=1&amp;amp;b=2"&gt;link&lt;/a&gt;&lt;/p&gt;<br/><![CDATA[<p>1 &lt; 2</p>]]><a href="?a=1&amp;b=2">raw</a></description>
        ${audio("https://c.example.com/a.mp3")}</item>`),
    );
    expect(feed.episodes[0]).toMatchObject({
      title: "<b>Bold</b> &amp; x",
      showNotesHtml: '<p>Hi &amp; &lt;b&gt; <a href="?a=1&amp;b=2">link</a></p><br/><p>1 &lt; 2</p><a href="?a=1&amp;b=2">raw</a>',
    });
  });

  test("a processing instruction or a comment alone leaves the element as it always read", () => {
    const feed = parseFeed(
      rss(`<item><title>Before<?note 2 > 1?>After</title><description>Before<?note 2 > 1?>After<!-- <b>not this</b> --></description>${audio("https://c.example.com/a.mp3")}</item>`),
    );
    expect(feed.episodes[0]).toMatchObject({ title: "BeforeAfter", showNotesHtml: "BeforeAfter" });
  });

  test("a processing instruction beside the markup is passed over whole", () => {
    const feed = parseFeed(
      rss(`<item><title>A <b>b</b><?note 2 > 1 <i>no</i> ?> c</title><description>Hi <?note 2 > 1 <i>no</i> ?><b>there</b></description>${audio("https://c.example.com/a.mp3")}</item>`),
    );
    expect(feed.episodes[0]).toMatchObject({ title: "A b c", showNotesHtml: "Hi <b>there</b>" });
  });

  test("a feed that declares its own entities reads as it did before", () => {
    const feed = parseFeed(
      `<?xml version="1.0"?><!DOCTYPE rss [<!ENTITY brand "Acme">]><rss><channel><title>Show</title><item><title>&brand; <i>live</i></title><description>&brand;<br/></description>${audio("https://c.example.com/a.mp3")}</item></channel></rss>`,
    );
    expect(feed.episodes[0]).toMatchObject({ title: "Acme", showNotesHtml: "Acme" });
  });

  test("a feed cut off part way through reads as it did before", () => {
    const feed = parseFeed(`<rss><channel><title>Cut <b>off</b>`);
    expect(feed).toMatchObject({ title: "Cut", episodes: [] });
  });

  test("an empty text element doesn't swallow what follows it", () => {
    const feed = parseFeed(
      atom(`<entry><title>One</title><id>1</id><link rel="enclosure" type="audio/mpeg" href="https://a.example.com/1.mp3"/><content type="audio/mpeg" src="https://a.example.com/1.mp3" /></entry>
        <entry><title>Two</title><id>2</id><link rel="enclosure" type="audio/mpeg" href="https://a.example.com/2.mp3"/><content type="html">&lt;p&gt;Two&apos;s notes&lt;/p&gt;</content></entry>`),
    );
    expect(feed.episodes.map((e) => [e.title, e.showNotesHtml])).toEqual([
      ["One", undefined],
      ["Two", "<p>Two's notes</p>"],
    ]);
  });
});

describe("relative URLs resolve against the feed's address", () => {
  test("RSS transcripts and chapters", () => {
    const feed = parseFeed(
      rss(`<item><title>t</title>${audio("/a.mp3")}<podcast:transcript url="/t.vtt" type="text/vtt"/><podcast:chapters url="/c.json" type="application/json+chapters"/></item>`),
      "https://feeds.example.com/show.xml",
    );
    expect(feed.episodes[0]).toMatchObject({
      enclosureUrl: "https://feeds.example.com/a.mp3",
      chaptersUrl: "https://feeds.example.com/c.json",
      transcripts: [{ url: "https://feeds.example.com/t.vtt", type: "text/vtt" }],
    });
  });

  test("Atom links, artwork, transcripts and chapters", () => {
    const feed = parseFeed(
      atom(
        `<entry><title>e</title><id>1</id><link href="/episodes/1"/><link rel="enclosure" type="audio/mpeg" href="1.mp3"/>
          <itunes:image href="art/1.jpg"/><podcast:transcript url="/t.vtt" type="text/vtt"/><podcast:chapters url="/c.json" type="application/json+chapters"/>
        </entry>`,
        `<link href="/"/><link rel="self" href="/show/feed.atom"/>`,
      ),
      "https://a.example.com/show/feed.atom",
    );
    expect(feed.link).toBe("https://a.example.com/");
    expect(feed.episodes[0]).toMatchObject({
      link: "https://a.example.com/episodes/1",
      enclosureUrl: "https://a.example.com/show/1.mp3",
      artworkUrl: "https://a.example.com/show/art/1.jpg",
      chaptersUrl: "https://a.example.com/c.json",
      transcripts: [{ url: "https://a.example.com/t.vtt", type: "text/vtt" }],
    });
  });
});

describe("helpers", () => {
  test("rejects non-feeds", () => {
    expect(() => parseFeed("<html><body>hi</body></html>")).toThrow();
  });

  test("discovers a feed link in a web page", () => {
    const html = `<html><head><link rel="alternate" type="application/rss+xml" title="RSS" href="/feed.xml"></head></html>`;
    expect(discoverFeedLink(html, "https://show.example.com/about")).toBe("https://show.example.com/feed.xml");
  });

  test.each([
    ["no quotes", `<link rel=alternate type=application/rss+xml href=/feed>`, "https://x.example.com/feed"],
    ["single quotes", `<link rel='alternate' type='application/atom+xml' href='/a.xml'/>`, "https://x.example.com/a.xml"],
    ["an escaped ampersand", `<link rel="alternate" type="application/rss+xml" href="https://x.example.com/?feed=rss2&amp;cat=5">`, "https://x.example.com/?feed=rss2&cat=5"],
    ["another attribute ending in href", `<link rel="alternate" data-href="/wrong" type="application/rss+xml" href="/right">`, "https://x.example.com/right"],
    ["only an attribute ending in href", `<link rel="alternate" type="application/rss+xml" data-href="/wrong">`, undefined],
    ["an attribute value that mentions href", `<link title="href='/wrong'" rel="alternate" type="application/rss+xml" href="/right">`, "https://x.example.com/right"],
    ["only attributes ending in rel and type", `<link data-rel=alternate data-type=application/rss+xml href="/wrong">`, undefined],
    ["a commented-out tag first", `<!-- <link rel="alternate" type="application/rss+xml" href="/old.xml"> --><link rel="alternate" type="application/rss+xml" href="/new.xml">`, "https://x.example.com/new.xml"],
    ["a comment that never closes before it", `<p>See <!-- the feed</p><link rel="alternate" type="application/rss+xml" href="/feed.xml">`, "https://x.example.com/feed.xml"],
    ["a comment marker inside an earlier tag's attribute", `<meta name="description" content="Example: <!--"><link rel="alternate" type="application/rss+xml" href="/feed.xml">`, "https://x.example.com/feed.xml"],
    ["a comment marker inside its own attribute", `<link title="<!--" rel="alternate" type="application/rss+xml" href="/feed.xml"><!-- end -->`, "https://x.example.com/feed.xml"],
    ["a stray quote in an earlier tag", `<a title=5" tall><link rel="alternate" type="application/rss+xml" href="/feed.xml">`, "https://x.example.com/feed.xml"],
    ["a quote that never closes in an earlier tag", `<meta content="oops><link rel='alternate' type='application/rss+xml' href='/feed.xml'>`, "https://x.example.com/feed.xml"],
    ["a script that compares and quotes before it", `<script>for (i = 0; i<n; i++) { s = /=["']/; t = "<!--"; }</script><link rel="alternate" type="application/rss+xml" href="/feed.xml">`, "https://x.example.com/feed.xml"],
    ["a script that never closes before it", `<script>var a = 1;<link rel="alternate" type="application/rss+xml" href="/feed.xml">`, "https://x.example.com/feed.xml"],
    ["a quote that never closes, then one that does", `<meta content="oops><link rel="alternate" type="application/rss+xml" href="/feed.xml">`, "https://x.example.com/feed.xml"],
    ["a tag that never closes before it", `<p title='\n<link rel="alternate" type="application/rss+xml" href="/first.xml"><link rel="alternate" type="application/rss+xml" href="/second.xml">`, "https://x.example.com/first.xml"],
    ["only a script to write it", `<script>document.write('<link rel="alternate" type="application/rss+xml" href="/js.xml">')</script>`, "https://x.example.com/js.xml"],
    ["a script's own before the page's", `<script>document.write('<link rel="alternate" type="application/rss+xml" href="/js.xml">')</script><link rel="alternate" type="application/rss+xml" href="/page.xml">`, "https://x.example.com/page.xml"],
    ["only a commented-out tag", `<!-- <link rel="alternate" type="application/rss+xml" href="/old.xml"> --><p>No feed</p>`, undefined],
    ["an empty comment first", `<!--><link rel="alternate" type="application/rss+xml" href="/new.xml"><!--->`, "https://x.example.com/new.xml"],
    ["a conditional comment round it", `<!--[if !IE]><!--><link rel="alternate" type="application/rss+xml" href="/new.xml"><!--<![endif]-->`, "https://x.example.com/new.xml"],
    ["a tag the page never closes", `<link rel="alternate" type="application/rss+xml" href="/feed.xml"`, undefined],
    ["a type that only starts like a feed's", `<link rel="alternate" type="application/rss+xml-not" href="/feed.xml">`, undefined],
    ["spaces round the equals signs", `<link rel = 'alternate' type = "application/rss+xml" href = /feed.xml>`, "https://x.example.com/feed.xml"],
    ["alternate among other rel values", `<LINK REL="feed Alternate" TYPE="Application/Atom+XML; charset=utf-8" HREF="/a.xml">`, "https://x.example.com/a.xml"],
    ["a quoted value holding >", `<link title="a > b" rel="alternate" type="application/rss+xml" href="/gt.xml">`, "https://x.example.com/gt.xml"],
  ])("discovers a feed link written with %s", (_name, html, expected) => {
    expect(discoverFeedLink(html, "https://x.example.com/blog/")).toBe(expected);
  });

  test("enclosure keys strip the query and scheme", () => {
    expect(enclosureKey("https://cdn.example.com/a.mp3?x=1#t=3")).toBe("cdn.example.com/a.mp3");
    expect(enclosureKey("http://CDN.example.com/A.mp3")).toBe("cdn.example.com/A.mp3");
  });

  test("enclosure keys peel tracking redirects", () => {
    const real = "traffic.megaphone.fm/ABC123.mp3";
    for (const url of [
      "https://traffic.megaphone.fm/ABC123.mp3?updated=1",
      "http://dts.podtrac.com/redirect.mp3/traffic.megaphone.fm/ABC123.mp3",
      "https://www.podtrac.com/pts/redirect.mp3/pdst.fm/e/chtbl.com/track/42D/traffic.megaphone.fm/ABC123.mp3",
      "https://tracking.swap.fm/track/xYz123/traffic.megaphone.fm/ABC123.mp3",
      "https://chrt.fm/track/15E3G4/traffic.megaphone.fm/ABC123.mp3",
      "https://pdst.fm/e/https://traffic.megaphone.fm/ABC123.mp3",
      "https://op3.dev/e,pg=abc/traffic.megaphone.fm/ABC123.mp3",
      "https://mgln.ai/e/89/traffic.megaphone.fm/ABC123.mp3",
    ]) {
      expect(enclosureKey(url), url).toBe(real);
    }
    expect(enclosureKey("https://anchor.fm/s/abc/podcast/play/123/https%3A%2F%2Fcdn.example.com%2Fstaging%2Fx.m4a")).toBe(
      "cdn.example.com/staging/x.m4a",
    );
    // A host's own path isn't mistaken for a wrapped URL.
    expect(enclosureKey("https://media.blubrry.com/show/file.mp3")).toBe("media.blubrry.com/show/file.mp3");
    expect(enclosureKey("https://media.blubrry.com/show/content.blubrry.com/show/file.mp3")).toBe("content.blubrry.com/show/file.mp3");
  });

  test("snippets never split an emoji", () => {
    const text = "a".repeat(278) + "🎙️ and more";
    const s = snippet(`<p>${text}</p>`)!;
    expect(s).toBe("a".repeat(278) + "…");
    expect(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])/.test(s)).toBe(false);
    expect(truncate("ab🎙", 3)).toBe("ab");
    expect(truncate("ab🎙", 4)).toBe("ab🎙");
  });

  test("Overcast's date formats", () => {
    expect(parseDate("Tue, 04 Oct 2016 05:24:50 +0000")).toBe(Date.UTC(2016, 9, 4, 5, 24, 50));
    expect(parseDate("2026-10-19T03:40:06-04:00")).toBe(Date.UTC(2026, 9, 19, 7, 40, 6));
    expect(parseDate("2016-02-18T21:03:11+11:00")).toBe(Date.UTC(2016, 1, 18, 10, 3, 11));
  });

  test("feed URL normalisation", () => {
    expect(normalizeFeedUrl("feed://Example.com/rss")).toBe("https://example.com/rss");
    expect(normalizeFeedUrl("example.com/rss")).toBe("https://example.com/rss");
    for (const wrapped of [
      "feed:https://example.com/rss",
      "FEED:https://Example.com/rss",
      "feed://https://example.com/rss",
      "pcast:example.com/rss",
      "webcal://example.com/rss",
      "itpc://example.com/rss",
      "podcast://example.com/rss",
    ]) {
      expect(normalizeFeedUrl(wrapped), wrapped).toBe("https://example.com/rss");
    }
    expect(normalizeFeedUrl("feed:http://example.com/rss")).toBe("http://example.com/rss");
    expect(normalizeFeedUrl("feed://user:pw@example.com/rss")).toBe("https://user:pw@example.com/rss");
    expect(normalizeFeedUrl("feed:https://user:pw@example.com/rss")).toBe("https://user:pw@example.com/rss");
    // Not a scheme: a username, or a host with a port.
    expect(normalizeFeedUrl("feed:secret@pod.example/rss")).toBe("https://feed:secret@pod.example/rss");
    expect(normalizeFeedUrl("podcast:8080/rss")).toBe("https://podcast:8080/rss");
  });

  test("Apple IDs from links", () => {
    expect(parseAppleId("https://podcasts.apple.com/au/podcast/the-show/id1234567890?i=1000")).toBe(1234567890);
    expect(parseAppleId("https://overcast.fm/itunes617416468/accidental-tech-podcast")).toBe(617416468);
    expect(parseAppleId("617416468")).toBe(617416468);
    expect(parseAppleId("https://example.com")).toBeUndefined();
  });
});
