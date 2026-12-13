import { describe, expect, it } from "vitest";
import { ScrollbackBuffer } from "../src/terminal.js";

describe("terminal incremental history", () => {
  it("replays only missing bytes across a ring wrap and skips unchanged data", () => {
    const ring = new ScrollbackBuffer(6);
    ring.append(Buffer.from("abcd"));
    const initial = ring.snapshot();
    expect(initial.mode).toBe("snapshot");
    ring.append(Buffer.from("efgh"));
    const delta = ring.snapshot(4, initial.streamId, initial.scrollbackOffsetEnd);
    expect(delta.mode).toBe("replay");
    expect(delta.bytes.toString()).toBe("efgh");
    expect(delta.scrollbackOffsetEnd).toBe(8);
    const current = ring.snapshot(4, ring.streamId, 8);
    expect(current.mode).toBe("current");
    expect(current.bytes.length).toBe(0);
    expect(current.lastDataAt).toBe(delta.lastDataAt);
  });

  it("falls back to bounded snapshots for gaps, future offsets and stale streams", () => {
    const ring = new ScrollbackBuffer(6);
    ring.append(Buffer.from("123456789"));
    for (const offset of [0, 3, 10]) {
      const snapshot = ring.snapshot(4, ring.streamId, offset);
      expect(snapshot.mode).toBe("snapshot");
      expect(snapshot.bytes.toString()).toBe("6789");
    }
    expect(ring.snapshot(6, "old", 8).mode).toBe("snapshot");
    expect(ring.snapshot(6, ring.streamId, 3).mode).toBe("replay");
  });
});
