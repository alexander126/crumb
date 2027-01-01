#!/usr/bin/env node

// Tells the React Native workflow which example builds a change can affect.
// Only files that can trigger the workflow count. A platform is skipped when it
// uses none of them; a diff that cannot be read runs both platforms.

import { execFileSync } from "node:child_process";
import { appendFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

// Keep in step with the `paths` filters in .github/workflows/react-native-ci.yml.
const workflowInputs = [
  /^packages\/react-native\//,
  /^packages\/ios\//,
  /^packages\/android\/(?!.*\/src\/test\/)/,
  /^CrumbSDK[A-Za-z]*\.podspec$/,
  /^Package\.swift$/,
  /^VERSION$/,
  /^scripts\/(?:ios-required-reasons|fetch-crash-reporter|ci-changed-platforms|ci-tested-tree)\.mjs$/,
  /^\.github\/workflows\/react-native-(?:ci|npm-publish)\.yml$/,
];

// The Android example compiles packages/android and the adapter's Kotlin, C++
// and TypeScript. It never reads these.
const unusedByAndroid = [
  /^packages\/ios\//,
  /^packages\/react-native\/ios\//,
  /^packages\/react-native\/ios-tests\//,
  /^packages\/react-native\/scripts\/(?:prepare-ios\.mjs|verify-expo-consumer\.mjs|launch-ios\.mjs|ios\.rb|PLCrashReporter\.podspec)$/,
  /^packages\/react-native\/CrumbReactNative\.podspec$/,
  /^CrumbSDK[A-Za-z]*\.podspec$/,
  /^Package\.swift$/,
  /^scripts\/(?:ios-required-reasons|fetch-crash-reporter)\.mjs$/,
];

// The iOS example compiles packages/ios and the adapter's Swift, C++ and
// TypeScript. It never reads these.
const unusedByIOS = [
  /^packages\/android\//,
  /^packages\/react-native\/android\/src\/main\/java\//,
  /^packages\/react-native\/scripts\/(?:verify-)?android-release-retention\.mjs$/,
  /^packages\/react-native\/test\/android-release-retention\//,
];

export function changedPlatforms(files) {
  const matches = (patterns, file) => patterns.some((pattern) => pattern.test(file));
  const inputs = files.filter((file) => matches(workflowInputs, file));
  const affects = (unused) => inputs.length === 0 || inputs.some((file) => !matches(unused, file));
  return { android: affects(unusedByAndroid), ios: affects(unusedByIOS) };
}

function changedFiles(base) {
  // Without rename detection a moved file is listed at both its old and new path.
  return execFileSync("git", ["diff", "--name-only", "--no-renames", "-z", base, "HEAD"], { encoding: "utf8" })
    .split("\0")
    .filter(Boolean);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  let files = [];
  try {
    files = changedFiles(process.argv[2]);
  } catch (error) {
    console.log(`Could not read the diff, so both platforms run: ${error.message}`);
  }
  const platforms = changedPlatforms(files);
  console.log(`${files.length} changed files; android: ${platforms.android}; ios: ${platforms.ios}`);
  if (process.env.GITHUB_OUTPUT) {
    appendFileSync(process.env.GITHUB_OUTPUT, `android=${platforms.android}\nios=${platforms.ios}\n`);
  }
}
