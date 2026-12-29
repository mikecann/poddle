# Rolling out the account-deletion fixes

Deleting an account now retires it for good, checks that nothing is left, and clears the phone even if the reply is lost. The backend part changes how deletion records are stored, so it goes live in two deploys. The website, the app and ChefKit follow, each on its own.

**Where it's up to:** steps 1 to 3 went live on 29 December 2026 and every check below passed. Step 4 went out the same day, in 1.0.15, so the backend can't go back past step 2 any more: fix forward. Step 5 is still on the branch, waiting for the OK it needs.

The work is one branch, `fix/account-deletion-20261228`, with a commit per step:

| Step | Commit subject | Goes live with |
| --- | --- | --- |
| 1 | Give account deletion records a state, ready for the state machine | `npx convex deploy`, then a backfill |
| 2 | Retire deleted accounts for good, and check nothing is left | `npx convex deploy`, then three one-off jobs |
| 3 | Finish an account deletion on the website even if the reply is lost | `npm run web:upload:prod` |
| 4 | Clear the phone when an account is deleted, even if the reply is lost | the next App Store build |
| 5 | Keep Chef's queued feedback with the account that wrote it | the next App Store build, once ChefKit's source may be public |

Merge a step only when the one before it is live: `git merge --ff-only <commit>` on `main`, then push. If `main` has moved, rebase the rest of the branch onto it first and run `npm run check` again. Do steps 1 to 3 in one sitting.

**Don't merge step 2 before step 1's backfill has run on prod.** Nothing would break, but Convex would refuse every deploy from `main` until it had.

## Before you start

- **Run `npm ci` before every deploy and website upload below, going back included.** Steps 1 and 2 use different versions of the vendored Chef and sign-in packages, and a deploy ships whatever is in `node_modules`. (Plain `npm install` can leave the old ones there.)
- `npm run check` passes on the commit you're about to deploy.
- `npx convex deploy --dry-run` lists nothing you don't expect.
- `npx convex export --prod --path ~/poddle-before-deletion-fixes.zip` for a copy of prod's data. Delete the file once step 2 has settled: it's everyone's personal data.

## Step 1: give the old records a state

Nothing people see changes. New deletions write the new fields, and the backfill adds them to old ones.

```sh
npm ci
npx convex deploy
npx convex run --prod deletionBackfill:backfill '{"cursor":null}'
```

It prints `{ cursor, done, filled }`. If `done` is `false`, run it again with the cursor it printed until it's `true`.

**Check:** run it once more from the start. It fills 0.

**Going back:** not possible once the backfill has run, because Convex refuses the older version's schema. This step behaves like the version before it, so there's nothing to go back for.

## Step 2: the new deletion

```sh
npm ci
npx convex deploy
npx convex run --prod deletionBackfill:armTimers '{"cursor":null}'
npx convex run --prod deletionBackfill:reverifyLegacy '{"cursor":null}'
npx convex run --prod deletionBackfill:sweepChefTraces '{"cursor":null}'
```

Repeat each with its cursor until `done` is `true`, as in step 1. Run them straight after the deploy: until `reverifyLegacy` has finished, someone who deleted their account earlier and signs in again is told to try again in a few minutes.

- `armTimers` gives a deletion that was part-way through its watchdog.
- `reverifyLegacy` runs the new clean-up for accounts deleted before this, which kept their sign-in records. Someone who deleted and then came back keeps the account they have, and is signed out on any phone or tab they were signed in on before that deletion.
- `sweepChefTraces` clears votes and answers that people deleted earlier left on other people's Chef requests.

All three are safe to run again.

**If the deploy is refused** with "Schema validation failed" for `accountDeletions`, the backfill hasn't finished. Prod is still on step 1; finish the backfill and deploy again.

**Check:**

