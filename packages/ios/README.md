# Crumb for iOS

Crumb's native iOS SDK owns reporter presentation, foreground shake detection,
privacy-safe screenshot capture, one-time diagnostics, durable local storage,
and report upload.

## Install in an application

The current public preview is `0.0.1-rc.11`.

- Swift Package Manager (preferred): add `https://github.com/crumbsdk/crumb.git` at the
  exact release and link both `CrumbCore` and `CrumbUI`.
- CocoaPods: add `pod "CrumbSDK", "0.0.1-rc.8"`. This is the last version there;
  later versions need Swift Package Manager.

The supported target is iOS 15 or newer. Follow the
[native iOS installation guide](../../docs/getting-started.md#native-ios) for a
complete startup configuration and verification checklist.

## Public integration surface

```swift
import CrumbCore
import CrumbUI

try Crumb.start(configuration)
Crumb.installReporter()

// Optional application-owned entry point.
Crumb.show()
```

The application supplies its project write key, environment, native release
identity, and ingestion URL through `CrumbConfiguration`. Leaving the ingestion
URL unset keeps submitted reports in the app-private durable queue.

Screenshots are attached in full unless the application asks for masking.
UIKit and SwiftUI regions opt into masking:

```swift
paymentCardView.crumbMaskInScreenshots = true

PaymentCardView()
    .crumbMaskInScreenshots()
```

A `UITextField` or `UITextView` in secure-entry mode (`isSecureTextEntry`) is
masked without a mark. A SwiftUI `SecureField` is covered while SwiftUI backs
it with a UIKit text field; add `.crumbMaskInScreenshots()` to be certain, and
mark any field that can show its text.

`CrumbPrivacyOptions(maskAllTextInputs: true)` also masks every `UITextField`
and `UITextView`; it is off by default.
`CrumbPrivacyOptions(maskScreenshotsBeforeUpload: false)` attaches the full
screenshot with nothing masked, marked regions and password fields included.

`CrumbReporterOptions` controls system/light/dark appearance and the optional
category field. `evidence` is a local allowlist for optional sources. Custom
context is string-only and explicitly allowlisted; it is bounded and sanitized
before the report is saved. A `CrumbWorkspacePolicyOptions` URL enables the
same non-blocking, fail-closed workspace policy used by Android and React
Native. A policy may narrow local evidence and context, never broaden it. See
the [shared configuration contract](../../docs/contracts/sdk-configuration.md)
for defaults, cache/expiry behavior, and migration guidance.

## Develop the SDK

From the repository root:

```sh
swift test
```

The sample application and its configuration are documented in the
[iOS example guide](../../examples/ios/README.md).
