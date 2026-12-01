"use node";

import { createPrivateKey, sign } from "node:crypto";
import http2 from "node:http2";
import { v } from "convex/values";
import { internal } from "./_generated/api";
import type { Id } from "./_generated/dataModel";
import { internalAction, type ActionCtx } from "./_generated/server";
import { userAction } from "./lib/auth";

// APNs over HTTP/2 with a token-based (ES256 JWT) auth key.
// Env: APNS_KEY_P8 (the .p8 contents, PEM or bare base64), APNS_KEY_ID,
// APNS_TEAM_ID, APNS_TOPIC (bundle id), APNS_ENV ("sandbox" | "production").
// Without them every send is a logged no-op.

type ApnsConfig = { key: string; keyId: string; teamId: string; topic: string; env: "sandbox" | "production" };

export function apnsConfig(): ApnsConfig | null {
  const { APNS_KEY_P8, APNS_KEY_ID, APNS_TEAM_ID, APNS_TOPIC, APNS_ENV } = process.env;
  if (!APNS_KEY_P8 || !APNS_KEY_ID || !APNS_TEAM_ID || !APNS_TOPIC) return null;
  return {
    key: toPem(APNS_KEY_P8),
    keyId: APNS_KEY_ID,
    teamId: APNS_TEAM_ID,
    topic: APNS_TOPIC,
    env: APNS_ENV === "production" ? "production" : "sandbox",
  };
}

function toPem(raw: string): string {
  const s = raw.replace(/\\n/g, "\n").trim();
  if (s.includes("BEGIN PRIVATE KEY")) return s;
  const body = s.replace(/\s+/g, "").match(/.{1,64}/g)?.join("\n") ?? "";
  return `-----BEGIN PRIVATE KEY-----\n${body}\n-----END PRIVATE KEY-----`;
}

const b64url = (b: Buffer | string) => Buffer.from(b).toString("base64url");

let cachedJwt: { token: string; issuedAt: number; keyId: string } | null = null;

/** Provider token. Apple wants it refreshed at most every 20 min and at least hourly. */
export function providerToken(cfg: ApnsConfig, nowMs = Date.now()): string {
  if (cachedJwt && cachedJwt.keyId === cfg.keyId && nowMs - cachedJwt.issuedAt < 50 * 60_000) return cachedJwt.token;
  const iat = Math.floor(nowMs / 1000);
  const input = `${b64url(JSON.stringify({ alg: "ES256", kid: cfg.keyId }))}.${b64url(JSON.stringify({ iss: cfg.teamId, iat }))}`;
  const signature = sign("sha256", Buffer.from(input), { key: createPrivateKey(cfg.key), dsaEncoding: "ieee-p1363" });
  const token = `${input}.${b64url(signature)}`;
  cachedJwt = { token, issuedAt: nowMs, keyId: cfg.keyId };
  return token;
}

type ApnsEnv = "sandbox" | "production";
type SendResult = { token: string; status: number; reason?: string };

/**
 * An alert someone sees, or a silent background push that wakes the app.
 * Apple wants background pushes at priority 5; 10 gets them refused.
 */
type PushKind = { type: "alert"; priority: "10" } | { type: "background"; priority: "5" };
const ALERT: PushKind = { type: "alert", priority: "10" };
const BACKGROUND: PushKind = { type: "background", priority: "5" };

function sendOne(
  session: http2.ClientHttp2Session,
  cfg: ApnsConfig,
  jwt: string,
  token: string,
  payload: string,
  kind: PushKind,
): Promise<SendResult> {
  return new Promise((resolve) => {
    const req = session.request({
      ":method": "POST",
      ":path": `/3/device/${token}`,
      authorization: `bearer ${jwt}`,
      "apns-topic": cfg.topic,
      "apns-push-type": kind.type,
      "apns-priority": kind.priority,
      "content-type": "application/json",
    });
    let status = 0;
    let body = "";
    req.setEncoding("utf8");
    req.on("response", (headers) => (status = Number(headers[":status"] ?? 0)));
    req.on("data", (chunk: string) => (body += chunk));
    req.on("end", () => {
      let reason: string | undefined;
      try {
        reason = body ? (JSON.parse(body) as { reason?: string }).reason : undefined;
      } catch {
        reason = body || undefined;
      }
      resolve({ token, status, reason });
    });
    req.on("error", (e) => resolve({ token, status: 0, reason: e.message }));
    req.setTimeout(10_000, () => {
      req.close();
      resolve({ token, status: 0, reason: "timeout" });
    });
    req.end(payload);
  });
}

type SendSummary = { sent: number; failed: number; skipped?: string };

async function sendAlertToUser(
  ctx: ActionCtx,
  userId: Id<"users">,
  alert: { title: string; body: string; threadId?: string; data?: Record<string, string> },
): Promise<SendSummary> {
  const payload = {
    aps: { alert: { title: alert.title, body: alert.body }, sound: "default", "thread-id": alert.threadId },
    ...alert.data,
  };
  return await sendToUser(ctx, userId, payload, ALERT, `${alert.title}: ${alert.body}`);
}

