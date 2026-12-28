import feedbackTest from "@convex-dev/feedback/test";
import { mutationGeneric, queryGeneric, type FunctionReference } from "convex/server";
import { v } from "convex/values";
import { afterEach, describe, expect, test, vi } from "vitest";
import { api, components, internal } from "../convex/_generated/api";
import type { Id } from "../convex/_generated/dataModel";
import { MAX_UPLOAD_BYTES } from "../convex/uploads";
import { setup, type T } from "./helpers";

function world() {
  vi.useFakeTimers();
  vi.setSystemTime(new Date("2026-11-23T04:00:00Z"));
  vi.stubEnv("CONVEX_SITE_URL", "http://127.0.0.1:3451");
  const t = setup("leaving@storage.test");
  const component = t.raw.registerComponent<typeof components.feedback & {
    storageFixture: {
      exists: FunctionReference<"query", "internal", { id: string }, boolean>;
      snapshots: FunctionReference<"query", "internal", { itemId: string }, { createdBy: string }[]>;
      removeParentOnly: FunctionReference<"mutation", "internal", { itemId: string }, null>;
      legacyFiles: FunctionReference<"mutation", "internal", { userId: string }, { kept: string; orphan: string }>;
      attachAsBefore: FunctionReference<"mutation", "internal", { itemId: string; storageId: string; userId: string }, null>;
    };
  }>("feedback", feedbackTest.schema, {
    ...feedbackTest.modules,
    "./component/storageFixture.ts": async () => ({
      exists: queryGeneric({ args: { id: v.id("_storage") }, handler: async (ctx, { id }) => (await ctx.db.system.get("_storage", id)) !== null }),
      snapshots: queryGeneric({ args: { itemId: v.id("items") }, handler: async (ctx, { itemId }) => ctx.db.query("chefSnapshots").withIndex("by_itemId", (q) => q.eq("itemId", itemId)).collect() }),
      removeParentOnly: mutationGeneric({ args: { itemId: v.id("items") }, handler: async (ctx, { itemId }) => { await ctx.db.delete(itemId); } }),
      attachAsBefore: mutationGeneric({ args: { itemId: v.id("items"), storageId: v.id("_storage"), userId: v.string() }, handler: async (ctx, { itemId, storageId, userId }) => {
        await ctx.db.insert("attachments", { itemId, kind: "screenshot", storageId, mimeType: "image/png", size: 8, createdAt: Date.now(), uploadedBy: userId });
      } }),
      legacyFiles: mutationGeneric({ args: { userId: v.string() }, handler: async (ctx, { userId }) => {
        const itemId = await ctx.db.insert("items", { number: 1, title: "Existing attachments", description: "Keep", state: "submitted", kind: "feature", createdBy: userId, updatedAt: Date.now(), totalAmount: 0, supporterCount: 0 });
        let kept = "";
        for (let i = 0; i < 101; i++) {
          const storageId = await ctx.storage.store(new Blob([`existing-${i}`], { type: "image/png" }));
          await ctx.db.insert("attachments", { itemId, kind: "screenshot", storageId, mimeType: "image/png", size: 10, createdAt: Date.now(), uploadedBy: userId });
          kept = storageId;
        }
        const orphan = await ctx.storage.store(new Blob(["old abandoned screenshot"], { type: "image/png" }));
        return { kept, orphan };
      } }),
    }),
  });
  return { t, component };
}

afterEach(() => { vi.clearAllTimers(); vi.useRealTimers(); vi.unstubAllEnvs(); });

async function upload(t: T, target: "import" | "chef", text: string, contentType = "text/xml") {
  const url = target === "import" ? await t.mutation(api.overcastImport.generateUploadUrl, {}) : await t.mutation(api.chef.generateUploadUrl, {});
  const response = await t.raw.fetch(new URL(url).pathname, { method: "POST", headers: { "Content-Type": contentType }, body: text });
  expect(response.status).toBe(200);
  return (await response.json() as { storageId: string }).storageId;
}

