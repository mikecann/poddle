import { getAuthUserId } from "@convex-dev/auth/server";
import type { Id } from "../_generated/dataModel";
import type { QueryCtx } from "../_generated/server";

/**
 * Who's signed in: the user their session belongs to, or the one that user was
 * merged into. Use this rather than getAuthUserId everywhere. A deleted account
 * counts as signed out, so every session it had stops working straight away.
 */
export async function currentUserId(ctx: QueryCtx): Promise<Id<"users"> | null> {
  const userId = await getAuthUserId(ctx);
  if (userId === null) return null;
  const id = ctx.db.normalizeId("users", userId);
  const user = id && (await ctx.db.get("users", id));
  if (!user || user.deletedAt !== undefined) return null;
  const owner = user.mergedInto ? await ctx.db.get("users", user.mergedInto) : user;
  if (!owner || owner.deletedAt !== undefined) return null;
  return owner._id;
}

export async function userByEmail(ctx: QueryCtx, email: string) {
  const matches = await ctx.db
    .query("users")
    .withIndex("by_email", (q) => q.eq("email", email.trim().toLowerCase()))
    .collect();
  return matches.find((u) => u.mergedInto === undefined && u.deletedAt === undefined) ?? null;
}

/** Jobs keep the original owner id. It never becomes active again after deletion. */
export async function activeUser(ctx: QueryCtx, userId: Id<"users">): Promise<boolean> {
  const user = await ctx.db.get("users", userId);
  if (!user || user.deletedAt !== undefined) return false;
  if (!user.mergedInto) return true;
  const owner = await ctx.db.get("users", user.mergedInto);
  return owner !== null && owner.deletedAt === undefined;
}

/** The raw authenticated subject, including a permanently retired account. */
export async function subjectUser(ctx: QueryCtx) {
  const subject = await getAuthUserId(ctx);
  const id = subject && ctx.db.normalizeId("users", subject);
  return id ? await ctx.db.get("users", id) : null;
}
