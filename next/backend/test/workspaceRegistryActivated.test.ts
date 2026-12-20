import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { makeRepo, makeTempDir, rmTempDir } from "./_helpers.js";
import { WorkspaceRegistry } from "../src/workspace.js";

const noop: () => void = () => undefined;

function newRegistry(): WorkspaceRegistry {
  return new WorkspaceRegistry(noop, noop, { kind: "none" }, null);
}

let repoA: string;
let repoB: string;

beforeEach(async () => {
  repoA = await makeTempDir("openvsmobile-regtest-a-");
  repoB = await makeTempDir("openvsmobile-regtest-b-");
  await makeRepo(repoA);
  await makeRepo(repoB);
});

afterEach(async () => {
  await rmTempDir(repoA);
  await rmTempDir(repoB);
});

describe("WorkspaceRegistry", () => {
  it("tracks the current workspace across open and repeated activate", async () => {
    const registry = newRegistry();
    const wsA = await registry.open(repoA);
    expect(registry.current()?.id).toBe(wsA.id);
    const wsB = await registry.open(repoB);
    expect(registry.current()?.id).toBe(wsB.id);
    registry.activate(wsA.id);
    expect(registry.current()?.id).toBe(wsA.id);
    registry.activate(wsA.id);
    expect(registry.current()?.id).toBe(wsA.id);
    registry.disposeAll();
  });

  it("keeps the current workspace until it closes", async () => {
    const registry = newRegistry();
    const wsA = await registry.open(repoA);
    const wsB = await registry.open(repoB);
    registry.close(wsA.id);
    expect(registry.current()?.id).toBe(wsB.id);
    registry.close(wsB.id);
    expect(registry.current()).toBeNull();
  });

  it("disposeAll clears the current workspace and handles an empty registry", async () => {
    const registry = newRegistry();
    registry.disposeAll();
    expect(registry.current()).toBeNull();
    await registry.open(repoA);
    registry.disposeAll();
    expect(registry.current()).toBeNull();
  });

  it("detachAllForShutdown clears the registry", async () => {
    const registry = newRegistry();
    await registry.open(repoA);
    registry.detachAllForShutdown();
    expect(registry.listActive()).toEqual([]);
    expect(registry.current()).toBeNull();
  });

  it("reuseExisting returns an active workspace with the same canonical root", async () => {
    const registry = newRegistry();
    const wsA = await registry.open(repoA);

    const reused = await registry.open(repoA, { reuseExisting: true });

    expect(reused.id).toBe(wsA.id);
    expect(registry.listActive().map((w) => w.id)).toEqual([wsA.id]);

    registry.disposeAll();
  });

  it("still allows duplicate roots when reuseExisting is omitted", async () => {
    const registry = newRegistry();
    const wsA = await registry.open(repoA);

    const wsB = await registry.open(repoA);

    expect(wsB.id).not.toBe(wsA.id);
    expect(registry.listActive().map((w) => w.id).sort()).toEqual(
      [wsA.id, wsB.id].sort(),
    );

    registry.disposeAll();
  });
});
