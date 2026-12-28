# Architecture

## Repo layout

```
poddle/
  Poddle.xcodeproj        Xcode project using synchronized folders (objectVersion 77), so adding files never touches the pbxproj
  App/                    SwiftUI app sources, one multiplatform target (iOS + macOS)
    DesignSystem/         Poddle's tokens and components, the "Cloud Fluff" look (decisions.md)
    Features/             UpNext, Library, Podcast, Discover, Stats, YearInReview, NowPlaying, Settings, Import, Downloads, Account, Chef, Undo, Shared
    Playback/             wiring the engine, downloads and push into the app
  Packages/
    PoddleKit/            Swift package: models, the API layer over convex-swift, local cache + outbox, settings resolution, formatting, and the sample data (Mock/)
    PoddlePlayback/       Swift package: the audio engine (AVAudioEngine, time-pitch, Smart Speed, Voice Boost), remote commands, Now Playing info
  convex/                 Convex backend (TypeScript), which also serves the website
  web/                    the website (Vite + React + TypeScript), poddle.mikecann.app
  features/               Gherkin features: app/ (run by PoddleUITests) and web/ (run by playwright-bdd), docs/testing.md
  PoddleUITests/          XCUITest target: the in-repo Gherkin runner and the app's step files
  e2e/                    the e2e world (local backend, fixture server, fixtures) and the website's step files
  package.json            backend and website tooling
  docs/  designs/  scripts/
```

## Who owns what

