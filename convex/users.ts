import { ConvexError, v } from "convex/values";
import { vAppleProfile } from "@convex-dev/auth/methods/apple/server";
import { vGoogleProfile } from "@convex-dev/auth/methods/google/server";
import { components, internal } from "./_generated/api";
import type { Id } from "./_generated/dataModel";
import { internalMutation, internalQuery, mutation, query, type MutationCtx } from "./_generated/server";
import { receiptForRequest, startDeletion } from "./accountDeletion";
import { assertMaySignUp, signUpIsOpen } from "./lib/allowlist";
import { resolveCaller, vAdmin } from "./lib/auth";
import { activeUser, currentUserId, subjectUser, userByEmail } from "./lib/identity";
import { testSignInRefusal } from "./lib/testSignIn";

const vApple = v.object({ name: v.literal("apple"), accountId: v.string(), profile: vAppleProfile });
const vGoogle = v.object({ name: v.literal("google"), accountId: v.string(), profile: vGoogleProfile });

type Details = { name?: string; email?: string; emailVerified: boolean };

/**
 * Someone who's already signed in with this email. Apple and Google both vouch for
 * the address, so signing in the other way gets you the same account. Only for
 * verified emails on both sides, or anyone could claim an address and get in.
 * Mike's migrated user is made with his verified email, so his first sign-in lands in it.
 */
async function existingUser(ctx: MutationCtx, details: Details): Promise<Id<"users"> | null> {
  if (!details.email || !details.emailVerified) return null;
  const user = await userByEmail(ctx, details.email);
  return user?.emailVerified ? user._id : null;
}

/** An existing account with this email, or a new one if the email is on the allowlist. */
async function findOrCreate(ctx: MutationCtx, details: Details, extra: { picture?: string } = {}) {
  const existing = await existingUser(ctx, details);
  if (existing) return existing;
  assertMaySignUp(details.email, details.emailVerified);
  const userId = await ctx.db.insert("users", {
    name: details.name,
    email: details.email?.trim().toLowerCase(),
    emailVerified: details.emailVerified,
    ...extra,
  });
  await ctx.scheduler.runAfter(0, internal.apns.sendSignupAlert, { userId });
  return userId;
}

/**
 * What Mike's phone should say about someone new, and whose phone that is
 * (PODDLE_OWNER_EMAIL). Null when nobody's set or it's the owner signing up.
 * Just the first name goes through Apple, never the email.
 */
export const signupAlert = internalQuery({
  args: { userId: v.id("users") },
  returns: v.union(v.object({ ownerId: v.id("users"), body: v.string() }), v.null()),
  handler: async (ctx, { userId }) => {
    const ownerEmail = process.env.PODDLE_OWNER_EMAIL?.trim().toLowerCase();
    const owner = ownerEmail ? await userByEmail(ctx, ownerEmail) : null;
    const user = await ctx.db.get(userId);
    if (!owner || !user || user.deletedAt !== undefined || owner._id === userId) return null;
    const everyone = await ctx.db.query("users").collect();
    const total = everyone.filter((u) => !u.mergedInto && u.deletedAt === undefined && !u.isTest).length;
    const firstName = user.name?.trim().split(/\s+/)[0];
    return { ownerId: owner._id, body: `${firstName || "Someone"} just signed up. That's ${total} on Poddle.` };
  },
});

/**
 * Keeps the user's name and email up to date from what Apple or Google sent.
 * Apple only sends the name the first time, so an empty one never wipes a saved one.
 */
async function saveDetails(ctx: MutationCtx, userId: Id<"users">, details: Details) {
  const original = await ctx.db.get(userId);
  if (!original || !(await activeUser(ctx, userId))) {
    throw new ConvexError({ code: "accountDeleting", message: "Your old account is still being deleted. Give it a few minutes and try again." });
  }
  const user = await ctx.db.get(userId);
  if (user === null) return;
  await ctx.db.patch(userId, {
    name: user.name ?? details.name,
    email: details.email?.trim().toLowerCase() ?? user.email,
    emailVerified: details.email === undefined ? user.emailVerified : details.emailVerified,
  });
}

export { currentUserId };

export const createUserApple = internalMutation({
  args: { provider: vApple },
  returns: v.id("users"),
  handler: async (ctx, { provider: { profile } }) => await findOrCreate(ctx, profile),
});

