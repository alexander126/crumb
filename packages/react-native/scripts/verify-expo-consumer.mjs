import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import {
  cpSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { verifyOwnedPrivacyBundles } from '../../../scripts/ios-required-reasons.mjs';
import { findRuntime, readyUrl, verifyLaunch } from './launch-ios.mjs';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
// --launch-ios <version> builds the Expo consumer for release and opens it on
// that iOS. --save-app <directory> builds the same application and keeps it, to
// be opened with launch-ios.mjs elsewhere. Both skip the bare project, which
// does not produce an application.
const launchVersion = option('--launch-ios');
const saveDirectory = option('--save-app');
const forLaunch = Boolean(launchVersion || saveDirectory);
// Fail before the long build when there is nothing to open the app on.
if (launchVersion) findRuntime(launchVersion);
const configuration = forLaunch ? 'Release' : 'Debug';
// React Native 0.81.1 to 0.86 turns off Swift explicit modules, which hides a
// missing older-iOS symbol. Opening the app proves something only from 0.87 on,
// so the launch uses the published-package example's versions, whose Expo SDK
// needs iOS 16.4.
const launchDependencies = {
  expo: '58.0.25',
  'expo-build-properties': '58.0.12',
  react: '19.3.0',
  'react-native': '0.88.1',
};
const deploymentTarget = forLaunch ? '16.4' : '15.1';
const bundleId = 'com.crumbsdk.packaging.test';
const temporary = mkdtempSync(join(tmpdir(), 'crumb-expo-consumer-'));
if (process.argv.includes('--keep-products')) {
  console.log(`Packed iOS consumer products: ${temporary}`);
}
const env = {
  ...process.env,
  CI: '1',
  COCOAPODS_DISABLE_STATS: 'true',
  npm_config_cache: join(temporary, 'npm-cache'),
};
function option(name) {
  const index = process.argv.indexOf(name);
  if (index === -1) return null;
  const value = process.argv[index + 1];
  assert.ok(value && !value.startsWith('--'), `${name} needs a value`);
  return value;
}
function run(command, args, cwd) {
  execFileSync(command, args, { cwd, env, stdio: 'inherit' });
}
try {
  run(process.execPath, ['scripts/prepare-ios.mjs'], root);
  execFileSync(
    'npm',
    ['pack', '--ignore-scripts', '--pack-destination', temporary, '--json'],
    { cwd: root, env, stdio: 'pipe' }
  );
  const archive = readdirSync(temporary).find((name) => name.endsWith('.tgz'));
  assert.ok(archive);
  const consumer = join(temporary, 'consumer');
  mkdirSync(consumer);
  // These consumers hold the adapter's iOS 15.1 floor, so their versions are
  // pinned here and not read from the source-linked demo. The demo follows a
  // newer Expo SDK, and Expo SDK 57 already requires iOS 16.4. React, React
  // Native and Nitro are the versions the adapter itself is built against.
  const adapter = JSON.parse(readFileSync(join(root, 'package.json'), 'utf8'));
  const dependencies = {
    expo: '55.0.31',
    'expo-build-properties': '55.0.18',
    ...Object.fromEntries(
      ['react', 'react-native', 'react-native-nitro-modules'].map((name) => [
        name,
        adapter.devDependencies[name],
      ])
    ),
    ...(forLaunch ? launchDependencies : {}),
  };
  dependencies['@crumbsdk/react-native'] = `file:${join(temporary, archive)}`;
  writeFileSync(
    join(consumer, 'package.json'),
    JSON.stringify(
      {
        name: 'crumb-packed-consumer',
        version: '1.0.0',
        private: true,
        main: 'index.js',
        dependencies,
      },
      null,
      2
    )
  );
  writeFileSync(
    join(consumer, 'index.js'),
    "import { registerRootComponent } from 'expo';\nimport { Text } from 'react-native';\nimport Crumb from '@crumbsdk/react-native';\nfunction App() { return <Text onPress={() => Crumb.show()}>Crumb packaging check</Text>; }\nregisterRootComponent(App);\n" +
      // No ingestion URL: Crumb stays local and sends nothing.
      (forLaunch
        ? `const report = (result) => fetch(${JSON.stringify(readyUrl)} + '?result=' + encodeURIComponent(result));
Crumb.start({ projectKey: 'crumb_sdk_test', environment: 'test' }).then(() => report('started'), (error) => report(String(error)));
`
        : '')
  );
  writeFileSync(
    join(consumer, 'app.json'),
    JSON.stringify(
      {
        expo: {
          name: 'CrumbPackedConsumer',
          slug: 'crumb-packed-consumer',
          ios: { bundleIdentifier: bundleId },
          plugins: [
            '@crumbsdk/react-native',
            ['expo-build-properties', { ios: { deploymentTarget } }],
          ],
        },
      },
      null,
      2
    )
  );
  run('npm', ['install', '--no-audit', '--no-fund'], consumer);
  if (!process.argv.includes('--bare-only')) {
    run(
      'npx',
      ['expo', 'prebuild', '--platform', 'ios', '--clean', '--no-install'],
      consumer
    );
    const podfile = readFileSync(join(consumer, 'ios/Podfile'), 'utf8');
    run(
      'npx',
      ['expo', 'prebuild', '--platform', 'ios', '--clean', '--no-install'],
      consumer
    );
    assert.equal(
      readFileSync(join(consumer, 'ios/Podfile'), 'utf8'),
      podfile,
      'Expo clean prebuild must be repeatable'
    );
    run('pod', ['install'], join(consumer, 'ios'));
    const lock = readFileSync(join(consumer, 'ios/Podfile.lock'), 'utf8');
    const specRepos = lock.split('SPEC REPOS:')[1]?.split('\n\n')[0] ?? '';
    assert.ok(
      !/CrumbSDK|PLCrashReporter/.test(specRepos),
      'Crumb-native dependencies must resolve from npm'
    );
    assert.ok(lock.includes('node_modules/@crumbsdk/react-native/native/ios'));
    run(
      'xcodebuild',
      [
        '-workspace',
        'ios/CrumbPackedConsumer.xcworkspace',
        '-scheme',
        'CrumbPackedConsumer',
        '-configuration',
        configuration,
        '-sdk',
        'iphonesimulator',
        '-destination',
        'generic/platform=iOS Simulator',
        '-derivedDataPath',
        join(temporary, 'build'),
        'ARCHS=arm64',
        'ONLY_ACTIVE_ARCH=YES',
        'CODE_SIGNING_ALLOWED=NO',
        'COMPILER_INDEX_STORE_ENABLE=NO',
        'build',
        '-quiet',
      ],
      consumer
    );
    const app = join(
      temporary,
      `build/Build/Products/${configuration}-iphonesimulator/CrumbPackedConsumer.app`
    );
    verifyOwnedPrivacyBundles(app, ['CrumbCore', 'CrumbUI'], 'cocoapods');
    if (saveDirectory) {
      cpSync(app, join(resolve(saveDirectory), 'CrumbPackedConsumer.app'), {
        recursive: true,
        verbatimSymlinks: true,
      });
    }
    if (launchVersion) await verifyLaunch(app, launchVersion);
    console.log(
      'Standalone packed Expo iOS consumer built; clean prebuild is idempotent and Crumb dependencies are local.'
    );
  }
  if (!forLaunch) verifyBareConsumer(join(consumer, 'bare-ios'));
} finally {
  if (!process.argv.includes('--keep-products')) {
    rmSync(temporary, { recursive: true, force: true });
  }
}

// Exercise the same package from a conventional React Native Podfile too,
// without Expo's Podfile plugin or use_expo_modules!.
function verifyBareConsumer(bare) {
  mkdirSync(bare);
  run(
    'ruby',
    [
      '-rxcodeproj',
      '-e',
      "project = Xcodeproj::Project.new('BareConsumer.xcodeproj'); project.new_target(:application, 'BareConsumer', :ios, '15.1'); project.save",
    ],
    bare
  );
  writeFileSync(
    join(bare, 'Podfile'),
    `require_relative '../node_modules/react-native/scripts/react_native_pods'
require_relative '../node_modules/@crumbsdk/react-native/scripts/ios'
ENV['RCT_USE_PREBUILT_RNCORE'] = '1'
ENV['RCT_USE_RN_DEP'] = '1'
project 'BareConsumer.xcodeproj'
platform :ios, '15.1'
prepare_react_native_project!
target 'BareConsumer' do
  crumb_native_pods!
  pod 'CrumbReactNative', :path => '../node_modules/@crumbsdk/react-native'
  pod 'NitroModules', :path => '../node_modules/react-native-nitro-modules'
  use_react_native!(:path => '../node_modules/react-native', :app_path => File.expand_path('..', __dir__))
  post_install do |installer|
    react_native_post_install(installer, '../node_modules/react-native', :mac_catalyst_enabled => false)
  end
end
`
  );
  run('pod', ['install'], bare);
  const bareLock = readFileSync(join(bare, 'Podfile.lock'), 'utf8');
  assert.ok(
    !/CrumbSDK|PLCrashReporter/.test(
      bareLock.split('SPEC REPOS:')[1]?.split('\n\n')[0] ?? ''
    )
  );
  run(
    'xcodebuild',
    [
      '-project',
      'Pods/Pods.xcodeproj',
      '-scheme',
      'CrumbReactNative',
      '-configuration',
      'Debug',
      '-sdk',
      'iphonesimulator',
      '-destination',
      'generic/platform=iOS Simulator',
      '-derivedDataPath',
      join(temporary, 'bare-build'),
      'ARCHS=arm64',
      'ONLY_ACTIVE_ARCH=YES',
      'CODE_SIGNING_ALLOWED=NO',
      'COMPILER_INDEX_STORE_ENABLE=NO',
      'build',
      '-quiet',
    ],
    bare
  );
  console.log(
    'Bare React Native Podfile helper installed the packed dependencies and built the adapter.'
  );
}