async function finishDeletion(t: T, deletionId: Id<"accountDeletions">) {
  for (let i = 0; i < 100; i++) {
    if ((await t.run((ctx) => ctx.db.get(deletionId)))?.finishedAt !== undefined) return;
    await t.raw.mutation(internal.accountDeletion.step, { deletionId });
  }
  throw new Error("Deletion did not finish");
}

describe("account deletion removes every owned upload and request snapshot", () => {
  test.each([false, true])("prepared and approved member snapshots disappear by source request (approved=%s)", async (approved) => {
    const { t, component } = world();
    const admin = t.as("staying-admin@storage.test");
    const adminId = await admin.userId();
    await t.raw.mutation(component.users.setRole, { userId: adminId, role: "admin" });
    const fileId = await upload(t, "chef", "synthetic screenshot", "image/png");
    const content = { title: "Private request", description: "Private description", transcript: "Private voice transcript" };
    const { itemId } = await t.mutation(api.chef.submitRequestWithMedia, { ...content, screenshotStorageIds: [fileId] });
    // Every snapshot version is created through the exported app API.
    const first = await admin.mutation(api.chef.prepareApproval, { id: itemId });
    await admin.mutation(api.chef.approveSnapshot, first);
    const prepared = await admin.mutation(api.chef.prepareApproval, { id: itemId });
    expect(prepared.snapshotId).not.toBe(first.snapshotId);
    if (approved) await admin.mutation(api.chef.approveSnapshot, prepared);
    expect(await admin.query(api.chef.approvalSnapshot, { snapshotId: prepared.snapshotId })).toMatchObject({ ...content, approved });
    const stored = await t.raw.query(component.storageFixture.snapshots, { itemId });
    expect(stored).toHaveLength(2);
    expect(stored.every((snapshot: { createdBy: string }) => snapshot.createdBy === adminId)).toBe(true);
    const other = await admin.mutation(api.chef.submitRequestWithMedia, { title: "Keep this request", screenshotStorageIds: [] });
    const otherItem = await t.raw.query(component.items.get, { itemId: other.itemId });
    const control = await admin.query(api.chef.approvalSnapshot, { snapshotId: otherItem.snapshotId });

    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finishDeletion(t, deletionId);
    expect(await t.raw.query(component.storageFixture.snapshots, { itemId })).toEqual([]);
    for (const snapshotId of [first.snapshotId, prepared.snapshotId]) expect(await admin.query(api.chef.approvalSnapshot, { snapshotId })).toBeNull();
    expect(await t.raw.query(component.storageFixture.exists, { id: fileId })).toBe(false);
    expect(await t.raw.query(api.chef.approvalSnapshot, { snapshotId: prepared.snapshotId })).toBeNull();
    expect(await admin.query(api.chef.approvalSnapshot, { snapshotId: otherItem.snapshotId })).toEqual(control);
  });

  test("snapshot cleanup spans transactions without dropping the original request early", async () => {
    const { t, component } = world();
    const admin = t.as("reviewer@storage.test");
    await t.raw.mutation(component.users.setRole, { userId: await admin.userId(), role: "admin" });
    const { itemId } = await t.mutation(api.chef.submitRequestWithMedia, { title: "Versions", description: "Private", screenshotStorageIds: [] });
    for (let i = 0; i < 5; i++) {
      const snapshot = await admin.mutation(api.chef.prepareApproval, { id: itemId });
      await admin.mutation(api.chef.approveSnapshot, snapshot);
    }
    expect(await t.raw.query(component.storageFixture.snapshots, { itemId })).toHaveLength(5);
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await t.raw.mutation(internal.accountDeletion.step, { deletionId });
    expect(await t.raw.query(component.items.get, { itemId })).not.toBeNull();
    expect(await t.raw.query(component.storageFixture.snapshots, { itemId })).toHaveLength(1);
    expect((await t.run(ctx => ctx.db.get(deletionId)))?.finishedAt).toBeUndefined();
    await finishDeletion(t, deletionId);
    expect(await t.raw.query(component.storageFixture.snapshots, { itemId })).toEqual([]);
    expect(await t.raw.query(component.items.get, { itemId })).toBeNull();
  });

  test("an admin's automatic text-only approval snapshot disappears", async () => {
    const { t, component } = world();
    const staying = t.as("staying-admin@storage.test");
    for (const userId of [await t.userId(), await staying.userId()]) await t.raw.mutation(component.users.setRole, { userId, role: "admin" });
    await t.mutation(api.chef.submitRequest, { title: "Delete my admin request", description: "Private text" });
    const item = (await t.raw.query(component.items.listByCreator, { userId: await t.userId(), limit: 10 }))[0]!;
    const stored = await t.raw.query(component.items.get, { itemId: item._id });
    expect(await staying.query(api.chef.approvalSnapshot, { snapshotId: stored.snapshotId })).not.toBeNull();
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finishDeletion(t, deletionId);
    expect(await staying.query(api.chef.approvalSnapshot, { snapshotId: stored.snapshotId })).toBeNull();
    expect(await t.raw.query(component.storageFixture.snapshots, { itemId: item._id })).toEqual([]);
  });

  test("legacy source-less snapshots are hidden and removed by bounded maintenance", async () => {
    const { t, component } = world();
    const userId = await t.userId();
    await t.raw.mutation(component.users.setRole, { userId, role: "admin" });
    await t.mutation(api.chef.submitRequest, { title: "Old orphan", description: "Previously retained content" });
    const [orphan, live] = await (async () => {
      const rows = await t.raw.query(component.items.listByCreator, { userId, limit: 10 });
      await t.mutation(api.chef.submitRequest, { title: "Live request" });
      const all = await t.raw.query(component.items.listByCreator, { userId, limit: 10 });
      return [await t.raw.query(component.items.get, { itemId: rows[0]!._id }), await t.raw.query(component.items.get, { itemId: all.find((r: { _id: string }) => r._id !== rows[0]!._id)!._id })];
    })();
    await t.raw.mutation(component.storageFixture.removeParentOnly, { itemId: orphan._id });
    expect(await t.query(api.chef.approvalSnapshot, { snapshotId: orphan.snapshotId })).toBeNull();
    const kept = await t.raw.query(component.storageFixture.snapshots, { itemId: live._id });
    expect(kept).toHaveLength(1);
    for (let i = 0; i < 3; i++) await t.raw.mutation(components.feedback.chefSnapshots.purgeOrphans, { limit: 1 });
    expect(await t.raw.query(component.storageFixture.snapshots, { itemId: orphan._id })).toEqual([]);
    // A field added to a kept row would stop the previous version being deployed again.
    expect(await t.raw.query(component.storageFixture.snapshots, { itemId: live._id })).toEqual(kept);
    expect(await t.query(api.chef.approvalSnapshot, { snapshotId: live.snapshotId })).not.toBeNull();
  });

  test.each(["image/png", "audio/mp4"])("unattached Chef %s and interrupted chunks are removed; another user's uploads stay", async (mime) => {
    const { t, component } = world();
    const staying = t.as("staying@storage.test");
    const own = await upload(t, "chef", "own file", mime);
    const other = await upload(staying, "chef", "other file", mime);
    const url = await t.mutation(api.chef.generateUploadUrl, {});
    const token = new URL(url).pathname.split("/").at(-1)!;
    await t.raw.mutation(internal.uploads.putPart, { token, uploadId: "interrupted-chef", part: 0, bytes: new Uint8Array([1, 2, 3]).buffer });
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finishDeletion(t, deletionId);
    expect(await t.raw.query(component.storageFixture.exists, { id: own })).toBe(false);
    expect(await t.raw.query(component.storageFixture.exists, { id: other })).toBe(true);
    expect(await t.raw.query(components.feedback.attachments.ownedUploadCount, { userId: await t.userId(), limit: 100 })).toBe(0);
    await expect(t.raw.mutation(internal.uploads.putPart, { token, uploadId: "interrupted-chef", part: 1, bytes: new Uint8Array([4]).buffer })).rejects.toThrow();
  });

  test.each(["failed", "before-parse", "unattached", "interrupted"])("OPML source ownership survives %s until deletion removes it", async (mode) => {
    const { t } = world();
    const staying = t.as("staying@storage.test");
    const other = await upload(staying, "import", "another person's OPML") as Id<"_storage">;
    let fileId: Id<"_storage"> | undefined;
    if (mode === "interrupted") {
      const url = await t.mutation(api.overcastImport.generateUploadUrl, {});
      const token = new URL(url).pathname.split("/").at(-1)!;
      await t.raw.mutation(internal.uploads.putPart, { token, uploadId: "interrupted-import", part: 0, bytes: new Uint8Array([1]).buffer });
    } else {
      fileId = await upload(t, "import", "not OPML: private history") as Id<"_storage">;
      if (mode !== "unattached") {
        const batchId = await t.mutation(api.overcastImport.startOvercastImport, { storageId: fileId, assumedSpeed: 2 });
        if (mode === "failed") {
          await t.raw.action(internal.importActions.parse, { batchId, storageId: fileId });
          expect((await t.run((ctx) => ctx.db.get(batchId)))?.state.kind).toBe("failed");
        }
      }
    }
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finishDeletion(t, deletionId);
    if (fileId) expect(await t.run(async (ctx) => (await ctx.storage.get(fileId)) !== null)).toBe(false);
    expect(await t.run(async (ctx) => (await ctx.storage.get(other)) !== null)).toBe(true);
    const userId = await t.userId();
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").withIndex("by_user", (q) => q.eq("userId", userId)).collect())).toEqual([]);
  });

  test("an attached screenshot survives going back to the version before and forward again", async () => {
    const { t, component } = world();
    const { itemId } = await t.mutation(api.chef.submitRequestWithMedia, { title: "Attached by the old version", screenshotStorageIds: [] });
    const [attached, unused] = [await upload(t, "chef", "attached", "image/png"), await upload(t, "chef", "unused", "image/png")];
    // That version attaches a file without clearing its temporary upload record.
    await t.raw.mutation(component.storageFixture.attachAsBefore, { itemId, storageId: attached, userId: await t.userId() });
    vi.advanceTimersByTime(61 * 60_000);
    await t.raw.mutation(internal.uploads.expire, {});
    expect(await t.raw.query(component.storageFixture.exists, { id: attached })).toBe(true);
    expect(await t.raw.query(component.storageFixture.exists, { id: unused })).toBe(false);
    expect(await t.raw.query(components.feedback.attachments.ownedUploadCount, { userId: await t.userId(), limit: 10 })).toBe(0);
    const { deletionId } = await t.mutation(api.users.deleteAccount, {});
    await finishDeletion(t, deletionId);
    expect(await t.raw.query(component.storageFixture.exists, { id: attached })).toBe(false);
  });

  test("consumed OPML and expired unused uploads are removed without deleting live attachments", async () => {
    const { t, component } = world();
    const storageId = await upload(t, "import", '<opml><body/></opml>') as Id<"_storage">;
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 2 });
    await t.raw.action(internal.importActions.parse, { batchId, storageId });
    expect(await t.run((ctx) => ctx.storage.get(storageId))).toBeNull();
    const unattached = await upload(t, "chef", "unused", "audio/mp4");
    const attached = await upload(t, "chef", "attached", "image/png");
    await t.mutation(api.chef.submitRequestWithMedia, { title: "Keep attached", screenshotStorageIds: [attached] });
    vi.setSystemTime(Date.now() + 61 * 60_000);
    await t.raw.mutation(internal.uploads.expire, {});
    expect(await t.raw.query(component.storageFixture.exists, { id: unattached })).toBe(false);
    expect(await t.raw.query(component.storageFixture.exists, { id: attached })).toBe(true);
  });

  test("oversized bodies are rejected before storing any chunk, including streamed bodies", async () => {
    const { t } = world();
    const url = await t.mutation(api.overcastImport.generateUploadUrl, {});
    const path = new URL(url).pathname;
    const declared = await t.raw.fetch(path, { method: "POST", headers: { "Content-Length": String(MAX_UPLOAD_BYTES + 1) }, body: "small actual body" });
    expect(declared.status).toBe(413);
    const stream = new ReadableStream({ start(controller) { controller.enqueue(new Uint8Array(MAX_UPLOAD_BYTES + 1)); controller.close(); } });
    const response = await t.raw.fetch(path, { method: "POST", body: stream, duplex: "half" } as RequestInit);
    expect(response.status).toBe(413);
    expect(await response.text()).toContain("16 MB");
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").collect())).toEqual([]);
  });

  test("legacy storage GC moves past old referenced files and preserves import sources", async () => {
    const { t, component } = world();
    const userId = await t.userId();
    const { orphan, source } = await t.run(async (ctx) => {
      for (let i = 0; i < 101; i++) {
        const storageId = await ctx.storage.store(new Blob([`keep-${i}`]));
        await ctx.db.insert("ownedUploads", { userId, storageId, expiresAt: Date.now() + 24 * 60 * 60_000 });
      }
      return { orphan: await ctx.storage.store(new Blob(["old abandoned OPML"])), source: await ctx.storage.store(new Blob(["active import OPML"])) };
    });
    await t.raw.mutation(internal.overcastImport.createBatch, { userId, storageId: source, assumedSpeed: 2 });
    const chef = await t.raw.mutation(component.storageFixture.legacyFiles, { userId });
    vi.setSystemTime(Date.now() + 2 * 60 * 60_000);
    // A stateless take(100) would see only attached files forever.
    for (let i = 0; i < 3; i++) await t.raw.mutation(internal.uploads.collectOrphans, {});
    expect(await t.run((ctx) => ctx.storage.get(orphan))).toBeNull();
    expect(await t.run(async (ctx) => (await ctx.storage.get(source)) !== null)).toBe(true);
    expect(await t.raw.query(component.storageFixture.exists, { id: chef.orphan })).toBe(false);
    expect(await t.raw.query(component.storageFixture.exists, { id: chef.kept })).toBe(true);
    expect(await t.run((ctx) => ctx.db.query("ownedUploads").collect())).toHaveLength(101);
  });
  test("a parser that never reaches finally releases its source through the failure timer", async () => {
    const { t } = world();
    const storageId = await upload(t, "import", "private source") as Id<"_storage">;
    const batchId = await t.mutation(api.overcastImport.startOvercastImport, { storageId, assumedSpeed: 2 });
    const deadline = await t.run(async ctx => {
      for (const job of await ctx.db.system.query("_scheduled_functions").collect()) {
        if (job.name === "importActions:parse" && job.state.kind === "pending") await ctx.scheduler.cancel(job._id);
      }
      const row = await ctx.db.get(batchId);
      const timer = row!.stateTimers.find(timer => timer.event === "READ_STALLED")!;
      const delivery = await ctx.db.system.get(timer.job);
      return { at: timer.dueAt, args: delivery!.args[0] };
    });
    vi.setSystemTime(deadline.at);
    await t.raw.mutation(internal.machines.deliver, deadline.args as never);
    await t.raw.mutation(internal.overcastImport.discardScratch, { batchId });
    expect(await t.run(ctx => ctx.storage.get(storageId))).toBeNull();
    expect((await t.run(ctx => ctx.db.get(batchId)))?.storageId).toBeUndefined();
    expect((await t.run(ctx => ctx.db.get(batchId)))?.state.kind).toBe("failed");
    expect(await t.query(api.users.me, {})).not.toBeNull();
  });

});
