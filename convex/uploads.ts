import { ConvexError, v } from "convex/values";
import { components, internal } from "./_generated/api";
import type { Id } from "./_generated/dataModel";
import { httpAction, internalMutation, internalQuery, type MutationCtx, type QueryCtx, env } from "./_generated/server";

// Upload URLs are expiring capabilities. File chunks and their ownership are
// committed together, so a stopped HTTP request cannot leave an ownerless blob.
const LIFETIME_MS = 60 * 60_000;
const CHUNK_BYTES = 512 * 1024;
export const MAX_UPLOAD_BYTES = 16 * 1024 * 1024;
const MAX_PARTS = MAX_UPLOAD_BYTES / CHUNK_BYTES;
const cors = { "Access-Control-Allow-Origin": "*" };

async function active(ctx: QueryCtx, userId: Id<"users">) {
  const user = await ctx.db.get("users", userId);
  return user !== null && user.deletedAt === undefined && user.mergedInto === undefined;
}

export async function uploadUrl(ctx: MutationCtx, userId: Id<"users">, target: "import" | "chef") {
  if (!(await active(ctx, userId))) throw new ConvexError({ code: "unauthenticated", message: "Sign in first" });
  const token = crypto.randomUUID();
  await ctx.db.insert("uploadTickets", { userId, token, target, expiresAt: Date.now() + LIFETIME_MS });
  return `${env.CONVEX_SITE_URL}/uploads/${token}`;
}

async function validTicket(ctx: QueryCtx, token: string) {
  const ticket = await ctx.db.query("uploadTickets").withIndex("by_token", (q) => q.eq("token", token)).unique();
  return ticket && ticket.expiresAt > Date.now() && await active(ctx, ticket.userId) ? ticket : null;
}

async function transferClaim(ctx: QueryCtx, ticketId: Id<"uploadTickets">) {
  return await ctx.db.query("uploadClaims").withIndex("by_ticket", (q) => q.eq("ticketId", ticketId)).unique();
}

async function claimMatches(ctx: QueryCtx, permit: NonNullable<Awaited<ReturnType<typeof validTicket>>>, uploadId: string) {
  const claim = await transferClaim(ctx, permit._id);
  return claim?.uploadId === uploadId && claim.userId === permit.userId && claim.expiresAt > Date.now();
}

async function claimOnce(ctx: MutationCtx, permit: NonNullable<Awaited<ReturnType<typeof validTicket>>>, uploadId: string) {
  const existing = await transferClaim(ctx, permit._id);
  if (existing) return await claimMatches(ctx, permit, uploadId);
  await ctx.db.insert("uploadClaims", { ticketId: permit._id, userId: permit.userId, uploadId, expiresAt: permit.expiresAt });
  return true;
}

export const claimTransfer = internalMutation({
  args: { token: v.string(), uploadId: v.string() }, returns: v.boolean(),
  handler: async (ctx, { token, uploadId }) => {
    const permit = await validTicket(ctx, token);
    return permit !== null && await claimOnce(ctx, permit, uploadId);
  },
});

export const transferOpen = internalQuery({
  args: { token: v.string(), uploadId: v.string() }, returns: v.boolean(),
  handler: async (ctx, { token, uploadId }) => {
    const permit = await validTicket(ctx, token);
    return permit !== null && await claimMatches(ctx, permit, uploadId);
  },
});

export const ticket = internalQuery({
  args: { token: v.string() }, returns: v.boolean(),
  handler: async (ctx, { token }) => {
    const permit = await validTicket(ctx, token);
    return permit !== null && await transferClaim(ctx, permit._id) === null;
  },
});

export const putPart = internalMutation({
  args: { token: v.string(), uploadId: v.string(), part: v.number(), bytes: v.bytes() }, returns: v.null(),
  handler: async (ctx, { token, uploadId, part, bytes }) => {
    const permit = await validTicket(ctx, token);
    if (!permit) throw new Error("Upload expired; please try again");
    if (bytes.byteLength > CHUNK_BYTES || !Number.isInteger(part) || part < 0 || part >= MAX_PARTS) throw new Error("Invalid upload chunk");
    if (part === 0) await claimOnce(ctx, permit, uploadId);
    if (!(await claimMatches(ctx, permit, uploadId))) throw new Error("Upload expired; please try again");
    if (permit.target === "chef") {
      await ctx.runMutation(components.feedback.attachments.storePart, { userId: permit.userId, uploadId, part, bytes, expiresAt: permit.expiresAt });
    } else {
      const previous = await ctx.db.query("ownedUploads").withIndex("by_upload", (q) => q.eq("uploadId", uploadId).eq("part", part)).first();
      if (previous) throw new Error("Upload chunk already received");
      const storageId = await ctx.storage.store(new Blob([bytes]));
      await ctx.db.insert("ownedUploads", { userId: permit.userId, storageId, uploadId, part, expiresAt: permit.expiresAt });
    }
    return null;
  },
});

