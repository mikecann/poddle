/** A browser keeps the capability until deletion is proved, including across reloads. `at` is when it asked. */
export type DeletionRequest = { kind: "requested" | "confirmed"; requestId: string; userId: string; at: number };
export const deletionStorageKey = "poddle.deletions.v1";
type Store = Pick<Storage, "getItem" | "setItem">;

/** A local sign-out fence, not authentication. The server validates all credentials. */
export function deletionSessionUserId(token: string | null): string | null {
  if (!token) return null;
  try { return decodeJwt(token).sub ?? null; } catch { return null; }
}

export function deletionRequests(storage: Store): DeletionRequest[] {
  const saved = storage.getItem(deletionStorageKey) ?? "[]";
  let raw: unknown;
  // Something unreadable can't be allowed to stop someone deleting their account.
  try { raw = JSON.parse(saved); } catch { return []; }
  if (!Array.isArray(raw)) return [];
  return raw.filter((r): r is DeletionRequest => r && (r.kind === "requested" || r.kind === "confirmed")
    && typeof r.userId === "string" && typeof r.at === "number" && /^[a-zA-Z0-9-]{32,128}$/.test(r.requestId));
}

export function beginDeletion(storage: Store, userId: string, requestId: string): DeletionRequest {
  const requests = deletionRequests(storage);
  const existing = requests.find(r => r.userId === userId);
  if (existing?.kind === "confirmed") return existing;
  // Asking again keeps the id, as the first try may have got through, but it was asked for just now.
  const next: DeletionRequest = { kind: "requested", userId, requestId: existing?.requestId ?? requestId, at: Date.now() };
  storage.setItem(deletionStorageKey, JSON.stringify([...requests.filter(r => r !== existing), next]));
  return next;
}

/** The only forward lifecycle move. A receipt for another owner cannot confirm this request. */
export function confirmDeletion(storage: Store, request: DeletionRequest, receiptUserId: string): boolean {
  if (request.userId !== receiptUserId) return false;
  const requests = deletionRequests(storage);
  if (!requests.some(r => r.requestId === request.requestId && r.userId === request.userId)) return false;
  storage.setItem(deletionStorageKey, JSON.stringify(requests.map(r => r.requestId === request.requestId && r.userId === request.userId ? { ...r, kind: "confirmed" } : r)));
  return true;
}

export function finishDeletion(storage: Store, requestId: string) {
  const requests = deletionRequests(storage);
  if (!requests.some(r => r.requestId === requestId && r.kind === "confirmed")) return;
  storage.setItem(deletionStorageKey, JSON.stringify(requests.filter(r => r.requestId !== requestId)));
}

/** A different active owner stays signed in; a merged alias needs its own deletion proof. */
export function receiptEndsSession(request: Pick<DeletionRequest, "kind" | "userId">, currentUserId: string | null, currentStatus?: "active" | "deleted" | null): boolean {
  return request.kind === "confirmed" && (currentUserId === null || currentUserId === request.userId || currentStatus === "deleted");
}
import { decodeJwt } from "jose";
