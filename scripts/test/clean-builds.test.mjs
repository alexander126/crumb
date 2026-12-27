import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { findBuildOutput } from "../clean-builds.mjs";

test("selects known build output, and never a path Git does not ignore", (context) => {
  const root = mkdtempSync(join(tmpdir(), "crumb-clean-builds-"));
  context.after(() => rmSync(root, { recursive: true, force: true }));
  const write = (path) => {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    writeFileSync(join(root, path), "");
  };
  execFileSync("git", ["init", "--quiet"], { cwd: root });
  writeFileSync(join(root, ".gitignore"), "**/build/\nnode_modules/\n.build/\n");
  write("packages/android/crumb-core/build/output.aar");
  write("examples/react-native/node_modules/dependency/index.js");
  write("dist/not-ignored-here.txt");
  write(".build/tracked.txt");
  execFileSync("git", ["add", "--force", ".build/tracked.txt"], { cwd: root });

  assert.deepEqual(findBuildOutput(root), ["packages/android/crumb-core/build"]);
});