export const onSignInApple = internalMutation({
  args: { provider: vApple, userId: v.id("users") },
  returns: v.null(),
  handler: async (ctx, { provider: { profile }, userId }) => {
    await saveDetails(ctx, userId, profile);
    return null;
  },
});

export const createUserGoogle = internalMutation({
  args: { provider: vGoogle },
  returns: v.id("users"),
  handler: async (ctx, { provider: { profile } }) => await findOrCreate(ctx, profile, { picture: profile.picture }),
});

export const onSignInGoogle = internalMutation({
  args: { provider: vGoogle, userId: v.id("users") },
  returns: v.null(),
  handler: async (ctx, { provider: { profile }, userId }) => {
    await saveDetails(ctx, userId, profile);
    if (profile.picture) await ctx.db.patch(userId, { picture: profile.picture });
    return null;
  },
});

/**
 * Test sign-in (dev only). Every anonymous sign-in calls this, including direct
 * calls that bypass `auth:signInForTesting`, so the gate is here, before any user
 * or session exists. `signInForTesting` leaves the email it wants in
 * `testSignIns`; that user is reused (Mike's migrated one, say) or made, if
 * that email could sign up (the allowlist, or open sign-up).
 * A bare anonymous sign-in gets a fresh test user with no email.
 */
export const createUserAnonymous = internalMutation({
  args: { provider: v.object({ name: v.literal("anonymous"), accountId: v.string(), profile: v.object({}) }) },
  returns: v.id("users"),
  handler: async (ctx) => {
    const refusal = testSignInRefusal();
    if (refusal) throw new ConvexError({ code: "testSignInDisabled", message: refusal });
    const request = await ctx.db.query("testSignIns").order("desc").first();
    if (request) await ctx.db.delete(request._id);
    if (request) {
      const existing = await userByEmail(ctx, request.email);
      if (existing) return existing._id;
      // A new person goes through the same gate as Apple and Google, so test sign-in
      // shows what they'd see (the e2e suites' invite-only scenario).
      assertMaySignUp(request.email, true);
      return await ctx.db.insert("users", { email: request.email, emailVerified: true, name: request.email, isTest: true });
    }
    const suffix = crypto.randomUUID().slice(0, 4).toUpperCase();
    return await ctx.db.insert("users", { name: `Test listener ${suffix}`, isTest: true });
  },
});

/** The signed-in user's name, email and Google photo, or null when signed out. */
export const me = query({
  args: {},
  returns: v.union(
    v.null(),
    v.object({
      userId: v.id("users"),
      name: v.union(v.string(), v.null()),
      email: v.union(v.string(), v.null()),
      picture: v.union(v.string(), v.null()),
    }),
  ),
  handler: async (ctx) => {
    const userId = await currentUserId(ctx);
    if (userId === null) return null;
    const user = await ctx.db.get(userId);
    if (user === null) return null;
    return { userId, name: user.name ?? null, email: user.email ?? null, picture: user.picture ?? null };
  },
});

/** Whether anyone with a verified Apple or Google email can make an account (PODDLE_OPEN_SIGNUP). */
export const signUpOpen = query({
  args: {},
  returns: v.boolean(),
  handler: async () => signUpIsOpen(),
});

/**
 * Deletes the signed-in person's account (App Store Guideline 5.1.1(v)). They're
 * signed out straight away: the user row loses its name, email and photo and
 * becomes a tombstone that every session treats as signed out. Their library,
 * queue, history, stats, settings, devices, imports and Chef requests are then
 * deleted in the background (accountDeletion.ts). The app also calls
 * auth:signOut as a best effort; retired credentials can never revive. Not on the admin path: only the person
 * themselves, signed in, can do this.
 */
