# Crumb native SDK privacy boundary

This document describes the data-handling behavior of the Crumb iOS and Android
SDKs. It is product documentation, not a replacement for the host
application's privacy notice or data-processing agreement.

## Collection defaults and opt-ins

`Crumb.start` validates in-memory configuration. The native SDK does not
capture a screen, read logs, inspect diagnostics, write a report, or make a
network request. Crumb begins a one-time on-demand collection only after a
person explicitly opens the reporter through the host application's control or
a foreground shake.

The React Native adapter has a separate JavaScript-only option that is disabled
by default. When explicitly enabled, it listens for fatal JavaScript
exceptions and unhandled promise rejections so it can synchronously preserve a
small sanitized record before the runtime terminates. It chains the existing
React Native, host, Crashlytics, or Sentry handler and does not install a native
uncaught-exception hook.

A separate `diagnostics.renderingEnabled` option is also disabled by default.
After reporter installation, enabling it retains five foreground one-second
buckets of numeric frame observations in memory (up to 1,000 per bucket).
Backgrounding or disabled performance evidence clears the buffer. Reports can
attach display intervals on iOS, or frame duration and available GPU duration
on Android. No images, navigation trail, or GPU utilization are inferred.
Current collection settings are applied again when recovering a saved failure.

## Potential report contents

A submitted report can contain:

- the reporter's selected category and written description;
- an optional contact value when the host enables that field;
- a bounded screenshot captured before the reporter appears;
- app, device, operating-system, release, locale, display, memory, CPU,
  thermal, thread, and network-path context available on the platform;
- a bounded snapshot of recent host-provided or process-visible logs; and
- the result of one optional Crumb service-health request.

An opted-in React Native recovery report can additionally contain the
JavaScript failure type, message, bounded raw stack, release and bundle
identity, original-process metrics, bounded enabled platform thread stacks,
optional rendering aggregates, bounded Crumb breadcrumbs, and explicitly allowlisted string
context. It never includes arbitrary object graphs, Redux/store state,
request or response bodies, or native memory. A native termination wrapper is
stored only as a deduplicated marker and cannot replace the JavaScript cause.

Crumb does not install native crash handlers, inspect unrelated applications,
read Android system logcat or intercept
arbitrary application network bodies.

## On-device minimization

A screenshot shows the screen in full unless the host application asks for
masking. Regions the host marks as sensitive and native password fields are
rendered opaque before the screenshot is encoded, and `maskAllTextInputs: true`
does the same for every text input; the image from before masking is then not
persisted or uploaded. `maskScreenshotsBeforeUpload: false` attaches the full
screenshot even where a region is marked or a password field is shown. Each report records whether its screenshot was masked, and
the person reporting can remove the screenshot before sending. Logs
are constrained by age, count, and bytes and are sanitized on-device for known
credentials, authorization values, email addresses, payment-card-shaped
numbers, URL credentials and query values, and control characters.

Written descriptions receive the same known-sensitive-value redaction before
durable queueing, preserving paragraph breaks and tabs. Both the trimmed input
and the trimmed redacted result must contain 1–4000 characters. An empty or
oversized redacted result rejects submission.

The SDK rejects invalid or oversized report fields and artifacts before queue
commit. A project write key is transport configuration and is never added to a
report envelope, artifact, log, or queue manifest.

JavaScript crash handoffs are bounded independently at 50 occurrences, 32 KiB
per record, 2 MiB total, 32 breadcrumbs, and 16 KiB of breadcrumb data.
Corrupt handoff files are discarded safely; a full or unavailable store does
not change the host runtime's exception or rejection behavior.

## Storage and transmission

Drafts and submitted reports are stored in the host application's private
container. Submission commits atomically to a size-bounded local queue before
the reporter confirms completion. When the host configures an ingestion URL,
Crumb uploads queued reports over HTTPS with idempotency and bounded retry.
When no ingestion URL is configured, reports remain local.

The host application chooses the Crumb project, environment, collection
options, invocation controls, and whether upload is enabled. Server-side
retention, access, deletion, and regional processing are controlled by the
customer workspace and the hosted Crumb service terms.

### Request isolation from host HTTP state

Crumb sends only report content it owns. On iOS it uses an SDK-owned
`URLSession` with no cookie storage, no credential storage, and no response
cache, and every request disables cookie handling, so a host cookie never
travels with an SDK request and an ingestion response can never write into the
host's cookie jar.

Android cannot be isolated the same way. The uploader uses
`HttpURLConnection`, which consults the process-wide
`CookieHandler.getDefault()`, and `java.net` offers no per-connection override.
A host that installs a default cookie handler — directly, or through an HTTP
stack that installs one on initialization — therefore has cookies matching the
configured ingestion host attached to Crumb's requests, and a `Set-Cookie`
response can be written into that shared store. Crumb installs no cookie
handler of its own and never reads one.

Hosts that need isolation on Android should scope their cookie handler to their
own client rather than installing it process-wide. Closing this inside the SDK
would require replacing `HttpURLConnection` with a client whose cookie jar
Crumb controls; that is tracked as a transport decision rather than left
implied here.

## iOS required-reason declarations

CrumbCore and CrumbUI ship their own `PrivacyInfo.xcprivacy` resources through
SwiftPM, CocoaPods, and the React Native package's bundled native pods.
Both declare System Boot Time reason `35F9.1` for elapsed in-app measurements.
CrumbUI also declares User Defaults reason `CA92.1` for its app-private workspace
policy cache. Only the React Native package links PLCrashReporter, whose separate
manifest remains part of that dependency; native iOS installations do not include it.

These manifests contain required-reason declarations only. They do not assert
that no data is collected or establish complete collection disclosures or App
Store approval. Collected-data categories, purposes, linkage, and tracking
require a separate review of the SDK and its configured integration under
[Apple's data-collection guidance](https://developer.apple.com/documentation/technotes/tn3184-adding-data-collection-details-to-your-privacy-manifest).

## Host-application responsibilities

Applications integrating Crumb remain responsible for:

- accurately describing Crumb collection in their own privacy notice;
- selecting collection options appropriate for their users and jurisdiction;
- avoiding sensitive values in app-provided log snapshots;
- obtaining any consent required for screenshots, diagnostics, and contact
  information; and
- responding to end-user access or deletion requests through their configured
  Crumb workspace.

Security or privacy questions should be sent through the support contact named
in the customer's Crumb workspace until a public support address is announced.

Active screen context is a separate, explicit integration. It replaces one
bounded static screen name and focused hierarchy in memory, under the
`custom_context` evidence policy. Reports freeze it when the reporter opens;
JavaScript failures persist it at handoff, subject to the existing storage budget.
Recovery reapplies policy. React Navigation parameters are never read; Expo Router
uses template segments instead of actual paths or IDs. No navigation history is
recorded. Applications must supply static labels to the manual API.
