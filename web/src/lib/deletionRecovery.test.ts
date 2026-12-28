import { describe, expect, test, vi } from "vitest";
import { UnsecuredJWT } from "jose";
import { beginDeletion, confirmDeletion, deletionRequests, deletionSessionUserId, finishDeletion, receiptEndsSession } from "./deletionRecovery";

function storage() {
  const data = new Map<string, string>();
  return { getItem: (key: string) => data.get(key) ?? null, setItem: (key: string, value: string) => { data.set(key, value); } };
}

describe("website deletion recovery", () => {
  test("the current token owner fences stale profile-query results", () => {
    const token = new UnsecuredJWT({}).setSubject("B").encode();
    expect(deletionSessionUserId(token)).toBe("B");
    expect(receiptEndsSession({ kind: "confirmed", userId: "A" }, deletionSessionUserId(token))).toBe(false);
    expect(deletionSessionUserId(null)).toBeNull();
    expect(deletionSessionUserId("invalid")).toBeNull();
  });
  test("a lost reply keeps the same capability after reload and never expires with the JWT", () => {
    const disk = storage();
    const first = beginDeletion(disk, "A", "a".repeat(32));
    expect(deletionRequests(disk)).toEqual([first]);
    finishDeletion(disk, first.requestId);
    expect(deletionRequests(disk)).toEqual([first]);
    expect(receiptEndsSession(first, "A")).toBe(false);
    expect(confirmDeletion(disk, first, "A")).toBe(true);
    expect(receiptEndsSession(deletionRequests(disk)[0]!, null)).toBe(true);
  });

  test("asking again keeps the first request's id and counts as asked just now", () => {
    vi.useFakeTimers();
    try {
      const disk = storage();
      const first = beginDeletion(disk, "A", "a".repeat(32));
      vi.advanceTimersByTime(60 * 60_000);
      const again = beginDeletion(disk, "A", "b".repeat(32));
      expect(again).toEqual({ ...first, at: first.at + 60 * 60_000 });
      expect(deletionRequests(disk)).toEqual([again]);
      expect(confirmDeletion(disk, first, "A")).toBe(true);
      const confirmed = deletionRequests(disk);
      expect(beginDeletion(disk, "A", "c".repeat(32))).toEqual(confirmed[0]);
      expect(deletionRequests(disk)).toEqual(confirmed);
    } finally {
      vi.useRealTimers();
    }
  });

  test("late confirmation for A preserves B and B's own recovery request", () => {
    const disk = storage();
    const a = beginDeletion(disk, "A", "a".repeat(32));
    const b = beginDeletion(disk, "B", "b".repeat(32));
    expect(confirmDeletion(disk, a, "B")).toBe(false);
    expect(confirmDeletion(disk, a, "A")).toBe(true);
    expect(receiptEndsSession(deletionRequests(disk)[0]!, "B")).toBe(false);
    finishDeletion(disk, a.requestId);
    expect(deletionRequests(disk)).toEqual([b]);
  });

  test("a merged alias ends only when its current authenticated status proves deletion", () => {
    const request = { kind: "confirmed" as const, userId: "canonical", requestId: "a".repeat(32) };
    expect(receiptEndsSession(request, "alias")).toBe(false);
    expect(receiptEndsSession(request, "alias", "deleted")).toBe(true);
    expect(receiptEndsSession(request, "freshB", "active")).toBe(false);
    expect(receiptEndsSession(request, "freshB", null)).toBe(false);
    expect(receiptEndsSession({ ...request, kind: "requested" }, "alias", "deleted")).toBe(false);
  });

  test("unreadable saved data doesn't stop someone deleting their account", () => {
    for (const saved of ["{not json", "null", '{"kind":"requested"}', '[{"kind":"requested"}, null]']) {
      const disk = storage();
      disk.setItem("poddle.deletions.v1", saved);
      expect(deletionRequests(disk)).toEqual([]);
      expect(deletionRequests(disk)).toEqual([]);
      const request = beginDeletion(disk, "A", "a".repeat(32));
      expect(deletionRequests(disk)).toEqual([request]);
    }
  });

  test("failure to persist intent aborts before a request may be sent", () => {
    const disk = { ...storage(), setItem: () => { throw new Error("storage unavailable"); } };
    expect(() => beginDeletion(disk, "A", "a".repeat(32))).toThrow("storage unavailable");
  });
});