export const compact = internalMutation({
  args: { token: v.string(), uploadId: v.string() }, returns: v.boolean(),
  handler: async (ctx, { token, uploadId }) => {
    const permit = await validTicket(ctx, token);
    if (!permit || !(await claimMatches(ctx, permit, uploadId))) throw new Error("Upload expired; please try again");
    if (permit.target === "chef") return await ctx.runMutation(components.feedback.attachments.compactUpload, { userId: permit.userId, uploadId });
    const rows = await ctx.db.query("ownedUploads").withIndex("by_upload", (q) => q.eq("uploadId", uploadId)).take(9);
    if (rows.length <= 8) return false;
    const group = rows.slice(0, 8);
    const blobs: Blob[] = [];
    let span = 0;
    for (const row of group) {
      if (row.userId !== permit.userId || row.part !== group[0]!.part! + span) throw new Error("Incomplete upload");
      const blob = await ctx.storage.get(row.storageId);
      if (!blob) throw new Error("Upload chunk expired");
      blobs.push(blob);
      span += row.span ?? 1;
    }
    const storageId = await ctx.storage.store(new Blob(blobs));
    await ctx.db.insert("ownedUploads", { userId: permit.userId, storageId, uploadId, part: group[0]!.part, span, expiresAt: permit.expiresAt });
    for (const row of group) { await safeDeleteStoredFile(ctx, row.storageId); await ctx.db.delete("ownedUploads", row._id); }
    return true;
  },
});

export const finish = internalMutation({
  args: { token: v.string(), uploadId: v.string(), parts: v.number(), contentType: v.string() }, returns: v.string(),
  handler: async (ctx, { token, uploadId, parts, contentType }) => {
    const permit = await validTicket(ctx, token);
    if (!permit || !(await claimMatches(ctx, permit, uploadId))) throw new Error("Upload expired; please try again");
    let storageId: string;
    if (permit.target === "chef") {
      storageId = await ctx.runMutation(components.feedback.attachments.finishUpload, { userId: permit.userId, uploadId, parts, contentType, expiresAt: permit.expiresAt });
    } else {
      const rows = await ctx.db.query("ownedUploads").withIndex("by_upload", (q) => q.eq("uploadId", uploadId)).take(9);
      if (!rows.length || rows.length > 8) throw new Error("Incomplete upload");
      const blobs: Blob[] = [];
      let span = 0;
      for (const row of rows) {
        if (row.userId !== permit.userId || row.part !== span) throw new Error("Incomplete upload");
        const blob = await ctx.storage.get(row.storageId);
        if (!blob) throw new Error("Upload chunk expired");
        blobs.push(blob);
        span += row.span ?? 1;
      }
      if (span !== parts) throw new Error("Incomplete upload");
      const id = await ctx.storage.store(new Blob(blobs, { type: contentType }));
      await ctx.db.insert("ownedUploads", { userId: permit.userId, storageId: id, expiresAt: permit.expiresAt });
      for (const row of rows) { await safeDeleteStoredFile(ctx, row.storageId); await ctx.db.delete("ownedUploads", row._id); }
      storageId = id;
    }
    const claim = await transferClaim(ctx, permit._id);
    if (claim) await ctx.db.delete("uploadClaims", claim._id);
    await ctx.db.delete("uploadTickets", permit._id);
    return storageId;
  },
});

export const abortTransfer = internalMutation({
  args: { token: v.string(), uploadId: v.string() }, returns: v.null(),
  handler: async (ctx, { token, uploadId }) => {
    const permit = await ctx.db.query("uploadTickets").withIndex("by_token", (q) => q.eq("token", token)).unique();
    if (!permit) return null;
    const claim = await transferClaim(ctx, permit._id);
    if (!claim || claim.uploadId !== uploadId || claim.userId !== permit.userId) return null;
    if (permit.target === "chef") {
      await ctx.runMutation(components.feedback.attachments.abortUpload, { userId: permit.userId, uploadId });
    } else {
      const parts = await ctx.db.query("ownedUploads").withIndex("by_upload", (q) => q.eq("uploadId", uploadId)).take(MAX_PARTS + 1);
      for (const row of parts) {
        if (row.userId !== permit.userId) continue;
        await safeDeleteStoredFile(ctx, row.storageId);
        await ctx.db.delete("ownedUploads", row._id);
      }
    }
    await ctx.db.delete("uploadClaims", claim._id);
    await ctx.db.delete("uploadTickets", permit._id);
    return null;
  },
});

