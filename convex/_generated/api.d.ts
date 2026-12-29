/* eslint-disable */
/**
 * Generated `api` utility.
 *
 * THIS CODE IS AUTOMATICALLY GENERATED.
 *
 * To regenerate, run `npx convex dev`.
 * @module
 */

import type * as accountDeletion from "../accountDeletion.js";
import type * as adminStats from "../adminStats.js";
import type * as apns from "../apns.js";
import type * as appleRevoke from "../appleRevoke.js";
import type * as auth from "../auth.js";
import type * as chef from "../chef.js";
import type * as crons from "../crons.js";
import type * as deletionBackfill from "../deletionBackfill.js";
import type * as devices from "../devices.js";
import type * as directory from "../directory.js";
import type * as directoryCache from "../directoryCache.js";
import type * as episodes from "../episodes.js";
import type * as feedActions from "../feedActions.js";
import type * as feeds from "../feeds.js";
import type * as http from "../http.js";
import type * as importActions from "../importActions.js";
import type * as lib_allowlist from "../lib/allowlist.js";
import type * as lib_appleIdentityToken from "../lib/appleIdentityToken.js";
import type * as lib_auth from "../lib/auth.js";
import type * as lib_e2e from "../lib/e2e.js";
import type * as lib_feedFetch from "../lib/feedFetch.js";
import type * as lib_feedParser from "../lib/feedParser.js";
import type * as lib_identity from "../lib/identity.js";
import type * as lib_ingest from "../lib/ingest.js";
import type * as lib_keepLatest from "../lib/keepLatest.js";
import type * as lib_library from "../lib/library.js";
import type * as lib_meta from "../lib/meta.js";
import type * as lib_opml from "../lib/opml.js";
import type * as lib_parse from "../lib/parse.js";
import type * as lib_queue from "../lib/queue.js";
import type * as lib_queueOrder from "../lib/queueOrder.js";
import type * as lib_rollups from "../lib/rollups.js";
import type * as lib_rows from "../lib/rows.js";
import type * as lib_settings from "../lib/settings.js";
import type * as lib_settingsDb from "../lib/settingsDb.js";
import type * as lib_sharePages from "../lib/sharePages.js";
import type * as lib_state from "../lib/state.js";
import type * as lib_statsMath from "../lib/statsMath.js";
import type * as lib_suggestions from "../lib/suggestions.js";
import type * as lib_testSignIn from "../lib/testSignIn.js";
import type * as lib_validators from "../lib/validators.js";
import type * as lifecycles_accountDeletion from "../lifecycles/accountDeletion.js";
import type * as lifecycles_feedFetch from "../lifecycles/feedFetch.js";
import type * as lifecycles_importBatch from "../lifecycles/importBatch.js";
import type * as lifecycles_importShow from "../lifecycles/importShow.js";
import type * as machines from "../machines.js";
import type * as machinesViewer from "../machinesViewer.js";
import type * as maintenance from "../maintenance.js";
import type * as migrations from "../migrations.js";
import type * as overcastImport from "../overcastImport.js";
import type * as podcasts from "../podcasts.js";
import type * as queue from "../queue.js";
import type * as sessions from "../sessions.js";
import type * as settings from "../settings.js";
import type * as share from "../share.js";
import type * as stats from "../stats.js";
import type * as suggestions from "../suggestions.js";
import type * as suggestionsActions from "../suggestionsActions.js";
import type * as sync from "../sync.js";
import type * as testing from "../testing.js";
import type * as uploads from "../uploads.js";
import type * as users from "../users.js";

import type {
  ApiFromModules,
  FilterApi,
  FunctionReference,
} from "convex/server";