export const deleteAccount = mutation({
  args: { requestId: v.optional(v.string()), expectedUserId: v.optional(v.id("users")) },
  returns: v.object({ deletionId: v.id("accountDeletions") }),
  handler: async (ctx, { requestId, expectedUserId }) => {
    if (requestId !== undefined && !/^[a-zA-Z0-9-]{32,128}$/.test(requestId)) {
      throw new ConvexError({ code: "badRequestId", message: "Use a fresh random deletion request id." });
    }
    const subject = await subjectUser(ctx);
    if (!subject) throw new ConvexError({ code: "unauthenticated", message: "Sign in first" });
    // Retrying with an access token whose user is already retired returns the same receipt.
    const owner = subject.mergedInto ? await ctx.db.get("users", subject.mergedInto) : subject;
    const userId = subject.deletedAt !== undefined || owner?.deletedAt !== undefined ? subject.mergedInto ?? subject._id : await currentUserId(ctx);
    if (userId === null) throw new ConvexError({ code: "unauthenticated", message: "Sign in first" });
    if (expectedUserId !== undefined && expectedUserId !== userId) {
      throw new ConvexError({ code: "accountChanged", message: "The signed-in account changed. Please start again." });
    }
    if (requestId) {
      const receipt = await receiptForRequest(ctx, requestId);
      if (receipt && (receipt.userId !== userId || subject.deletedAt === undefined)) throw new ConvexError({ code: "badRequestId", message: "Use a fresh random deletion request id." });
    }
    const now = Date.now();
    const scrub = { deletedAt: now, name: undefined, email: undefined, emailVerified: undefined, picture: undefined };
    if (subject.deletedAt === undefined) {
      await ctx.db.patch(userId, scrub);
      // Older provider aliases are fenced and swept too; no retired alias can route to a fresh account.
      const merged = await ctx.db.query("users").withIndex("by_mergedInto", q => q.eq("mergedInto", userId)).collect();
      for (const alias of merged) {
        await ctx.db.patch(alias._id, scrub);
        await startDeletion(ctx, alias._id, undefined, true);
        await ctx.runMutation(components.auth.accountDeletion.purgeUser, { userId: alias._id, limit: 100 });
      }
    }
    const deletionId = await startDeletion(ctx, userId, requestId, subject.deletedAt === undefined);
    // Removing provider bindings makes the next verified sign-in create/link a fresh user.
    // The refresh wrapper rejects the tombstone even if more sessions need a later page.
    await ctx.runMutation(components.auth.accountDeletion.purgeUser, { userId, limit: 100 });
    return { deletionId };
  },
});

/** A valid old JWT may read only its own deletion status, never personal data. */
export const accountStatus = query({
  args: {},
  returns: v.union(v.null(), v.object({ status: v.union(v.literal("active"), v.literal("deleted")), deletionId: v.optional(v.id("accountDeletions")) })),
  handler: async ctx => {
    const user = await subjectUser(ctx);
    if (!user) return null;
    const owner = user.mergedInto ? await ctx.db.get(user.mergedInto) : user;
    if (await activeUser(ctx, user._id)) return { status: "active" as const };
    if (user.deletedAt === undefined && owner?.deletedAt === undefined) return null;
    const receipt = await ctx.db.query("accountDeletions").withIndex("by_user", q => q.eq("userId", owner?._id ?? user._id)).order("desc").first();
    return { status: "deleted" as const, deletionId: receipt?._id };
  },
});

/**
 * Whether a deletion has retired this user id. It needs no session: a phone that was closed at the
 * time has none that still works, and asks this about the accounts whose files it holds before it
 * erases them. Says nothing else about the id, and an unknown one is just false.
 */
export const isDeleted = query({
  args: { userId: v.string() },
  returns: v.boolean(),
  handler: async (ctx, { userId }) => {
    const id = ctx.db.normalizeId("users", userId);
    const user = id && await ctx.db.get("users", id);
    if (!user) return false;
    const owner = user.mergedInto ? await ctx.db.get("users", user.mergedInto) : null;
    return user.deletedAt !== undefined || owner?.deletedAt !== undefined;
  },
});

/** Random capability, persisted by the initiating device before it requests deletion.
 * Works after JWT expiry; exposes no profile, data, or account lookup by email/id. */
export const deletionReceipt = query({
  args: { requestId: v.string() },
  returns: v.union(v.null(), v.object({ status: v.literal("deleted"), deletionId: v.id("accountDeletions"), userId: v.id("users") })),
  handler: async (ctx, { requestId }) => {
    if (!/^[a-zA-Z0-9-]{32,128}$/.test(requestId)) return null;
    const receipt = await receiptForRequest(ctx, requestId);
    return receipt ? { status: "deleted" as const, deletionId: receipt._id, userId: receipt.userId } : null;
  },
});

/** For actions: who's calling (see lib/auth.ts). */
export const callerId = internalQuery({
  args: { admin: vAdmin },
  returns: v.id("users"),
  handler: async (ctx, { admin }) => await resolveCaller(ctx, admin),
});
