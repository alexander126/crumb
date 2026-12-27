#!/usr/bin/env node

// Runs one heavy native build at a time on this computer, and only with enough
// free disk to finish it. Every checkout and worktree shares the same lock.
//
//   node scripts/heavy-build.mjs "<shell command>" [extra arguments]
//
// CRUMB_MIN_FREE_GB changes the disk threshold (default 8; 0 turns it off).
// CRUMB_HEAVY_BUILD_LOCK=off turns the lock off. CI has one job per machine, so
// there the command runs directly.

import { spawn } from "node:child_process";
import { linkSync, readFileSync, rmSync, statfsSync, writeFileSync } from "node:fs";
import { constants, tmpdir } from "node:os";
import { join } from "node:path";
import { pathToFileURL } from "node:url";

export function hasEnoughDisk(freeBytes, minimumGigabytes) {
  return freeBytes >= minimumGigabytes * 1024 ** 3;
}

// Returns null once the lock is ours, or the process id of its live owner.
export function tryLock(path, pid = process.pid) {
  // Linking a complete file is atomic, so no one can read a lock without an owner.
  const candidate = `${path}.${pid}`;
  writeFileSync(candidate, String(pid));
  try {
    linkSync(candidate, path);
    return null;
  } catch (error) {
    if (error.code !== "EEXIST") throw error;
  } finally {
    rmSync(candidate, { force: true });
  }
  const owner = readOwner(path);
  if (owner !== null && isAlive(owner)) return owner;
  // The owner was killed before it could unlock. The next attempt takes over.
  if (readOwner(path) === owner) rmSync(path, { force: true });
  return owner ?? 0;
}

function readOwner(path) {
  try {
    return Number(readFileSync(path, "utf8"));
  } catch {
    return null;
  }
}

function isAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === "EPERM";
  }
}

async function main() {
  const [command, ...extra] = process.argv.slice(2);
  if (!command) throw new Error('Usage: heavy-build.mjs "<shell command>" [extra arguments]');

  // A guarded script can call another one; the outer one already holds the lock.
  const guarded = !process.env.CI && process.env.CRUMB_HEAVY_BUILD_LOCK !== "held";
  const lock = join(tmpdir(), "crumb-heavy-build.lock");
  let locked = false;
  if (guarded) {
    if (process.env.CRUMB_HEAVY_BUILD_LOCK !== "off") {
      let reported = null;
      for (let owner = tryLock(lock); owner !== null; owner = tryLock(lock)) {
        if (owner !== reported) console.error(`Waiting for another heavy Crumb build (process ${owner}) to finish.`);
        reported = owner;
        await new Promise((resolve) => setTimeout(resolve, 2_000));
      }
      locked = true;
      process.on("exit", () => rmSync(lock, { force: true }));
    }
    const minimum = Number(process.env.CRUMB_MIN_FREE_GB ?? 8);
    const { bavail, bsize } = statfsSync(process.cwd());
    if (!hasEnoughDisk(bavail * bsize, minimum)) {
      console.error(`Only ${(bavail * bsize / 1024 ** 3).toFixed(1)} GB of disk is free and this build may need ${minimum} GB. Delete old build output first, or set CRUMB_MIN_FREE_GB.`);
      process.exit(1);
    }
  }

  const child = spawn("/bin/sh", ["-c", `${command} "$@"`, "heavy-build", ...extra], {
    stdio: "inherit",
    env: { ...process.env, ...(locked && { CRUMB_HEAVY_BUILD_LOCK: "held" }) },
  });
  // Wait for the build to stop before unlocking.
  for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => child.kill(signal));
  child.on("error", (error) => {
    console.error(error.message);
    process.exit(1);
  });
  child.on("exit", (code, signal) => process.exit(code ?? 128 + constants.signals[signal]));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await main();
