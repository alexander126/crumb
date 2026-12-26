# Screenshot artifacts and masking

This contract defines the native `0.0.1` screenshot boundary. Screenshot
capture is explicit report-time behavior; Crumb never captures in the
background.

## Artifact pipeline

1. Capture the host window before any Crumb interface is presented.
2. Find host-marked custom regions, password fields and, when
   `maskAllTextInputs` is on, every text-input region.
3. Paint every region found with fully opaque pixels in the render buffer.
4. Downscale to the configured maximum pixel dimension.
5. PNG-encode within the configured byte limit.
6. Compute SHA-256 from those exact encoded bytes and create the T01 artifact
   manifest.

When a region is found, the render buffer from before step 3 is never encoded,
previewed, stored, hashed, or handed to transport. If a masked PNG cannot be
produced within the limits, Crumb drops the screenshot and records
capture/masking as unavailable/failed. It must never fall back to an unmasked
artifact.

## Masking options

A screenshot is attached in full unless the host asks for masking. The host
asks by marking a region, or by turning text-input masking on. The one region
masked without the host asking is a [password field](#password-fields).

| Option | Default | Effect |
| --- | --- | --- |
| `privacy.maskAllTextInputs` | `false` | `true` masks every text-input region. Host-marked regions and password fields are masked either way. |
| `privacy.maskScreenshotsBeforeUpload` | `true` | Master switch. `false` skips steps 2 and 3 and encodes the full screenshot: no text-input, no password field and no host-marked region is masked, whatever `maskAllTextInputs` says. |

The recorded state is a claim about the encoded image. The artifact's
`redaction_state` is `masked` and the envelope's `privacy.screenshot_masking`
is `applied` only when the master switch is on and something was to be hidden
on that capture: `maskAllTextInputs` is on, or the window holds at least one
host-marked region or password field. With `maskAllTextInputs` on they are
`masked` and `applied` even when the screen had no text input. In every other
case, including the defaults on a screen with no marked region and no password
field, both are `not_applicable`. A
capture that fails is recorded as a masking failure only when
`maskAllTextInputs` is on; otherwise it is recorded as unavailable. No
workspace policy and no server response can change either option.

The safe defaults are a 2,048-pixel longest edge and 5 MiB encoded size.
Hosts may configure 320–4,096 pixels and 64 KiB–25 MiB. The reporter previews
the final encoded image, not the original render. Removing it clears both the
encoded bytes and its manifest while preserving the fact that capture was
enabled for the session.

## Password fields

A password field is masked with the default options, without a host mark:

- UIKit: a view whose `UITextInputTraits.isSecureTextEntry` is `true`, which
  covers `UITextField` and `UITextView`.
- Android Views: a `TextView` (including `EditText`) whose transformation is a
  `PasswordTransformationMethod`, or whose input type is `textPassword`,
  `textWebPassword` or `numberPassword`. The input type is checked as well as
  the transformation, so a field stays masked while a control that only swaps
  the transformation shows its text. `textVisiblePassword` is ordinary visible
  text and is not matched.
- React Native: `<TextInput secureTextEntry />` reaches the two rules above
  through its native view.

Detection reads the native view tree at capture time. It does not cover a
password field drawn by Compose, DOM content in a web view, or a UIKit or
React Native field whose secure entry the host turned off to show the text.
Those need a host mark. A SwiftUI `SecureField` is detected only while SwiftUI
backs it with a UIKit text field (observed on iOS 18.3); that backing is not a
SwiftUI guarantee, so a host that depends on it adds
`.crumbMaskInScreenshots()`. Only the master switch,
`maskScreenshotsBeforeUpload: false`, leaves a detected password field visible.

## Custom masking interfaces

### UIKit

Set the public property on any host view whose visible bounds must be opaque:

```swift
paymentCardView.crumbMaskInScreenshots = true
```

`UITextField` and `UITextView` are masked when `maskAllTextInputs` is on. A
marked container masks its whole rectangular bounds.

### SwiftUI

Apply the public modifier to the rendered region:

```swift
AccountNumberView()
    .crumbMaskInScreenshots()
```

The modifier installs a transparent UIKit marker over that view. The marker
does not receive touches or accessibility focus. Layout transforms outside a
view's rectangular rendered bounds are not tracked separately; mark a larger
container when necessary.

### Android Views

Kotlin hosts can mark any `View`:

```kotlin
accountNumberView.maskInCrumbScreenshots()
```

Java hosts use `CrumbScreenshotMasking.setMasked(view, true)`. `EditText` is
masked when `maskAllTextInputs` is on. A marked container masks its whole
rectangular visible bounds.

### Compose

The `0.0.1` SDK does not take a Compose dependency. A host can mark the
containing `ComposeView` through the Android View interface, including a
smaller nested `ComposeView` dedicated to sensitive content. Per-composable
mask geometry is not supported in `0.0.1`; split sensitive content into a
marked `ComposeView` or disable screenshot capture.

### WebView

Crumb does not inspect DOM content or run JavaScript. Mark the entire
`WKWebView` or Android `WebView` with the platform view interface. Element-level
DOM masking is outside the `0.0.1` boundary; if masking the full web surface is
too broad, disable screenshot capture for that integration.

Custom host marks are honored with the default options, where automatic
text-input masking (`maskAllTextInputs`) is off. This makes an explicitly
configured sensitive region fail closed. Only the master switch,
`maskScreenshotsBeforeUpload: false`, leaves a marked region visible.
