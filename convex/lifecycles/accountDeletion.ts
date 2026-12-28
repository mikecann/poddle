import { defineMachine } from "@convex-dev/state-machines";
import { makeFunctionReference } from "convex/server";
import type { Id } from "../_generated/dataModel";
import schema from "../schema";

const step = makeFunctionReference<"mutation", { deletionId: Id<"accountDeletions"> }>("accountDeletion:step");
export const DELETION_STALL_MS = 10 * 60_000;
export const MAX_DELETION_PASSES = 5;
/** Steps follow each other straight away, so one that ran this recently has the next on its way. */
const RUNNING_MS = 60_000;
const checkTimer = { after: DELETION_STALL_MS, description: "Ten minutes on: restart the recorded cursor if the steps have stopped." };
const resume = { effect: "resume", description: "Restart the recorded cursor if the steps have stopped, without changing the permanent account fence." } as const;

export const accountDeletion = defineMachine(schema, {
  name: "accountDeletion",
  table: "accountDeletions",
  description: "Erase a permanently retired account in bounded transactions. Completion requires an empty-store check; dirty passes remain retryable and visible to the admin.",
  events: { server: { REQUEST: {}, BEGIN: {}, PROGRESS: {}, SWEPT: {}, CLEAN: {}, DIRTY: {}, RETRY: {}, RESUME: {} } },
  guards: { retryAllowed: "Five cleanup passes still found personal data; leave an actionable stalled job instead of claiming completion." },
  states: {
    start: { on: { REQUEST: { to: "fenced", description: "The deletion transaction retired the identity and scrubbed its profile." } } },
    fenced: {
      description: "The user id is permanently retired. Old sessions and delayed jobs cannot touch a returning account.",
      timers: { CHECK: checkTimer },
      on: { BEGIN: { to: "sweeping", description: "Start removing credentials, uploads and personal data." }, CHECK: resume, RESUME: resume },
    },
    sweeping: {
      description: "Remove a bounded page at the recorded store cursor. Imports are cancelled before their machine rows are purged.",
      timers: { CHECK: checkTimer },
      on: {
        PROGRESS: { effect: "schedule", description: "A page committed. Continue at its saved cursor." },
        SWEPT: { to: "verifying", description: "Every store was visited. Check the entire ownership inventory again." },
        CHECK: resume, RESUME: resume,
      },
    },
    verifying: {
      description: "Verify all personal tables, owned files, provider credentials and Chef source copies are empty.",
      timers: { CHECK: checkTimer },
      on: {
        CLEAN: { to: "done", effect: "finish", description: "All owned stores are empty under the permanent user fence. Record completion once." },
        DIRTY: [
          { to: "sweeping", guard: "retryAllowed", effect: "nextPass", description: "Data appeared behind the sweep. Visit every store again." },
          { to: "stalled", effect: "stall", description: "Repeated dirty passes need attention. Keep the receipt unfinished and the account fenced." },
        ],
        CHECK: resume, RESUME: resume,
      },
    },
    stalled: {
      description: "Cleanup found remaining data after five passes. The cron or an operator can retry; this is never a completed deletion.",
      on: { RETRY: { to: "sweeping", effect: "retry", description: "Retry a bounded group of passes from the first ownership store." } },
    },
    done: { description: "Every owned store was verified empty. Replayed steps and requests return the same receipt without writing personal data." },
  },
}, {
  guards: { retryAllowed: (_ctx, { row }) => row.passes < MAX_DELETION_PASSES },
  effects: {
    schedule: async (ctx, { id, state }) => {
      await ctx.scheduler.runAfter(0, step, { deletionId: id });
      return state;
    },
    resume: async (ctx, { id, row, state }) => {
      // A second chain of steps would only repeat the first one's work.
      if (row.lastStepAt > Date.now() - RUNNING_MS) return state;
      await ctx.db.patch("accountDeletions", id, { lastStepAt: Date.now() });
      await ctx.scheduler.runAfter(0, step, { deletionId: id });
      return state;
    },
    finish: async (ctx, { id }) => {
      await ctx.db.patch("accountDeletions", id, { stage: "done", finishedAt: Date.now() });
      return { kind: "done", verifiedAt: Date.now() };
    },
    nextPass: async (ctx, { id }) => {
      await ctx.db.patch("accountDeletions", id, { stage: "authCredentials", lastStepAt: Date.now() });
      await ctx.scheduler.runAfter(0, step, { deletionId: id });
      return { kind: "sweeping" };
    },
    stall: async () => ({ kind: "stalled", error: "Personal data remains after five passes. Retry cleanup and inspect the remaining stores." }),
    retry: async (ctx, { id }) => {
      await ctx.db.patch("accountDeletions", id, { stage: "authCredentials", passes: 0, lastStepAt: Date.now() });
      await ctx.scheduler.runAfter(0, step, { deletionId: id });
      return { kind: "sweeping" };
    },
  },
});
