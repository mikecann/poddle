// Security regression on a real, disposable backend. No real provider or APNs credentials.
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { pathToFileURL } from "node:url";
import { ConvexHttpClient } from "convex/browser";
import { startWorld } from "../e2e/world/world.mjs";

export async function verifyDeletedSessions(world) {
  for (const key of ["convexUrl", "siteUrl", "fixtureUrl"]) assert.equal(new URL(world[key]).hostname, "127.0.0.1");
  const publicClient = new ConvexHttpClient(world.convexUrl);
  const email = "friend@poddle.test";
  async function signIn() {
    const nonce = randomBytes(24).toString("hex");
    const response = await fetch(`${world.fixtureUrl}/apple/_token`, {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ email, nonce: createHash("sha256").update(nonce).digest("hex") }),
    });
    assert(response.ok);
    const { identityToken } = await response.json();
    const result = await publicClient.action("auth:signInWithAppleNative", { identityToken, nonce });
    assert.equal(result.status, "complete");
    const client = new ConvexHttpClient(world.convexUrl);
    client.setAuth(result.tokens.accessToken);
    return { client, tokens: result.tokens };
  }
  const a = await signIn();
  const b = await signIn();
  assert.equal(a.tokens.userId, b.tokens.userId);
  const requestId = randomBytes(32).toString("hex");
  const receipt = await a.client.mutation("users:deleteAccount", { requestId });
  const secondRequestId = randomBytes(32).toString("hex");
  assert.deepEqual(await b.client.mutation("users:deleteAccount", { requestId: secondRequestId }), receipt);
  assert.equal(await b.client.query("users:me", {}), null);
  assert.equal((await b.client.query("users:accountStatus", {})).status, "deleted");
  await assert.rejects(b.client.query("settings:getGlobal", {}), /accountDeleted/);
  assert.equal((await publicClient.mutation("auth:refreshSession", { refreshToken: b.tokens.refreshToken })).kind, "noSession");
  let fresh;
  for (let tries = 0; tries < 80; tries++) {
    try { fresh = await signIn(); break; }
    catch (error) {
      if (!String(error).includes("accountDeleting")) throw error;
      await new Promise(resolve => setTimeout(resolve, 250));
    }
  }
  assert(fresh, "Retired provider binding did not become reusable");
  assert.notEqual(fresh.tokens.userId, a.tokens.userId);
  await fresh.client.mutation("settings:updateGlobal", { patch: { skipForwardSeconds: 73 }, at: Date.now() });
  await assert.rejects(b.client.mutation("settings:updateGlobal", { patch: { skipForwardSeconds: 91 }, at: Date.now() }), /accountDeleted/);
  console.log("PASS: immediate session fence, revoked refresh, fresh logical account and rejected old writes");
  console.log("Waiting 65 seconds to exercise old refresh after original JWT expiry");
  await new Promise(resolve => setTimeout(resolve, 65_000));
  assert.equal((await publicClient.mutation("auth:refreshSession", { refreshToken: b.tokens.refreshToken })).kind, "noSession");
  assert.equal((await publicClient.mutation("auth:refreshSession", { refreshToken: a.tokens.refreshToken })).kind, "noSession");
  const secondConfirmed = await publicClient.query("users:deletionReceipt", { requestId: secondRequestId });
  assert.equal(secondConfirmed.deletionId, receipt.deletionId);
  const confirmed = await publicClient.query("users:deletionReceipt", { requestId });
  assert.equal(confirmed.deletionId, receipt.deletionId);
  assert.equal(confirmed.userId, a.tokens.userId);
  const refreshed = await publicClient.mutation("auth:refreshSession", { refreshToken: fresh.tokens.refreshToken });
  assert.equal(refreshed.kind, "rotated");
  fresh.client.setAuth(refreshed.tokens.accessToken);
  assert.equal((await fresh.client.query("settings:getGlobal", {})).skipForwardSeconds, 73);
  console.log("PASS: both retired refreshes rejected after JWT expiry; receipt reconciles without auth; fresh session still works");
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const world = await startWorld();
  try { await verifyDeletedSessions(world); } finally { await world.stop(); }
}