- **Convex** owns all shared state and the domain logic: feeds (fetch, parse, poll, auto-add rules), library, episodes, per-episode user state, the queue (fractional order keys), settings with per-show overrides, listening sessions, stats and year-in-review maths, the Overcast import pipeline, Apple Podcasts search (proxied or direct), and APNs push. The API is documented in `docs/api.md`, which the backend keeps current. Rows that move through steps (the Overcast import and each show in it, a feed fetch's claim) run on state machines (`@convex-dev/state-machines`, vendored in `vendor/`): the rules are in `convex/lifecycles/`, the catalog in `convex/machines.ts`, the diagrams in `docs/state-machines.md` (generated and checked by `tests/stateMachines.test.ts`), and the website's `/admin/machines` shows them live to Chef's admin.
- **PoddleKit** mirrors the backend's documents as `Codable` value types (IDs are the Convex document ID strings). It wraps the Convex client behind a `PoddleStore` protocol with two implementations, live (Convex) and mock (in-memory sample data), so the UI can be built and previewed without a backend. It also holds the persistent local cache, the mutation outbox, settings resolution (`show override ?? global`) and display formatting ("38m left at 1.8×").
- **PoddlePlayback** depends on nothing in the app. It takes plain values (a local file or remote URL, start position, rate, Smart Speed / Voice Boost flags) and publishes playback state (content position, duration, playing, Smart Speed seconds removed) plus listening-session segments for stats. The app wires it to the store.
- **App** is SwiftUI views and view models over `PoddleStore` and the playback engine.

## Accounts

- **Who's who:** Convex Auth v2 with Apple and Google, plus a dev-only test sign-in. On the iPhone, Apple is the system's own Sign in with Apple sheet (`AppleSignIn.swift`, `auth:signInWithAppleNative`), falling back to Apple's web page only if that sheet fails. Google is its web page in `ASWebAuthenticationSession`, coming back on `poddle://signed-in`; when iOS won't open that sheet, the page opens in Safari and comes back on the same link. Details and the function list are in `docs/api.md`, "Accounts and sign-in".
- **Backend data:** shows, episodes, show notes, feed bookkeeping and the directory cache are shared. Everything else is personal and keyed by `userId`, with every index starting with it (the few exceptions are commented in `convex/schema.ts`). Public functions are built with `userQuery`/`userMutation`/`userAction` (`convex/lib/auth.ts`), which put the caller on `ctx.userId`; the `lib/` helpers read it from there, and internal functions that work for one person use `asUser(ctx, userId)`. A person's library is their `subscriptions` rows, which also decide which shared shows and episodes `sync:changes` sends them.
- **App:** `Account` (PoddleKit) keeps the Convex Auth session in the Keychain (one per deployment), refreshes the minute-long access token and hands it to convex-swift through its auth callback. `LiveStore` belongs to one person at a time: its cache and outbox live under `Application Support/Poddle/<deployment>/<user id>/`, and `switchAccount` swaps them when someone signs in or out. Signed in but offline, the app opens from that person's cache and the outbox replays once the client has a token again. The pre-accounts cache and outbox (straight under the deployment folder) go to the first person to sign in on the device after the update.
- **Deleting an account:** `users:deleteAccount` turns the user row into an empty tombstone (signed out everywhere at once) that is never used again: signing up later makes a new user. The `accountDeletion` machine (`convex/lifecycles/accountDeletion.ts`) then deletes their sign-ins, uploads, Chef requests and rows from every personal table in the background (`convex/accountDeletion.ts`), and only finishes once nothing is left. The app then signs out and wipes that person's cache, outbox and downloads from the device (`PoddleApp.accountChanged`). Details in `docs/api.md`.
- **Scripts** act as a named user through the admin path (`admin: { token, email }`, checked against `PODDLE_API_TOKEN`).

## Website

- **Where:** `web/` is a Vite + React single-page app, built into `web/dist` and uploaded to Convex static hosting (`@convex-dev/static-hosting`) on the same deployment. Prod serves it on the HTTP-actions custom domain `poddle.mikecann.app`; dev on `striped-turtle-260.ap-southeast-2.convex.site`. `convex/http.ts` keeps the app's routes (and Convex Auth's components) at the root and registers static hosting's catch-all under them.
- **Pages:** `/` (the landing page, with the App Store badge and a link to sign in), `/e/<id>` (public episode, with a web player that starts at `?t=`), `/s/<id>` (public show), `/me` (signed in: Up Next, shows, recently listened, a stats glance; read-only).
- **Link previews:** chat apps don't run JavaScript, so `/e/*` and `/s/*` are HTTP actions that fetch the uploaded `index.html` and swap the block between `<!--poddle:meta-->` markers for the page's tags and data (`convex/lib/meta.ts`). Everything else is the static file.
- **The home page without JavaScript:** the build renders `pages/Landing.tsx` to HTML (`src/lib/prerender.tsx`, a plugin in `web/vite.config.ts`) into `index.html`'s `#root`, between `<!--poddle:landing-->` markers, so search engines and previews see it. React replaces it on start. Every page is served from that one `index.html`, so an inline script clears it on any other path before it's drawn, and share pages leave it out on the server. The App Store link and its "coming soon" switch (`APP_STORE_LIVE`) are in `src/lib/links.ts`.
- **Privacy:** the public pages read only `share:episode` and `share:show`, which return catalogue fields and treat private feeds as not found (`convex/lib/sharePages.ts`). `/me` uses the person's own signed-in queries, like the app.
- **Sign-in:** Convex Auth's React client (`ConvexAuthProvider`, `useSignInWithApple`/`useSignInWithGoogle`). Dev builds (`npm run web:upload:dev`) add a test sign-in form; the server refuses it on prod anyway.
- **App side:** `ShareLinks` (PoddleKit) makes and reads the links; the app's associated domains (`applinks:$(PODDLE_SITE_DOMAIN)`) open them, `AppModel.open` fetches what isn't in the library yet (`PoddleStore.loadShared`) and shows it.

## Conventions

- Swift 6 language mode, strict concurrency, Observation (`@Observable`), SwiftUI only (AppKit/UIKit only where SwiftUI has no API). Deployment targets iOS 18 and macOS 26 (decisions.md); newer APIs go behind `if #available`.
- Times are content seconds as `Double` (TS `number`). Speeds are `Double` from 0.5 to 3.0 in 0.05 steps.
- Wall-clock timestamps are milliseconds since the epoch (`number` in Convex, `Double` in Swift).
- Backend tests use `convex-test` with Vitest. Swift tests use Swift Testing (`import Testing`).
