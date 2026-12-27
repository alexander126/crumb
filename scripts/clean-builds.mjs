#!/usr/bin/env node

// Lists the build output in this checkout, and deletes it with --yes. It keeps
// sources, installed dependencies (node_modules), local configuration, and every
// cache shared with other checkouts (~/.gradle, Xcode's DerivedData).

import { execFileSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const buildOutput = [
  ".build",
  "dist",
  "packages/android/.gradle",
  "packages/android/build",
  "packages/android/crumb-core/build",
  "packages/android/crumb-react-native/build",
  "packages/android/crumb-ui/build",
  "packages/android/demo/build",
  "packages/react-native/android/.cxx",
  "packages/react-native/android/build",
  "packages/react-native/ios-tests/.build",
  ...["packages/react-native/example", "examples/react-native"].flatMap((example) => [
    `${example}/android/.gradle`,
    `${example}/android/build`,
    `${example}/android/app/.cxx`,
    `${example}/android/app/build`,
    `${example}/ios/build`,
    `${example}/ios/Pods`,
  ]),
  "website/.next",
  "website/out",
];

export function findBuildOutput(root) {
  return buildOutput.filter((path) => existsSync(join(root, path)) && isIgnored(root, path));
}

// A path that Git tracks, or would offer to commit, is not build output.
function isIgnored(root, path) {
  try {
    execFileSync("git", ["check-ignore", "--quiet", path], { cwd: root });
  } catch {
    return false;
  }
  return execFileSync("git", ["ls-files", "--", path], { cwd: root, encoding: "utf8" }) === "";
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const root = join(dirname(fileURLToPath(import.meta.url)), "..");
  const remove = process.argv.includes("--yes");
  const found = findBuildOutput(root);
  let kilobytes = 0;
  for (const path of found) {
    const size = Number.parseInt(execFileSync("du", ["-sk", path], { cwd: root, encoding: "utf8" }), 10);
    kilobytes += size;
    console.log(`${(size / 1024).toFixed(0).padStart(7)} MB  ${path}`);
    if (remove) rmSync(join(root, path), { recursive: true, force: true });
  }
  console.log(`${remove ? "Deleted" : "Found"} ${(kilobytes / 1024 / 1024).toFixed(1)} GB of build output in ${root}`);
  if (!remove && found.length > 0) console.log("Run `npm run clean:builds -- --yes` to delete it. Stop any build in this checkout first.");
}