export const receive = httpAction(async (ctx, request) => {
  const token = new URL(request.url).pathname.split("/").at(-1) ?? "";
  const reader = request.body?.getReader();
  /** Answering before the whole file has arrived drops the connection, and whoever sent it never sees why. */
  const refuse = async (message: string, status: number) => {
    try { while (reader && !(await reader.read()).done) { /* Thrown away. */ } } catch { /* They've gone. */ }
    return new Response(message, { status, headers: cors });
  };
  const tooLarge = () => refuse("Files must be 16 MB or smaller. Please choose a smaller file.", 413);
  if (Number(request.headers.get("content-length") ?? 0) > MAX_UPLOAD_BYTES) return await tooLarge();
  const uploadId = crypto.randomUUID();
  let claimed = false;
  let completed = false;
  try {
    claimed = await ctx.runMutation(internal.uploads.claimTransfer, { token, uploadId });
    if (!claimed) return await refuse("Upload expired. Please choose the file again.", 403);
    if (!reader) return await refuse("Choose a file to upload", 400);
    // Each part is stored as soon as it's full: an action has 64 MB of memory, and holding a
    // 16 MB file here to cut it up takes more than that.
    const buffer = new Uint8Array(CHUNK_BYTES);
    let filled = 0;
    let size = 0;
    let parts = 0;
    const storePart = async () => {
      await ctx.runMutation(internal.uploads.putPart, { token, uploadId, part: parts, bytes: buffer.slice(0, filled).buffer });
      parts++;
      filled = 0;
    };
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > MAX_UPLOAD_BYTES) return await tooLarge();
      for (let at = 0; at < value.byteLength; ) {
        const piece = value.subarray(at, at + CHUNK_BYTES - filled);
        buffer.set(piece, filled);
        filled += piece.byteLength;
        at += piece.byteLength;
        if (filled === CHUNK_BYTES) await storePart();
      }
    }
    if (filled) await storePart();
    if (!parts) return await refuse("Choose a file to upload", 400);
    while (await ctx.runMutation(internal.uploads.compact, { token, uploadId })) { /* Reduce file reads below the mutation's limit. */ }
    const storageId = await ctx.runMutation(internal.uploads.finish, { token, uploadId, parts, contentType: request.headers.get("content-type") ?? "application/octet-stream" });
    completed = true;
    return new Response(JSON.stringify({ storageId }), { headers: { ...cors, "Content-Type": "application/json" } });
  } catch {
    let open = false;
    try { open = claimed && await ctx.runQuery(internal.uploads.transferOpen, { token, uploadId }); } catch { /* A failed check never exposes the underlying error. */ }
    return await refuse("Upload failed. Please choose the file again.", claimed && !open ? 403 : 500);
  } finally {
    if (claimed && !completed) {
      try { await ctx.runMutation(internal.uploads.abortTransfer, { token, uploadId }); } catch { /* Owned chunks remain recoverable by expiry or account deletion. */ }
    }
  }
});

export const preflight = httpAction(async () => new Response(null, { status: 204, headers: { ...cors, "Access-Control-Allow-Methods": "POST, OPTIONS", "Access-Control-Allow-Headers": "Content-Type" } }));

/** A repeated sweep or a late parser completion may find a file already gone. */
export async function safeDeleteStoredFile(ctx: MutationCtx, storageId: Id<"_storage">): Promise<boolean> {
  if (!(await ctx.db.system.get("_storage", storageId))) return false;
  await ctx.storage.delete(storageId);
  return true;
}

export async function sweepOwnedUploads(ctx: MutationCtx, userId: Id<"users">, budget: number) {
  const rows = await ctx.db.query("ownedUploads").withIndex("by_user", (q) => q.eq("userId", userId)).take(budget);
  for (const row of rows) { await safeDeleteStoredFile(ctx, row.storageId); await ctx.db.delete("ownedUploads", row._id); }
  return rows.length;
}

