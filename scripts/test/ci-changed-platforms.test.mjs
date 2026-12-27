import assert from "node:assert/strict";
import { test } from "node:test";
import { changedPlatforms } from "../ci-changed-platforms.mjs";

const both = { android: true, ios: true };

test("skips a platform only when it uses none of the changed files", () => {
  assert.deepEqual(changedPlatforms(["packages/ios/Sources/CrumbCore/Crumb.swift", "CrumbSDKCore.podspec"]), { android: false, ios: true });
  assert.deepEqual(changedPlatforms(["packages/android/crumb-core/build.gradle"]), { android: true, ios: false });
  assert.deepEqual(changedPlatforms(["packages/ios/a.swift", "docs/privacy.md", "packages/android/demo/src/test/A.kt"]), { android: false, ios: true });
});

test("runs both platforms for shared, mixed or unreadable changes", () => {
  assert.deepEqual(changedPlatforms(["packages/react-native/src/index.ts"]), both);
  assert.deepEqual(changedPlatforms(["packages/react-native/package.json"]), both);
  assert.deepEqual(changedPlatforms(["VERSION"]), both);
  assert.deepEqual(changedPlatforms(["packages/ios/a.swift", "packages/android/b.kt"]), both);
  assert.deepEqual(changedPlatforms(["packages/react-native/something-new.txt"]), both);
  assert.deepEqual(changedPlatforms([]), both);
});
