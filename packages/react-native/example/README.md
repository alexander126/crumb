# Source-linked React Native demo

This Expo demo links the React Native adapter and both native SDKs from this
checkout. It includes reporting, logs, a deliberate fatal JavaScript error and
an unhandled rejection. Expo Go cannot load its native code.

The demo runs on Expo SDK 57 with React Native 0.86.3, targets iOS 16.4 or
newer, and enables Expo's scene life cycle support
(`ios.enableSceneSupport` in `expo-build-properties`). UIKit requires that life
cycle of any app built with the iOS 27 SDK, so this is what lets the demo
build with Xcode 27 and launch on iOS 27. These are the demo's own versions.
The adapter still supports React Native 0.79 or newer and iOS 15.1 or newer,
and the packed-consumer checks keep building it at that floor.

The checked-in `crumb.config.json` uses the synthetic origin `https://example.invalid`.
The release commands below validate maps locally without uploading. For a real
integration, replace that origin with the one from your dashboard, set the
build-only upload secret, and omit `CRUMB_SOURCE_MAP_DRY_RUN`. Never commit the
secret. See [guided setup](../../../docs/react-native-setup.md).

## Configure and build

From `packages/react-native`:

```sh
corepack yarn install --immutable
corepack yarn nitrogen
corepack yarn prepare:ios
cp example/.env.example example/.env.local
```

Edit the ignored `.env.local` with your project's SDK write key. Set the
ingestion URL to upload reports, or omit it to keep reports local. The guided build hooks generate an immutable
bundle identity for every release bundle/map pair. Leave a manual bundle version unset. These values are
embedded in the app; never use an account credential or source-map upload
credential as the SDK write key. Keep private build logs, files and recordings
outside the public repository.

Generate the native projects with `corepack yarn example expo prebuild --clean`.
This replaces generated native files, so keep any native customization in the
Expo configuration/plugin. The existing `build:ios` and `build:android` scripts
build debug apps. `build:android` compiles arm64 only; set `CRUMB_ANDROID_ABIS`
for another device, for example `CRUMB_ANDROID_ABIS=x86_64` for an emulator on an
Intel computer. For crash/source-map acceptance, use release builds instead:

```sh
cd example
CRUMB_SOURCE_MAP_DRY_RUN=1 CRUMB_SOURCE_MAP_STRICT=1 \
xcodebuild ONLY_ACTIVE_ARCH=YES ARCHS=arm64 \
  -workspace ios/CrumbReactNativeExample.xcworkspace \
  -scheme CrumbReactNativeExample -configuration Release \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath ios/build CODE_SIGNING_ALLOWED=NO

cd android
CRUMB_SOURCE_MAP_DRY_RUN=1 CRUMB_SOURCE_MAP_STRICT=1 \
./gradlew :app:createBundleReleaseJsAndAssets --rerun-tasks \
  -Dorg.gradle.jvmargs=-Xmx4g -PreactNativeArchitectures=arm64-v8a
CRUMB_SOURCE_MAP_DRY_RUN=1 CRUMB_SOURCE_MAP_STRICT=1 \
./gradlew :app:assembleRelease -Dorg.gradle.jvmargs=-Xmx4g \
  -PreactNativeArchitectures=arm64-v8a
```

From `packages/react-native`, run `corepack yarn test:android-release --no-daemon`
after the Android prebuild to check release retention. It builds a minified arm64
APK with the normal consumer rules, then uses Android SDK 36's `dexdump` to verify
the concrete Nitro class and its declared public zero-argument constructor.
The check forces a fresh JavaScript bundle with a synthetic SDK key, disables
ingestion and source-map uploads, and writes its APK, build log, merged rules
and hashes to the printed temporary
directory. Extracted DEX files are removed after inspection.

The explicit Android bundle step is required after changing `.env.local`:
Gradle can otherwise reuse an older bundle because those environment values
are not tracked as task inputs. Package the regenerated bundle with the second
command, then retain its final map and verify the report's bundle version and
environment before uploading release files.

The iOS command targets an Apple Silicon simulator. The Android command targets
an arm64 emulator and uses the example's development signing configuration.
Neither is a store-distribution build. Both default to app version `1.0.0`,
native build `1`; use the actual installed identity if you customize them.

## Verify crash recovery

1. Install and launch the release demo on the selected test device.
2. Choose **Start Crumb**.
3. Choose **Trigger JS fatal fixture**, then **Cancel** to verify cancellation.
4. Choose the fatal fixture again and confirm **Crash now**. It should terminate
   the app. The named `crashDemoAtKnownSourceLine` function is the known source.
5. Relaunch the same app without reinstalling it, then choose **Start Crumb**.
   This recovers the saved failure and, if configured, uploads it.
6. Before uploading maps, verify that the crash report retains the captured
   stack with an explicit missing-map state.
7. Upload the exact final bundle/map pair and verify the fixture's source
   function and line. A mismatch must retain the captured stack.

The unhandled-rejection action is separate; it may record evidence without
terminating the app. Do not equate that behavior with the fatal test.

## Retain the exact files

- iOS bundle: `ios/build/Build/Products/Release-iphonesimulator/CrumbReactNativeExample.app/main.jsbundle`
- iOS final map: the absolute `SOURCEMAP_FILE` supplied above.
- Android bundle: `android/app/build/generated/assets/react/release/index.android.bundle`
- Android final map: `android/app/build/generated/sourcemaps/react/release/index.android.bundle.map`
- Android APK: `android/app/build/outputs/apk/release/app-release.apk`

The iOS bundle inside the `.app` is final Hermes bytecode. Its sibling outside
the `.app` is an intermediate JavaScript bundle. Do not upload intermediate
packager/compiler maps, regenerate maps after the build, or use a different
bundle version. See [the source-map guide](../../../docs/source-maps.md) for
CLI upload and build-pipeline integration.
