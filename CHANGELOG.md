# Changelog

Changes that affect host developers. Pushed to the public repository
([sinch-push-ios-sdk](https://github.com/sinchlabs/sinch-push-ios-sdk)) at release time.

## 1.3.2

- Switching to a different user unsubscribes the previous user's device. If the network is unavailable,
  the SDK retries after initialization, another sign-in, or when the app returns to the foreground.

## 1.3.1

- Includes Apple privacy manifests for the Push SDK and its Notification Service Extension
  in both Swift Package Manager and CocoaPods distributions.

## 1.3.0

- Adds opt-in encrypted push support on iOS 17 and later, with decryption in the
  notification extension or the app and support for foreground relay delivery.
- Adds `SinchPushSDK.shared.e2ee` for device key status and open events.
- Keeps iOS 16 support for regular push, OTP and delivery reports. Both CocoaPods
  are released at 1.3.0.
- Encrypted delivery requires the server rollout, app sealing configuration and
  a Push endpoint that supports sealed-message fetch over gRPC-Web.

## 1.2.0

- Adds OTP verification in the app target through APNs and the foreground relay.
- Supports host-provided appearance at `SinchPushSDK.shared.push.otp`, with separate
  HTTPS logo and illustration slots and optional app-owned UI.
- The verification screen emits `.shown`. The legacy template cache and explicit
  lab fetch remain available for development.
- Live OTP requires the server rollout and a Push endpoint that exposes gRPC
  status to the SDK. The SDK leaves OTP idle while the endpoint returns `UNIMPLEMENTED`.
- Updates both CocoaPods versions to 1.2.0. The Notification Service Extension
  remains dedicated to delivery reporting.

## 1.1.1

Packaging only: the code is identical to 1.1.0. For Swift Package Manager this release
is the same as 1.1.0, so no update is needed.

### Changed

- **CocoaPods: protobuf comes from `SinchSwiftProtobuf`.** Trunk's `SwiftProtobuf` pod
  declares iOS 11.0, which Xcode 27 refuses to build. `SinchSwiftProtobuf` 1.39.0 is
  Apple's swift-protobuf 1.39.0 sources, built for iOS 16 with library evolution and
  still named `SwiftProtobuf`. The `post_install` hook from the README is no longer
  needed. Do not add trunk's `SwiftProtobuf` pod to the same app.
- `SinchPushSDKNotificationExtension` is 1.1.1 as well, because `SinchPushSDK` depends
  on the extension pod at its own version.

## 1.1.0

A Swift concurrency API next to the completion-handler and Combine APIs. Everything
that existed in 1.0.0 is unchanged: the new methods are additions, and the completion
and Combine calls keep working.

### Added

- **Async identity.** `setIdentity(config:identity:) async throws(SinchSDKIdentityError)`,
  `setIdentity(to:) async throws(SinchSDKIdentityError)` and `removeIdentity() async throws`.
  They await the existing implementations, so the token cache, the relay hand-off and
  the delivery-report session behave as before.
- **Async permissions.** `push.requestNotificationPermission() async` and
  `push.notificationPermissionStatus() async`, both returning `SinchSDKNotificationStatus`.
  The names differ from the Combine methods (`askNotificationPermission()`,
  `checkPushPermission()`) because a same-name `async` overload would make
  `push.askNotificationPermission().sink` ambiguous in an async context.
- **Async relay.** `push.socketStates` and `push.socketMessages` are `AsyncStream`s over
  the existing publishers. `socketStates` yields the current state first, then every
  change; the Combine subscription is cancelled when the stream terminates.
- **Async in-app events.** `SinchPushSDK.shared.inAppMessages.events` is an
  `AsyncStream<InAppMessageEvent>` with `.presented`, `.actionTapped` and `.dismissed`.
  Each access is an independent consumer, and `InAppMessageDelegate` is still called
  exactly as before.
- **Conformances.** `SinchSDKNotificationStatus` is now `Sendable` and `Equatable`, and the
  new `InAppMessageEvent` is `Sendable`.

### Compatibility

- The new calls are additions. The completion-handler and Combine methods are
  unchanged and still work.
- The async identity calls use distinct labels (`setIdentity(config:identity:)`,
  `setIdentity(to:)`), so no existing spelling changes meaning. Overloading on `async`
  alone would have changed it: the completion of `setIdentity(with:identity:completion:)`
  and `setIdentity(_:completion:)` has a default value, so an `async` overload with the
  same labels would capture a 1.0.0 call written inside an `async` function and start
  requiring `try await`. The permission methods avoid the same trap with distinct names.
- `removeIdentity() async throws` matches the completion form's name: `removeIdentity(_:)`
  has no default for its completion, so `removeIdentity()` can only mean the async one
  and `removeIdentity(nil)` still selects the completion form.
- An app that added its own `extension SinchSDKNotificationStatus: Equatable` (or
  `Sendable`) gets a redundant-conformance error; delete that extension.

## 1.0.0

The first release of SinchPushSDK as a standalone package, extracted from SinchChatSDK.
It keeps the push API and the persisted state of the chat SDK, so an existing
integration can switch imports without logging users out or re-subscribing devices.

### Added

- **`SinchPushSDK` product.** Identity and access token, APNs subscriptions, delivery
  reports, the foreground push relay and in-app message alerts, without chat.
  `SinchPushSDK.shared.initialize(config:options:)`, `setIdentity`, `removeIdentity`.
- **iOS 16 and Swift 6.** The push and extension code no longer needs iOS 18: it uses
  `OSAllocatedUnfairLock`, `ContinuousClock` and `Duration`, all available on iOS 16.
  `isolated deinit` is used only on `@MainActor` types.
- **One dependency: SwiftProtobuf.** The transport is gRPC-web over `URLSession`; there
  is no gRPC runtime and no NIO. Token RPCs go to `grpc-web.sinch-chat.*`, push RPCs to
  the sinch-push host.
- **`SinchPushSDKNotificationExtension` product.** A separate module (and a separate
  CocoaPods pod) for a Notification Service Extension: Foundation and UserNotifications
  only, so the extension stays inside the iOS memory limit.
  `SinchPushNotificationExtension.didReceive(_:appGroup:)` reports a delivery from the
  extension, also after a force-quit.
- **In-app message alerts** — the SDK parses the APNs and relay payloads and renders
  text, media, location, choices, card and carousel alerts. Public API:
  - `SinchPushSDK.shared.inAppMessages` — `delegate`, `theme`, `isEnabled`, `queue`,
    `present(_:)`;
  - `InAppMessageDelegate` — `shouldPresent(_:)`, `didTapAction(_:in:)`,
    `didDismiss(_:)`; return `false` from `shouldPresent` to render yourself;
  - `InAppMessageTheme.default` — colours, fonts, images and strings, with the bundled
    `SinchPushSDK` resource bundle.
- **Push relay** (`Documentation/PushRelay.md`): a WebSocket open only in the foreground,
  with APNs as the fallback. `socketState`, `socketStatePublisher`,
  `socketMessagePublisher`, `reportStatus(messageId:status:)`, `installationId`,
  `setRelayEnabled(_:)`, `isRelayEnabled`. A message is never shown twice: the relay and
  APNs share the dedupe registry.
- **Delivery reports.** DELIVERED for APNs deliveries, uploaded with background
  `URLSession`s (for the app and for the extension) so they survive suspension and
  termination. APNs deliveries are reported from a background wake with
  `handleBackgroundNotification(_:)`; the extension reports visible pushes.
- **Handling API**: `sendDeviceToken(_:)`, `handleNotification(_:)`,
  `handleBackgroundNotification(_:)`, `handleWillPresentNotification(_:)`,
  `handleNotificationResponse(_:)`,
  `handleEventsForBackgroundURLSession(identifier:completionHandler:)`,
  `askNotificationPermission`, `checkPushPermission`.
- **CocoaPods**: `SinchPushSDK` and `SinchPushSDKNotificationExtension` source pods in
  `github.com/sinchlabs/sinch-ios-specs` (never trunk). The app needs
  `use_frameworks!` and one `post_install` hook that raises deployment targets below
  15.0 to 16.0 and sets `BUILD_LIBRARY_FOR_DISTRIBUTION` for SwiftProtobuf and both
  pods.

### Compatibility

- The persisted state keeps the chat SDK's names on purpose: Keychain accounts
  (`com.sinch.chatsdk.auth`, `com.sinch.push`), `UserDefaults` keys
  (`sinch_device_token`, `com.sinch.push.*`, `com.sinch.chatsdk.reports.*`), the App
  Group directory (`Library/Application Support/com.sinch.chatsdk/`) and the background
  session identifiers (`com.sinch.chatsdk.reports`, `.nse`).
- `SinchChatSDK` 2.0.0 depends on this package and re-exports it, so
  `SinchChatSDK.shared.push` keeps working.
