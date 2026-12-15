# Decisions

Mike's calls so far (21 Oct 2026). `product-spec.md` is the detailed behaviour spec. Where they disagree, this file wins.

## Product

- **Name:** Poddle. Bundle ID `com.mikecann.poddle`. Apple team `4DTAZSZL6B` (paid account).
- **Brand (22 Oct):** Poddle sounds like "poodle", so the brand is a cute, fluffy cartoon poodle. Mike chose **A, "Headphones Poodle"** (`designs/branding/round1/concept-a.jpg`): a round cream poodle with cloud curls, a thick deep-ink outline, closed happy eyes, blush cheeks and tomato-red headphones. Flat sticker style, a tomato-to-orange gradient icon and a chunky rounded wordmark. The other four directions are kept beside it for reference. Final assets live in `designs/branding/final/`.
- **Look, v2 (Mike, 22 Oct): "Cloud Fluff" plus the companion.** This replaces the radio-style "Earful" look. The mock is `designs/explore-poodle/fluff.jpg`.
  - **Feel:** soft and pillowy, from the poodle's cloud curls. Cards and the mini player have gently scalloped curl edges, buttons are puffy with soft shadows, and the progress bar is a line of curls that fills in as you listen. Now Playing has a blush background.
  - **Colour and type:** warm cream, apricot and blush, with tomato red as the one strong accent. Rounded type.
  - **The companion:** a small animated Poddle (the mascot) follows you round the app doing different things. Mike liked the poodle peeking over the mini player in `designs/explore-poodle/sticker.jpg`. The animation is light (bobbing, swaying, reactions), respects Reduce Motion, and can be turned off in Profile.
