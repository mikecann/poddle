import feedbackTest from "@convex-dev/feedback/test";
import { register as registerStateMachines } from "@convex-dev/state-machines/test";
import { convexTest } from "convex-test";
import { mutationGeneric, queryGeneric, type FunctionReference } from "convex/server";
import { v } from "convex/values";
import { afterEach, describe, expect, test, vi } from "vitest";
import { api, components, internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { internalMutation, type MutationCtx } from "../convex/_generated/server";
import schema from "../convex/schema";
import { MAX_UPLOAD_BYTES, safeDeleteStoredFile } from "../convex/uploads";
import { modules, signedIn, type T } from "./helpers";

function world(options: { failPart?: number; failAbort?: boolean } = {}) {
  vi.useFakeTimers();
  vi.setSystemTime(new Date("2026-11-23T04:00:00Z"));
  vi.stubEnv("CONVEX_SITE_URL", "http://127.0.0.1:3451");
  const raw = convexTest(schema, {
    ...modules,
    "../convex/uploads.ts": async () => {
      const actual = await import("../convex/uploads");
      const wrapped = actual.putPart as unknown as { _handler: (ctx: MutationCtx, args: { token: string; uploadId: string; part: number; bytes: ArrayBuffer }) => Promise<null> };
      return {
        ...actual,
        putPart: internalMutation({
          args: { token: v.string(), uploadId: v.string(), part: v.number(), bytes: v.bytes() }, returns: v.null(),
          handler: async (ctx, args) => {
            if (args.part === options.failPart) throw new Error("private fixture failure: hidden-secret");
            return await wrapped._handler(ctx, args);
          },
        }),
        ...(options.failAbort ? { abortTransfer: internalMutation({ args: { token: v.string(), uploadId: v.string() }, returns: v.null(), handler: async () => { throw new Error("private cleanup failure"); } }) } : {}),
      };
    },
  });
  registerStateMachines(raw);
  const component = raw.registerComponent<typeof components.feedback & {
    fileFixture: {
      remove: FunctionReference<"mutation", "internal", { id: string }, null>;
      exists: FunctionReference<"query", "internal", { id: string }, boolean>;
    };
  }>("feedback", feedbackTest.schema, {
    ...feedbackTest.modules,
    "./component/fileFixture.ts": async () => ({
      remove: mutationGeneric({ args: { id: v.id("_storage") }, handler: async (ctx, { id }) => { await ctx.storage.delete(id); return null; } }),
      exists: queryGeneric({ args: { id: v.id("_storage") }, handler: async (ctx, { id }) => (await ctx.db.system.get("_storage", id)) !== null }),
    }),
  });
  return { t: signedIn(raw, "uploader@review.test"), component };
}

afterEach(() => { vi.clearAllTimers(); vi.useRealTimers(); vi.unstubAllEnvs(); });

async function capability(t: T, target: "import" | "chef" = "import") {
  const url = target === "import" ? await t.mutation(api.overcastImport.generateUploadUrl, {}) : await t.mutation(api.chef.generateUploadUrl, {});
  return { path: new URL(url).pathname, token: new URL(url).pathname.split("/").at(-1)! };
}

function heldBody() {
  let release: () => void = () => {};
  let entered: () => void = () => {};
  const ready = new Promise<void>((resolve) => { entered = resolve; });
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const body = new ReadableStream<Uint8Array>({
    async pull(controller) {
      entered();
      await gate;
      controller.enqueue(new Uint8Array([1, 2, 3]));
      controller.close();
    },
  }, { highWaterMark: 0 });
  return { body, ready, release };
}

/** A body of `bytes`, and whether whoever got it read it to the end. */
function watchedBody(bytes: number) {
  let left = bytes;
  let ended = false;
  const body = new ReadableStream<Uint8Array>({
    pull(controller) {
      const piece = new Uint8Array(Math.min(left, 1024 * 1024));
      left -= piece.byteLength;
      if (piece.byteLength) controller.enqueue(piece);
      else { ended = true; controller.close(); }
    },
  }, { highWaterMark: 0 });
  return { body, readToTheEnd: () => ended };
}

describe("upload review regressions", { timeout: 60_000 }, () => {
  test("a capability is claimed before reading its body and rejects concurrent POSTs with CORS", async () => {
    const { t } = world();
    const { path, token } = await capability(t);
    const held = heldBody();
    const first = t.raw.fetch(path, { method: "POST", body: held.body, duplex: "half" } as RequestInit);
    await held.ready;
    expect(await t.raw.query(internal.uploads.ticket, { token })).toBe(false);
    const racing = await t.raw.fetch(path, { method: "POST", body: "second upload" });
    expect(racing.status).toBe(403);
    expect(racing.headers.get("Access-Control-Allow-Origin")).toBe("*");
    held.release();
    expect((await first).status).toBe(200);
    expect((await t.raw.fetch(path, { method: "POST", body: "replay" })).status).toBe(403);
    expect(await t.run((ctx) => ctx.db.query("uploadClaims").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").collect())).toHaveLength(1);
  });

  test("a large file is stored part by part while it arrives, and comes out whole", async () => {
    const { t } = world();
    const { path } = await capability(t);
    const file = new Uint8Array(1_300_000).map((_, i) => (i * 31) % 251);
    const storedSoFar: number[] = [];
    let at = 0;
    const body = new ReadableStream<Uint8Array>({
      async pull(controller) {
        storedSoFar.push((await t.run((ctx) => ctx.db.query("ownedUploads").collect())).length);
        // An odd size, so the pieces that arrive don't line up with the parts.
        const piece = file.slice(at, at += 200_001);
        if (piece.byteLength) controller.enqueue(piece);
        else controller.close();
      },
    }, { highWaterMark: 0 });
    const response = await t.raw.fetch(path, { method: "POST", body, duplex: "half" } as RequestInit);
    expect(response.status).toBe(200);
    // Two whole parts were already stored, so only the last bit was still in memory.
    expect(storedSoFar.at(-1)).toBe(2);
    const { storageId } = await response.json() as { storageId: Id<"_storage"> };
    const digest = async (bytes: BufferSource) => Buffer.from(await crypto.subtle.digest("SHA-256", bytes)).toString("hex");
    expect(await t.run(async (ctx) => await digest(await (await ctx.storage.get(storageId))!.arrayBuffer()))).toBe(await digest(file));
  });

  test("a stream that turns out too big is refused, and the parts it had stored go", async () => {
    const { t } = world();
    const { path } = await capability(t);
    const { body } = watchedBody(MAX_UPLOAD_BYTES + 1);
    const response = await t.raw.fetch(path, { method: "POST", body, duplex: "half" } as RequestInit);
    expect(response.status).toBe(413);
    expect(await t.run(async (ctx) => [await ctx.db.query("ownedUploads").collect(), await ctx.db.system.query("_storage").collect()])).toEqual([[], []]);
  });

  // A real server drops the connection when it's answered with half the file still to come, so the
  // phone would say it was offline (and Chef's queue would keep trying) instead of saying why.
  test.each([
    { why: "it says it's too big", status: 413, bytes: MAX_UPLOAD_BYTES + 3 * 1024 * 1024, headers: { "Content-Length": String(MAX_UPLOAD_BYTES + 3 * 1024 * 1024) } },
    { why: "it turns out too big", status: 413, bytes: MAX_UPLOAD_BYTES + 3 * 1024 * 1024 },
    { why: "its link is spent", status: 403, bytes: 3 * 1024 * 1024, spent: true },
    { why: "a part couldn't be stored", status: 500, bytes: 3 * 1024 * 1024, failPart: 1 },
  ])("the whole file is read before it's refused because $why", async ({ status, bytes, headers, spent, failPart }) => {
    const { t } = world({ failPart });
    const { path } = await capability(t);
    if (spent) expect((await t.raw.fetch(path, { method: "POST", body: "first" })).status).toBe(200);
    const { body, readToTheEnd } = watchedBody(bytes);
    const response = await t.raw.fetch(path, { method: "POST", body, headers, duplex: "half" } as RequestInit);
    expect(response.status).toBe(status);
    expect(readToTheEnd()).toBe(true);
  });

  test("account retirement while a request body is held returns a CORS error and consumes the capability", async () => {
    const { t } = world();
    const { path, token } = await capability(t);
    const userId = await t.userId();
    const held = heldBody();
    const response = t.raw.fetch(path, { method: "POST", body: held.body, duplex: "half" } as RequestInit);
    await held.ready;
    await t.run((ctx) => ctx.db.patch("users", userId, { deletedAt: Date.now() }));
    held.release();
    const result = await response;
    expect(result.status).toBe(403);
    expect(result.headers.get("Access-Control-Allow-Origin")).toBe("*");
    expect(await t.raw.query(internal.uploads.ticket, { token })).toBe(false);
    expect(await t.run((ctx) => ctx.db.query("uploadClaims").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").collect())).toEqual([]);
  });

  test.each(["import", "chef"] as const)("a %s storage failure returns CORS without private details and cleans partial files", async (target) => {
    const { t } = world({ failPart: 1 });
    const { path } = await capability(t, target);
    const result = await t.raw.fetch(path, { method: "POST", body: new Uint8Array(600 * 1024) });
    expect(result.status).toBe(500);
    expect(result.headers.get("Access-Control-Allow-Origin")).toBe("*");
    expect(await result.text()).not.toMatch(/hidden-secret|private|fixture|Uncaught/);
    expect((await t.raw.fetch(path, { method: "POST", body: "retry old capability" })).status).toBe(403);
    expect(await t.run((ctx) => ctx.db.query("uploadClaims").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").collect())).toEqual([]);
    expect(await t.raw.query(components.feedback.attachments.ownedUploadCount, { userId: await t.userId(), limit: 100 })).toBe(0);
  });

  test("an interrupted abort never reopens a capability and expiry still removes its owned chunks", async () => {
    const { t } = world({ failPart: 1, failAbort: true });
    const { path } = await capability(t);
    expect((await t.raw.fetch(path, { method: "POST", body: new Uint8Array(600 * 1024) })).status).toBe(500);
    expect((await t.raw.fetch(path, { method: "POST", body: "retry" })).status).toBe(403);
    expect(await t.run((ctx) => ctx.db.query("uploadClaims").collect())).toHaveLength(1);
    const [part] = await t.run((ctx) => ctx.db.query("ownedUploads").collect());
    expect(part).toBeDefined();
    vi.setSystemTime(Date.now() + 61 * 60_000);
    await t.raw.mutation(internal.uploads.expire, {});
    expect(await t.run((ctx) => ctx.db.query("uploadClaims").collect())).toEqual([]);
    expect(await t.run(async (ctx) => (await ctx.storage.get(part!.storageId)) !== null)).toBe(false);
  });

  test("different transfers cannot append, compact, finish or abort the claimed ticket", async () => {
    const { t } = world();
    const { token } = await capability(t);
    expect(await t.raw.mutation(internal.uploads.claimTransfer, { token, uploadId: "first" })).toBe(true);
    expect(await t.raw.mutation(internal.uploads.claimTransfer, { token, uploadId: "other" })).toBe(false);
    await t.raw.mutation(internal.uploads.putPart, { token, uploadId: "first", part: 0, bytes: new Uint8Array([1]).buffer });
    await expect(t.raw.mutation(internal.uploads.putPart, { token, uploadId: "other", part: 0, bytes: new Uint8Array([2]).buffer })).rejects.toThrow();
    await expect(t.raw.mutation(internal.uploads.compact, { token, uploadId: "other" })).rejects.toThrow();
    await expect(t.raw.mutation(internal.uploads.finish, { token, uploadId: "other", parts: 1, contentType: "text/xml" })).rejects.toThrow();
    await t.raw.mutation(internal.uploads.abortTransfer, { token, uploadId: "other" });
    expect(await t.raw.query(internal.uploads.transferOpen, { token, uploadId: "first" })).toBe(true);
    await t.raw.mutation(internal.uploads.abortTransfer, { token, uploadId: "first" });
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").collect())).toEqual([]);
  });

  test("late source cleanup and repeated file removal succeed after the source disappeared", async () => {
    const { t } = world();
    const userId = await t.userId();
    const storageId = await t.run((ctx) => ctx.storage.store(new Blob(["source"])));
    const batchId = await t.raw.mutation(internal.overcastImport.createBatch, { userId, storageId, assumedSpeed: 2 });
    await t.run(async (ctx) => { await ctx.storage.delete(storageId); await ctx.db.delete("importBatches", batchId); });
    await expect(t.raw.mutation(internal.uploads.consumeImportSource, { batchId, storageId })).resolves.toBeNull();
    expect(await t.run((ctx) => safeDeleteStoredFile(ctx, storageId))).toBe(false);
  });

  test("expiry clears dangling root and component ownership rows without stalling", async () => {
    const { t, component } = world();
    for (const target of ["import", "chef"] as const) {
      const { path } = await capability(t, target);
      const result = await t.raw.fetch(path, { method: "POST", body: "file bytes" });
      expect(result.status).toBe(200);
      const { storageId } = await result.json() as { storageId: string };
      if (target === "import") await t.run((ctx) => ctx.storage.delete(storageId as Id<"_storage">));
      else await t.raw.mutation(component.fileFixture.remove, { id: storageId });
    }
    vi.setSystemTime(Date.now() + 61 * 60_000);
    await expect(t.raw.mutation(internal.uploads.expire, {})).resolves.toBeGreaterThanOrEqual(2);
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").collect())).toEqual([]);
    expect(await t.raw.query(components.feedback.attachments.ownedUploadCount, { userId: await t.userId(), limit: 100 })).toBe(0);
  });
});