export async function sweepUploadTickets(ctx: MutationCtx, userId: Id<"users">, budget: number) {
  const rows = await ctx.db.query("uploadTickets").withIndex("by_user", (q) => q.eq("userId", userId)).take(budget);
  for (const row of rows) await ctx.db.delete("uploadTickets", row._id);
  return rows.length;
}

export async function claimImportUpload(ctx: MutationCtx, userId: Id<"users">, storageId: Id<"_storage">) {
  const owned = await ctx.db.query("ownedUploads").withIndex("by_storage", (q) => q.eq("storageId", storageId)).unique();
  if (!owned || owned.userId !== userId || owned.uploadId !== undefined || owned.expiresAt <= Date.now()) {
    throw new Error("That upload has expired. Choose the file again.");
  }
  await ctx.db.delete("ownedUploads", owned._id);
}

export const consumeImportSource = internalMutation({
  args: { batchId: v.id("importBatches"), storageId: v.id("_storage") }, returns: v.null(),
  handler: async (ctx, { batchId, storageId }) => {
    const batch = await ctx.db.get("importBatches", batchId);
    if (batch && batch.storageId !== storageId) return null;
    await safeDeleteStoredFile(ctx, storageId);
    if (batch) await ctx.db.patch("importBatches", batchId, { storageId: undefined });
    return null;
  },
});

export const expire = internalMutation({
  args: {}, returns: v.number(),
  handler: async (ctx) => {
    const now = Date.now();
    const files = await ctx.db.query("ownedUploads").withIndex("by_expiresAt", (q) => q.lte("expiresAt", now)).take(100);
    for (const row of files) { await safeDeleteStoredFile(ctx, row.storageId); await ctx.db.delete("ownedUploads", row._id); }
    const tickets = await ctx.db.query("uploadTickets").withIndex("by_expiresAt", (q) => q.lte("expiresAt", now)).take(100);
    for (const row of tickets) await ctx.db.delete("uploadTickets", row._id);
    const claims = await ctx.db.query("uploadClaims").withIndex("by_expiresAt", (q) => q.lte("expiresAt", now)).take(100);
    for (const claim of claims) await ctx.db.delete("uploadClaims", claim._id);
    const chef = await ctx.runMutation(components.feedback.attachments.expireUploads, { limit: 100 });
    const snapshots = await ctx.runMutation(components.feedback.chefSnapshots.purgeOrphans, { limit: 100 });
    await ctx.scheduler.runAfter(0, internal.uploads.collectOrphans, {});
    return files.length + tickets.length + claims.length + chef + snapshots;
  },
});

/** Old versions issued raw upload URLs, so some files have no ownership row. */
export const collectOrphans = internalMutation({
  args: {}, returns: v.number(),
  handler: async (ctx) => {
    const cursor = await ctx.db.query("storageGc").withIndex("by_key", (q) => q.eq("key", "uploads")).unique();
    const afterTime = cursor?.afterTime ?? 0;
    const afterId = cursor?.afterId ?? "";
    const rows = await ctx.db.system.query("_storage")
      .withIndex("by_creation_time", (q) => q.gte("_creationTime", afterTime).lt("_creationTime", Date.now() - LIFETIME_MS))
      // Equal timestamps need the id tie-breaker; the creation-time index bounds the scan.
      // eslint-disable-next-line @convex-dev/no-filter-in-query -- The indexed creation-time range needs an id tie-breaker for files with equal timestamps.
      .filter((q) => q.or(q.gt(q.field("_creationTime"), afterTime), q.gt(q.field("_id"), afterId))).take(100);
    let removed = 0;
    for (const row of rows) {
      const owner = await ctx.db.query("ownedUploads").withIndex("by_storage", (q) => q.eq("storageId", row._id)).first();
      const batch = await ctx.db.query("importBatches").withIndex("by_storageId", (q) => q.eq("storageId", row._id)).first();
      if (!owner && !batch && await safeDeleteStoredFile(ctx, row._id)) removed++;
    }
    const last = rows.at(-1);
    const position = rows.length === 100 && last ? { afterTime: last._creationTime, afterId: last._id } : { afterTime: 0, afterId: "" };
    if (cursor) await ctx.db.patch("storageGc", cursor._id, position);
    else await ctx.db.insert("storageGc", { key: "uploads", ...position });
    const chef = await ctx.runMutation(components.feedback.attachments.collectOrphans, { limit: 100 });
    return removed + chef;
  },
});