declare const fullApi: ApiFromModules<{
  accountDeletion: typeof accountDeletion;
  adminStats: typeof adminStats;
  apns: typeof apns;
  appleRevoke: typeof appleRevoke;
  auth: typeof auth;
  chef: typeof chef;
  crons: typeof crons;
  deletionBackfill: typeof deletionBackfill;
  devices: typeof devices;
  directory: typeof directory;
  directoryCache: typeof directoryCache;
  episodes: typeof episodes;
  feedActions: typeof feedActions;
  feeds: typeof feeds;
  http: typeof http;
  importActions: typeof importActions;
  "lib/allowlist": typeof lib_allowlist;
  "lib/appleIdentityToken": typeof lib_appleIdentityToken;
  "lib/auth": typeof lib_auth;
  "lib/e2e": typeof lib_e2e;
  "lib/feedFetch": typeof lib_feedFetch;
  "lib/feedParser": typeof lib_feedParser;
  "lib/identity": typeof lib_identity;
  "lib/ingest": typeof lib_ingest;
  "lib/keepLatest": typeof lib_keepLatest;
  "lib/library": typeof lib_library;
  "lib/meta": typeof lib_meta;
  "lib/opml": typeof lib_opml;
  "lib/parse": typeof lib_parse;
  "lib/queue": typeof lib_queue;
  "lib/queueOrder": typeof lib_queueOrder;
  "lib/rollups": typeof lib_rollups;
  "lib/rows": typeof lib_rows;
  "lib/settings": typeof lib_settings;
  "lib/settingsDb": typeof lib_settingsDb;
  "lib/sharePages": typeof lib_sharePages;
  "lib/state": typeof lib_state;
  "lib/statsMath": typeof lib_statsMath;
  "lib/suggestions": typeof lib_suggestions;
  "lib/testSignIn": typeof lib_testSignIn;
  "lib/validators": typeof lib_validators;
  "lifecycles/accountDeletion": typeof lifecycles_accountDeletion;
  "lifecycles/feedFetch": typeof lifecycles_feedFetch;
  "lifecycles/importBatch": typeof lifecycles_importBatch;
  "lifecycles/importShow": typeof lifecycles_importShow;
  machines: typeof machines;
  machinesViewer: typeof machinesViewer;
  maintenance: typeof maintenance;
  migrations: typeof migrations;
  overcastImport: typeof overcastImport;
  podcasts: typeof podcasts;
  queue: typeof queue;
  sessions: typeof sessions;
  settings: typeof settings;
  share: typeof share;
  stats: typeof stats;
  suggestions: typeof suggestions;
  suggestionsActions: typeof suggestionsActions;
  sync: typeof sync;
  testing: typeof testing;
  uploads: typeof uploads;
  users: typeof users;
}>;

/**
 * A utility for referencing Convex functions in your app's public API.
 *
 * Usage:
 * ```js
 * const myFunctionReference = api.myModule.myFunction;
 * ```
 */
export declare const api: FilterApi<
  typeof fullApi,
  FunctionReference<any, "public">
>;

/**
 * A utility for referencing Convex functions in your app's internal API.
 *
 * Usage:
 * ```js
 * const myFunctionReference = internal.myModule.myFunction;
 * ```
 */
export declare const internal: FilterApi<
  typeof fullApi,
  FunctionReference<any, "internal">
>;

export declare const components: {
  auth: import("@convex-dev/auth/_generated/component.js").ComponentApi<"auth">;
  authApple: import("@convex-dev/auth/components/apple/_generated/component.js").ComponentApi<"authApple">;
  authGoogle: import("@convex-dev/auth/components/google/_generated/component.js").ComponentApi<"authGoogle">;
  authAnonymous: import("@convex-dev/auth/components/anonymous/_generated/component.js").ComponentApi<"authAnonymous">;
  staticHosting: import("@convex-dev/static-hosting/_generated/component.js").ComponentApi<"staticHosting">;
  feedback: import("@convex-dev/feedback/_generated/component.js").ComponentApi<"feedback">;
  stateMachines: import("@convex-dev/state-machines/_generated/component.js").ComponentApi<"stateMachines">;
};