- `npx convex data accountDeletions --prod --limit 1000`: every deleted account's newest row has `state: { kind: "done", verifiedAt: … }`.
- `npx convex run --prod accountDeletion:remaining '{"userId":"<a deleted user's id>"}'` is all zeros.
- With a spare account signed in on two browsers, delete it in one. The other signs out within about a minute, and signing up again starts empty.
- A 16 MB upload gets through. It took 8 seconds when this went live. Expect a `storageId` and `200` after a few seconds. Nothing uses the file, and the hourly clean-up deletes it.

  ```sh
  ID='{"subject":"<spare user id>"}'
  head -c 16000000 /dev/zero > /tmp/16mb.bin
  URL=$(npx convex run --prod overcastImport:generateUploadUrl --identity "$ID" | tr -d '"')
  curl -sS -H 'Content-Type: text/xml' --data-binary @/tmp/16mb.bin -w '\n%{http_code} after %{time_total} s\n' "$URL"
  ```

  If it fails, smaller files still upload, so there's no need to go back: lower `MAX_UPLOAD_BYTES` in `convex/uploads.ts`, and the size in its message, and deploy again.
- No new errors in the Convex logs or Sentry.

**What changes for people straight away, on any app version:** a deleted account can't be signed back into, its other phones and tabs are signed out, and signing up again always starts a new account. New Overcast files and voice notes can be up to 16 MB (Overcast files had no limit and voice notes had 25 MB). A file being uploaded during the deploy has to be chosen again.

**Going back:** check out step 1's commit, `npm ci`, deploy it, and upload the website from it if step 3 has gone out (a tab that was already open needs a reload before its Delete works). Deletions keep working while you're back there. The logs may show a failed `machines:deliver`: that's a deletion's watchdog that step 1 doesn't know, and nothing is lost. When step 2 goes out again, run the three jobs again. Once the app from step 4 is in people's hands, fix forward instead: step 1 doesn't know its delete request, so its Delete button would fail.

## Step 3: the website

```sh
npm ci
npm run web:upload:prod
```

Do it straight after step 2. Until then a tab left open when its account is deleted elsewhere shows an error instead of the sign-in form.

**Check:** `https://poddle.mikecann.app/me` signs in and shows a library, and deleting a spare account there ends on "Your account's deleted".

## Steps 4 and 5: the app

Release as usual (`appstore-release.md`), after steps 2 and 3 are live. Run the full e2e suite on the commit first. Older app versions keep working against the new backend, so there's no rush and no forced update.

Step 5 copies ChefKit's Swift source from `convex/chef-cloud`, a private repo, into this public one. **Don't push it until Seth Raphael has said that's fine**, or move it to a private package. Step 4 works without it.

## Rehearsing it

Steps 1 and 2 have been rehearsed on a throwaway local backend with made-up people, from `main` as it was on 28 December 2026: both deploys, all four jobs twice each, imports part-way through during each deploy, deletions made before, during and after, someone who had deleted and come back, 16 MB uploads, a 520-show import deleted part-way, and going back to step 1 and forward again. The version of the app in the App Store that day (1.0.14) was run against the new backend. To repeat the parts that live in the repo:

```sh
npx vitest run tests/accountDeletion.test.ts tests/deletionSessions.test.ts tests/deletionStorage.test.ts
node scripts/test-deletion-sessions.mjs   # a real local backend; waits 65 s for a sign-in to expire
```

## What it still can't do

- **A phone that's off or offline** keeps its copy until Poddle is next opened there with a connection. Step 4's app then asks about each account it holds and erases the deleted ones, however long ago its sign-in ran out. Older versions only erase the phone the deletion was made on: any other phone signs out, and keeps its cached library until it updates.
- **Chef feedback still waiting to send** isn't tied to an account until step 5. If someone deletes their account with some waiting, it goes out as the next person to sign in on that phone.
- **Notifications already on a phone's lock screen** stay until they're swiped away.
- **A private show's address** stays in the list of shows that everyone shares, and it can hold a personal token. Nothing links it to the person any more, it never gets a public page, and it isn't fetched unless someone follows it. Removing shows that nobody has would be a new feature.
- **A clean-up step that fails every single time** (a bug, not a blip) never shows as `stalled`. It's tried again every hour, and each failure is in the logs.
- **Apple's own sign-in link** isn't revoked: Convex Auth throws away the token that would need (`convex/appleRevoke.ts`).
- **Files uploaded before step 2 that were never used** have no owner on record. The clean-up removes them all once they're an hour old, whoever they belonged to.
- **Two accounts for one email**, if the old version ever made any, aren't merged. Someone would have to choose which library wins.