/** Sends one payload to every device the person is signed in on. `label` is for the logs. */
async function sendToUser(
  ctx: ActionCtx,
  userId: Id<"users">,
  body: Record<string, unknown>,
  kind: PushKind,
  label: string,
): Promise<SendSummary> {
  const cfg = apnsConfig();
  if (!cfg) {
    console.log(`[apns] not configured, skipping: ${label}`);
    return { sent: 0, failed: 0, skipped: "unconfigured" };
  }
  const targets: { token: string; environment?: "sandbox" | "production" }[] = await ctx.runQuery(internal.devices.pushTargets, { userId });
  if (!targets.length) return { sent: 0, failed: 0, skipped: "noDevices" };
  const payload = JSON.stringify(body);
  const jwt = providerToken(cfg);
  let sent = 0;
  let failed = 0;
  const wrongEnvironment: { token: string; environment: ApnsEnv }[] = [];
  const sendAll = async (env: ApnsEnv, tokens: string[]) => {
    const session = http2.connect(env === "production" ? "https://api.push.apple.com" : "https://api.sandbox.push.apple.com");
    session.on("error", (e) => console.error(`[apns] session error: ${e.message}`));
    try {
      return await Promise.all(tokens.map((t) => sendOne(session, cfg, jwt, t, payload, kind)));
    } finally {
      session.close();
    }
  };
  const dead = (r: SendResult) => r.status === 410 || r.reason === "BadDeviceToken" || r.reason === "Unregistered";

  for (const env of ["sandbox", "production"] as const) {
    const tokens = targets.filter((t) => (t.environment ?? cfg.env) === env).map((t) => t.token);
    if (!tokens.length) continue;
    for (const r of await sendAll(env, tokens)) {
      if (r.status === 200) sent++;
      else if (r.reason === "BadDeviceToken") wrongEnvironment.push({ token: r.token, environment: env === "production" ? "sandbox" : "production" });
      else {
        failed++;
        console.warn(`[apns] ${r.status} ${r.reason ?? ""} for …${r.token.slice(-6)}`);
        if (dead(r)) await ctx.runMutation(internal.devices.dropToken, { token: r.token });
      }
    }
  }

  // The app can only guess its environment from the build configuration, and a Release build
  // installed from Xcode or devicectl gets a sandbox token while saying "production". Apple calls that
  // BadDeviceToken, which used to delete a good token. So try the other environment before giving up.
  for (const { token, environment } of wrongEnvironment) {
    const [r] = await sendAll(environment, [token]);
    if (r?.status === 200) {
      sent++;
      await ctx.runMutation(internal.devices.setTokenEnvironment, { token, environment });
    } else {
      failed++;
      // Only a dead answer from the other environment too means the token's gone. A timeout,
      // 5xx or 429 there says nothing about the token, so keep it for the next push.
      if (r && dead(r)) {
        console.warn(`[apns] BadDeviceToken in both environments for …${token.slice(-6)}`);
        await ctx.runMutation(internal.devices.dropToken, { token });
      } else {
        console.warn(`[apns] ${r?.status ?? 0} ${r?.reason ?? ""} retrying …${token.slice(-6)} in ${environment}; keeping it`);
      }
    }
  }
  return { sent, failed };
}

const vSendResult = v.object({ sent: v.number(), failed: v.number(), skipped: v.optional(v.string()) });

export const sendNewEpisodeAlert = internalAction({
  args: { episodeId: v.id("episodes"), userId: v.id("users") },
  returns: vSendResult,
  handler: async (ctx, { episodeId, userId }): Promise<SendSummary> => {
    const alert: { title: string; body: string; podcastId: string } | null = await ctx.runQuery(
      internal.devices.alertForEpisode,
      { episodeId },
    );
    if (!alert) return { sent: 0, failed: 0, skipped: "missingEpisode" };
    return await sendAlertToUser(ctx, userId, {
      title: alert.title,
      body: alert.body,
      threadId: alert.podcastId,
      data: { episodeId, podcastId: alert.podcastId },
    });
  },
});

/**
 * A silent push that wakes the app in the background to sync Up Next and start
 * its downloads (`devices.scheduleSyncWake`). It needs no notification
 * permission, but iOS decides whether and when to deliver it.
 */
export const sendSyncWake = internalAction({
  args: { userId: v.id("users") },
  returns: vSendResult,
  handler: async (ctx, { userId }): Promise<SendSummary> =>
    await sendToUser(ctx, userId, { aps: { "content-available": 1 }, sync: "upNext" }, BACKGROUND, "sync wake"),
});

/** Tells Mike someone new has joined. A failure here must never get in the way of the sign-up, so it runs on its own. */
export const sendSignupAlert = internalAction({
  args: { userId: v.id("users") },
  returns: vSendResult,
  handler: async (ctx, { userId }): Promise<SendSummary> => {
    const alert: { ownerId: Id<"users">; body: string } | null = await ctx.runQuery(internal.users.signupAlert, { userId });
    if (!alert) return { sent: 0, failed: 0, skipped: "noOwner" };
    return await sendAlertToUser(ctx, alert.ownerId, { title: "New Poddle user", body: alert.body, threadId: "signups" });
  },
});

/** Send a test notification to every device you're signed in on. */
export const sendTestPush = userAction({
  args: { message: v.optional(v.string()) },
  returns: vSendResult,
  handler: async (ctx, { message }) => await sendAlertToUser(ctx, ctx.userId, { title: "Poddle", body: message ?? "Test notification" }),
});
