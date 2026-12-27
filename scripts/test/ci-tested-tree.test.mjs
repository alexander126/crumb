import assert from "node:assert/strict";
import { test } from "node:test";
import { changesCacheKey, isTrustedMarker } from "../ci-tested-tree.mjs";

const artifact = { expired: false, workflow_run: { head_repository_id: 1, repository_id: 1 } };
const run = { event: "pull_request", conclusion: "success", path: ".github/workflows/native-ci.yml" };

test("trusts only a successful pull-request run of the same workflow in this repository", () => {
  assert.equal(isTrustedMarker(artifact, run, "native-ci"), true);
  assert.equal(isTrustedMarker({ ...artifact, workflow_run: { head_repository_id: 2, repository_id: 1 } }, run, "native-ci"), false);
  assert.equal(isTrustedMarker({ ...artifact, expired: true }, run, "native-ci"), false);
  assert.equal(isTrustedMarker(artifact, { ...run, conclusion: "failure" }, "native-ci"), false);
  assert.equal(isTrustedMarker(artifact, { ...run, conclusion: null }, "native-ci"), false);
  assert.equal(isTrustedMarker(artifact, { ...run, event: "workflow_dispatch" }, "native-ci"), false);
  assert.equal(isTrustedMarker(artifact, run, "react-native-ci"), false);
});

test("keeps running pushes that change a cache key", () => {
  assert.equal(changesCacheKey(["packages/ios/a.swift", "packages/android/build.gradle"]), true);
  assert.equal(changesCacheKey(["packages/react-native/yarn.lock"]), true);
  assert.equal(changesCacheKey(["packages/ios/a.swift"]), false);
});
