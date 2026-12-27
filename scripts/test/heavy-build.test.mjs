import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { tryLock } from "../heavy-build.mjs";

const script = join(dirname(fileURLToPath(import.meta.url)), "../heavy-build.mjs");

function temporaryDirectory(context) {
  const directory = mkdtempSync(join(tmpdir(), "crumb-heavy-build-"));
  context.after(() => rmSync(directory, { recursive: true, force: true }));
  return directory;
}

function run(directory, args, env = {}) {
  const { CI: _ci, CRUMB_HEAVY_BUILD_LOCK: _lock, ...inherited } = process.env;
  return spawnSync(process.execPath, [script, ...args], {
    encoding: "utf8",
    env: { ...inherited, TMPDIR: directory, CRUMB_MIN_FREE_GB: "0", ...env },
  });
}

test("one live process owns the lock, and a dead owner's lock is taken over", (context) => {
  const lock = join(temporaryDirectory(context), "lock");
  assert.equal(tryLock(lock), null);
  assert.equal(tryLock(lock), process.pid);
  writeFileSync(lock, String(spawnSync(process.execPath, ["-e", ""]).pid));
  assert.notEqual(tryLock(lock), null);
  assert.equal(tryLock(lock), null);
});

test("passes arguments and the exit code through, and unlocks", (context) => {
  const directory = temporaryDirectory(context);
  const result = run(directory, ["printf '%s,' \"$CRUMB_HEAVY_BUILD_LOCK\"; (exit 3) || printf '%s,' failed"]);
  assert.equal(result.stdout, "held,failed,");
  assert.equal(run(directory, ["printf '%s,'", "a b", "c"]).stdout, "a b,c,");
  assert.equal(run(directory, ["exit 3;"]).status, 3);
  assert.equal(existsSync(join(directory, "crumb-heavy-build.lock")), false);
});

test("refuses to start without enough disk, except in CI", (context) => {
  const directory = temporaryDirectory(context);
  const refused = run(directory, ["echo built"], { CRUMB_MIN_FREE_GB: "100000000" });
  assert.equal(refused.status, 1);
  assert.equal(refused.stdout, "");
  assert.match(refused.stderr, /disk is free/);
  assert.equal(run(directory, ["echo built"], { CRUMB_MIN_FREE_GB: "100000000", CI: "true" }).stdout, "built\n");
});