- **Look, v1 (superseded):** direction C, "Earful", warm and tactile: `designs/c-earful-warm.html`. Swap the name Earful for Poddle everywhere. Directions A and B are only kept for reference.
- **Platforms:** native SwiftUI. iPhone first, iPad and Mac to follow from the same multiplatform target. Minimum **iOS 18.0** (Mike's phone is an iPhone XS Max on iOS 18.7, which can't run iOS 26 or later) and **macOS 26.0**. Newer APIs go behind `if #available`. His iPad is on iPadOS 26.6. No Watch or CarPlay for now.
- **Import:** Overcast "All data" OPML, with history. Apple Podcasts only by searching the directory.
  - Assumed speed for imported history: **2.0×** (Mike's usual Overcast speed).
  - A show is subscribed only if it has `subscribed="1"`. A missing attribute means unsubscribed.
  - Overcast has no Inbox. Its main smart playlist ("All Episodes") is effectively the queue. So on import, unplayed episodes that aren't deleted go into **Up Next**, ordered the way that playlist sorts them: `priorityPodcastIds` shows first, then by its `sorting`, with `sortedEpisodeIds` and manual playlists' `includeEpisodeIds` placed first. Everything else is archived.
  - Shows in `priorityPodcastIds` get the new-episode rule `Up Next top`. Every other show gets `Inbox`.

## Behaviour

- **Queue:** a single ordered Up Next queue. There's no Inbox (Mike dropped it on 22 Oct: "what's the point in having an inbox anyway?"), and no Overcast-style playlists in v1.
- **Queue order and priority shows (Mike, 4–5 Dec 2026).** Tapping `⇅` on Up Next opens a **Queue order** sheet with **Auto | Manual** (`queueOrder` on `globalSettings`, default `manual` for existing users) and an ordered **Priority shows** shortlist (`priorityPodcastIds`). In Auto mode, Priority shows and Other shows each have their own tap-to-flip direction pill right on their section header (`priorityQueueOrder` for priority shows, default `newestFirst`; `queueOrder` for other shows), so you can keep priority/news shows newest-first while working through other shows oldest-first. Whatever is explicitly playing (`pinned: true`) stays at the head; priority episodes carry a gold `#1`/`#2` pill above an `Other shows` divider. Manual mode restores hand-dragging and `Edit`. Clear queue lives at the bottom of the sheet.
- **New episodes, per show:** `Up Next bottom` (default), `Up Next top` or `Don't add`. Shows set to `Up Next top` are the "priority" shows. Episodes sitting in the old Inbox move to the bottom of Up Next, oldest first.
- **Up Next screen, trimmed (Mike, 27 Oct 2026).** Rows show each episode's real length, not the sped-up time, and no "at 1.8×". The All / Downloaded / Under 20 min chips and the big "Up Next" title are gone. He liked knowing how long the queue takes "at your speeds", so that total moved to the end of the list, under "That's the lot."
  - **No speed next to times elsewhere either** ("We don't need to show that"): the mini player, Now Playing's queue sheet, a show's episode rows and the episode page show real time left, and rows lose the gold "1.2×" own-speed badge. "Shortest first" sorts by real length to match. Now Playing itself keeps "52m left at 1.4×", and Library still marks shows with their own speed.
  - **Download icons only off the happy path** (same day): "I think we only need to show something if it's not in the happy path." A downloaded episode shows no icon. One that isn't downloaded shows an empty ring, which fills while it downloads. Waiting for Wi-Fi and a failed download keep their icons.
- **"For you" on Discover (Mike, 3 Nov 2026).** This replaces the spec's "no recommendations" non-goal. A ranked list of five episodes (he picked this over shelves and a daily three) from shows you don't follow, each with its date and why it's there.
  - **Everyone brings their own Exa key** in Profile: "I don't want to bear that cost." No key, no feature and no data sent anywhere. Keys are encrypted, and only their last four characters come back to the app (to show which key it is).
  - **Nothing older than 12 months, newer ranks higher** ("I don't want to listen to podcasts that are super old"). No setting for it.
  - **Same topic and same guest on other shows.** Searches start from recent stars and real listening. Private shows are never sent, and neither are imported plays.
  - **More popular shows rank higher, but only a nudge.** Nothing public has ratings or per-episode listeners: Apple's top 50 per country is all there is, and none of the 10 picks in the trial were on it. Listen Notes has a score, but that's another key.
  - Refreshes weekly, since it spends the person's money (about $0.11 a go).
- **One episode without following (Mike, 27 Oct 2026, Chef request #2).** Someone wanted a single Risky Business Features episode without following the show, and to find episodes by name.
  - Tapping a show in Discover opens its page without following it (the spec always said so; it was never built). The page has Follow, and each episode can be queued, played or downloaded.
  - Discover's results have an "Episodes" section under the shows, from Apple's episode search. Tapping one opens its page, with Play, Queue and a Download button. The show stays unfollowed.
  - Downloading an episode from a show you don't follow also puts it at the bottom of Up Next. There's no list of downloads, so otherwise it would be stranded.
  - "Add by URL" still follows straight away. Pasting an episode's web page (risky.biz's points at a combined feed of all their shows) is a separate job.
- **Tabs:** Up Next, Library, Discover, Stats, Profile (22 Oct). Profile holds the account (name, email, sign out) and then the global settings and Overcast import, which used to sit behind a gear on Library.
- **Now Playing has three pages,** like Overcast. Swipe between them; page dots show where you are.
  - **Left page (swipe right):** show notes and chapters.
  - **Middle:** artwork and transport. The artwork has **no destructive gestures**: dragging it never archives, deletes or skips an episode.
  - **Right page (swipe left):** that episode's playback settings: speed, Smart Speed, Voice Boost, speed-up method, skip intro and outro. At the top is a **"Customize for <show>"** toggle:
    - Off: edits change the global defaults, and the page says so.
    - On: the show gets its own values, starting from the current ones, and edits change only that show.
    - Turning it off again returns the show to the defaults.
  - Settings are never per-episode.
- **Undo:** every destructive or hard-to-find action shows a toast at the bottom with **Undo** for about 5 seconds, then it's final. That covers archive, remove from Up Next, mark played, delete download, unsubscribe and clearing things.
- **Speed edits:** they follow the Now Playing settings page's "Customize for <show>" toggle. There is no per-episode speed.
- **Per-show settings:** each one is either "Use default" (inherits the global value live) or an explicit value. The full list is in spec §2.5.
- **Speed-up method:** the default is PoddlePlayback's `timeDomain` stretcher. Mike preferred files 3 and 5 in the 21 Oct listening test, though only slightly. Settings > Playback has a "Speed-up method" choice ("Speech-tuned" = timeDomain, "Apple spectral" = spectral) so he can A/B on the phone with headphones. It also appears as a per-show override.
- **Defaults:** skip back 15 s and forward 30 s; Smart Speed and Voice Boost on; AirPods next/previous = skip forward/back; auto-rewind on resume.
- **"Keep latest" is an episode limit, like Overcast's (Mike, 25 Oct 2026).** He set ABC News to keep 1 and Up Next still filled with its episodes, because the setting only covered downloads and downloads never touch Up Next. Now a show's "Keep latest N" also limits its episodes in Up Next: when a new one lands, or the setting changes, older unplayed ones beyond the newest N come out of Up Next (a normal remove, not played or archived). One that's been started or starred (Overcast spares starred ones too), and the first item (what's playing), always stay. Downloads follow the same number.
  - **The default is "All"** (no limit), so only shows set explicitly get trimmed. The stepper goes All, 1 … 50, with All below 1 so a news show's 1 is one tap away.
  - **On the wire "All" is the string `"all"`.** Old apps read the field as a number and would feed 0 or -1 straight into the download planner and delete every file outside Up Next. A string reads as "not set" to them, so they keep their built-in 3.
  - **The global default moved to a new field, `keepLatest`.** The global row's `keepLatestDownloaded` was written by the Settings stepper when it only meant downloads, so a stored 3 would have started trimming every show. Old apps keep reading and writing that one as their download count, and nothing else uses it, so no migration is needed. A show's own `keepLatestDownloaded` keeps its meaning and now limits Up Next too, whichever app set it (that's what Mike expected from ABC News).
- **Downloads over mobile data** (Mike, 21 Oct):
  - The global setting is "Download on: Wi-Fi only" (default) or "Wi-Fi and mobile data".
  - In Wi-Fi-only mode you can temporarily allow mobile downloads: "Allow mobile downloads for 1 hour" (also 3 hours, or until tomorrow). It's one tap from the Downloads settings, from the download queue, and from the prompt below.
  - While it's active, a small banner or chip shows the time left and has a "Stop" button. When it expires, unfinished downloads pause until Wi-Fi.
  - Tapping download on a single episode over mobile data in Wi-Fi-only mode asks: "Download now on mobile", "Allow mobile for 1 hour", or "Wait for Wi-Fi".
  - Streaming playback over mobile data is always allowed. This setting only covers downloads.
  - It's a device-local setting, not synced, so the iPad and Mac don't care.

## Accounts, website and Chef (Mike, 22 Oct)

- **Accounts:** just Mike for now, but built so other people can sign up later, each with their own library, queue, stats and settings. Every per-person table gets an owner. Shared feed data (shows, episodes) stays shared. Sign-up is limited to an allowlist of emails (only Mike's) until he opens it up.
- **Sign-in:** Convex Auth v2 with Apple and Google, on the website and in the iPhone app, the same way Walkies, another of Mike's apps, does it (its `convex/convex.config.ts`, `convex/auth.ts`, `convex/users.ts` and its README's "Setting up Apple and Google sign-in"). Apple and Google with the same email are one account. The app's hidden API token goes away once the app signs in.
  - **Native Sign in with Apple in the app (Mike, 4 Nov 2026):** the iPhone uses the system's Sign in with Apple sheet, not Apple's web page, and Mike wants the same in all his apps. It shares the web flow's "apple" accounts (`convex/auth.ts`). Google stays a web page, with Safari as its fallback. Scripts and tests may keep an admin path.
  - **Sign-in failures right after a submission are Apple's automated check (5 Nov 2026):** about 5 minutes after every App Store submission, Apple's test devices (virtual `iPhone99,10`s and iPhones on a development kernel) tap around the app, and every way of signing in fails: the web sheet (error 1, PODDLE-A), the native sheet (error 1000, PODDLE-C) and Safari (PODDLE-D). It looks automated rather than a person: on 1.0.8 it came 2 hours before the build left "Waiting for Review", and 1.0.7, 1.0.8 and 1.0.9 were all approved anyway. Why they fail isn't known, and native sign-in didn't change it. Don't read these as App Review being stuck, or an approval as proof they got in. From the release after 1.0.9, the app leaves these reports out of Sentry on development kernels (`Diagnostics.note`); crashes from those devices still come through.
- **Website:** `poddle.mikecann.app` (DNS on Cloudflare), on Convex static hosting (`@convex-dev/static-hosting`) on the prod deployment, through its HTTP-actions custom domain.
  - Public share pages for an episode or a show, with no sign-in. They play the episode in the browser and open the app when it's installed (universal links).
  - Signed-in pages for your shows and what you're listening to.
  - The app's share sheet hands out these links.
- **Chef 2.0:** the feedback board, as in Walkies (`npx chef init --no-cloud`, ChefKit opened from Settings rather than a floating button).
  - **Cloud builds removed (23 Oct 2026):** Mike doesn't use them, and `@convex-dev/chef-cloud` carries private Convex marketplace code that shouldn't be in this public repo. Approved requests wait for Mike to build them himself.
- **Data:**
  - Prod `coordinated-dodo-120` is in Sydney, with daily backups at 06:01 (Perth time) since 22 Oct.
  - Dev moved to Sydney as `striped-turtle-260` on 22 Oct, seeded from a prod snapshot. The old US dev `qualified-hedgehog-912` is unused.

## App Store (Mike, 22 Oct)

- **Listing:** Poddle goes on the App Store: **free**, **iPhone only** for v1 (iPad and the Mac app later), worldwide.
- **Sign-up opens to anyone** with Apple or Google at launch, each person with their own library. The allowlist gate stays in code (`convex/lib/allowlist.ts`) but is switched off. Apple requires in-app **account deletion** for apps with sign-up.
- **Timing:** it goes in for review **after** the Cloud Fluff restyle and the BDD suite, so the screenshots and first impression show the new look.
- **Asking for ratings (Mike, 2 Dec 2026).** Apple's own popup (`requestReview`) at a happy moment: an episode played to the end, or a new listening-streak or hours-saved milestone. It needs 3 of them on 2 different days and 90 days since it last asked (a cooldown, not once per version). Episodes usually finish in the background, so a moment only sets a flag and the popup waits until Poddle's in front and idle on Up Next or Stats: never over a sheet, Now Playing or the Overcast import. Mike's own card (his cartoon face, "Hi, I'm Mike. I make Poddle on my own. A quick review really helps.", **Write a review** and **Send feedback**) sits after the third row of Up Next once the same moments are in and Poddle's been on the device a week, but not in the session the popup was asked for. ✕ or either button retires it for good. No "Enjoying Poddle?" first: Apple's guideline 5.6.1 bans routing people by how they feel. Settings > Feedback also has "Rate Poddle". The rules are `ReviewPrompt` in PoddleKit.
- **What's new after an update (Mike, 15 Dec 2026).** Like Walkies' tour (mikecann/walkies#128), option A of three: Poddle's cream sheet over Up Next, one page per change, each with a little Poddle scene drawn in code (Poddle himself acting it out, unless he's off in Profile), a title and a line or two. ‹ / "1 of N" / Skip at the top, Next (Done on the last), swipe sideways to turn, down to close. The notes are `Packages/PoddleKit/Sources/PoddleKit/WhatsNew/whats-new.json`, one entry per version; a "Full release notes" link only when an entry has a real page (none yet). Chef's shipped requests are extra "You asked for this" pages in the same sheet, and ChefKit's own What's new sheet is off, so it's one popup. It comes up once, after an update (never on a fresh install), when Poddle's in front and idle on Up Next, and never touches playback. The rating popup waits for another launch when the tour came up or might. Settings > Feedback > What's new plays it again. The rules are `WhatsNewPrompt` in PoddleKit.

## Tech

- **Backend: Convex,** on Mike's Personal team (`mikec`) in Sydney. It's the source of truth for the library, episodes, user state, queue, settings and listening sessions. It does all feed fetching and parsing, polling, the Overcast import, stats and year-in-review maths, and APNs push.
- **App:** a thin client over Convex (the `convex-swift` client), with a local cache and a mutation outbox so it works offline. It also handles playback, downloads and rendering.
- **Auth:** Convex Auth v2 (Apple and Google), with sign-up limited to `PODDLE_ALLOWED_EMAILS`. Every public function acts as the signed-in person. `PODDLE_API_TOKEN` survives only as the admin token scripts use to act as a named user (`admin: { token, email }`). Callbacks stay on each deployment's own `convex.site` address: `CONVEX_SITE_URL` isn't overridden for the custom domain.
- **Distribution:** Xcode installs to start with, then TestFlight.
