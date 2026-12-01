# SinchPushSDK

The Sinch push SDK for iOS. It gives an app an identity and an access token, APNs
subscriptions, the foreground push relay, delivery reports, in-app message alerts, OTP verification and opted-in encrypted pushes.
It is a standalone package: it does not contain chat, and it does not depend on a chat
SDK.

The Notification Service Extension is a product of its own,
`SinchPushSDKNotificationExtension`, which uses system frameworks and has no third-party dependencies.

- [Requirements](#requirements)
- [Installation](#installation)
  - [Swift Package Manager](#swift-package-manager)
  - [CocoaPods](#cocoapods)
- [Quick start](#quick-start)
- [Permissions](#permissions)
- [Notification Service Extension and App Group](#notification-service-extension-and-app-group)
- [Encrypted pushes](#encrypted-pushes)
- [Push relay](#push-relay)
- [In-app message alerts](#in-app-message-alerts)
- [OTP verification](#otp-verification)
- [Coming from `SinchChatSDK.shared.push`](#coming-from-sinchchatsdksharedpush)
- [Documentation](#documentation)

## Requirements

- iOS 16.0 or later
- Swift 6 (the package uses `swift-tools-version:6.1`, so Xcode 16.3 or later)
- one dependency: [apple/swift-protobuf](https://github.com/apple/swift-protobuf)
- no gRPC runtime and no NIO: the transport is gRPC-web over `URLSession`

## Installation

### Swift Package Manager

Add the package to your app:

```
https://github.com/sinchlabs/sinch-push-ios-sdk.git
```

| Product | Target |
| --- | --- |
| `SinchPushSDK` | the app |
| `SinchPushSDKNotificationExtension` | the Notification Service Extension only |

The app target needs `SinchPushSDK`. In Xcode: *File ▸ Add Package Dependencies…*,
paste the URL, then select the product for the target.

### CocoaPods

Use the Sinch specs repo for current releases. Keep the CocoaPods CDN source for other pods.

```ruby
source 'https://github.com/sinchlabs/sinch-ios-specs.git'
source 'https://cdn.cocoapods.org/'   # trunk, for the app's other pods

platform :ios, '16.0'
use_frameworks!

target 'App' do
  pod 'SinchPushSDK'
end

target 'NotificationService' do
  # The extension target takes this pod only. Never SinchPushSDK itself.
  pod 'SinchPushSDKNotificationExtension'
end

```

`SinchPushSDK` brings `SinchPushSDKNotificationExtension` as a dependency at the same
version, and the in-app assets and strings in a `SinchPushSDK.bundle` resource bundle
that the SDK looks up at runtime.

Protobuf comes from `SinchSwiftProtobuf`, Apple's swift-protobuf 1.39.0 sources
repackaged for iOS 16 with library evolution. The module is still `SwiftProtobuf`, so
`import SwiftProtobuf` works as usual, and no `post_install` hook is needed (you can
delete the one from 1.1.0 and earlier). Do not add trunk's `SwiftProtobuf` pod to the
same app: both pods provide the `SwiftProtobuf` module, and `pod install` fails.

## Quick start

Import `SinchPushSDK` and wire the app delegate. `initialize` registers for remote
notifications and restores the delivery-report session; `setIdentity` issues the access
token and subscribes the device.

```swift
import UIKit
import UserNotifications
import SinchPushSDK

@main
final class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        UNUserNotificationCenter.current().delegate = self

        SinchPushSDK.shared.initialize(
            config: .init(clientID: "your-client-id",
                          projectID: "your-project-id",
                          configID: "your-config-id",
                          region: .EU1),
            options: .init(environment: .prod,                    // .sandbox in development
                           appGroup: "group.com.example.app"))    // see the extension below

        Task {
            do {
                // Awaits the token; the device token, if known already, is subscribed then.
                try await SinchPushSDK.shared.setIdentity(to: .anonymous)
            } catch {
                print("setIdentity failed: \(error)")
            }
        }
        return true
    }

    // MARK: - APNs

    func application(_ application: UIApplication,
                     didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        SinchPushSDK.shared.push.sendDeviceToken(deviceToken)
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        // Reports the delivery of a background wake too, then returns.
        Task {
            let isHandled = await SinchPushSDK.shared.push.handleBackgroundNotification(userInfo)
            completionHandler(isHandled ? .newData : .noData)
        }
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if SinchPushSDK.shared.push.handleEventsForBackgroundURLSession(identifier: identifier,
                                                                        completionHandler: completionHandler) {
            return // the SDK keeps the handler and calls it when the upload is done
        }
        // not the SDK's session: handle it yourself
    }

    // MARK: - Foreground presentation and taps

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        // nil when the notification is not a Sinch one: decide yourself then.
        SinchPushSDK.shared.push.handleWillPresentNotification(notification) ?? [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse) async {
        _ = SinchPushSDK.shared.push.handleNotificationResponse(response)
    }
}
```

Notes:

- `setIdentity(config:identity:)` and `setIdentity(to:)` are the async forms; the
  completion-handler `setIdentity(with:identity:completion:)` and
  `setIdentity(_:completion:)` still work, and so does the Combine and completion API
  everywhere else in this README. The async names carry a different label on purpose:
  the completion already has a default, so a same-label `async` overload would capture
  existing calls written inside an `async` function and require `try await`.
- `initialize(config:options:)` may also be called without a config; `setIdentity(config:identity:)`
  then carries it. Passing it here makes the locale and the relay settings ready before the first identity.
- `.off` as the environment registers for no remote notifications and subscribes no device.
- For a signed user call `setIdentity(to: .selfSignedWithAppSecret(userId:appSecret:))`; the SDK computes the
  HMAC-SHA512 digest itself and never persists the secret. `selfSigned(userId:secret:)` with a precomputed
  digest is still accepted.
- `removeIdentity()` unsubscribes the device, deletes the token and stops the relay. The
  completion form `removeIdentity(_:)` is unchanged.
- Reading `SinchPushSDK.shared.push` the first time creates the push pipeline; it is safe from any app
  delegate callback.

`push` also exposes:

| API | What it does |
| --- | --- |
| `handleNotification(_:)` | synchronous handling of an APNs payload; returns whether it belongs to Sinch |
| `handleBackgroundNotification(_:) async` | the same, then reports the delivery with a background `URLSession` |
| `handleWillPresentNotification(_:)` | presentation options for a foreground notification, `nil` when it is not Sinch |
| `handleNotificationResponse(_:)` | handles a tap or a dismissal |
| `handleEventsForBackgroundURLSession(identifier:completionHandler:)` | takes over the SDK's background upload sessions |
| `sendDeviceToken(_:)` | subscribes this device to the current identity |

## Permissions

```swift
let status = await SinchPushSDK.shared.push.requestNotificationPermission()
switch status {
case .granted:       break
case .denied:        break // the user has to change it in Settings
case .notDetermined: break
}

let current = await SinchPushSDK.shared.push.notificationPermissionStatus()
```

The async methods are named apart from the Combine ones on purpose: a same-name
`async` overload of the no-argument `askNotificationPermission()` would make
`push.askNotificationPermission().sink` ambiguous in an async context. Both APIs are
available:

```swift
// Completion handler, unchanged:
SinchPushSDK.shared.push.checkPushPermission { status in
    // the current state, without asking
}

// Combine, unchanged:
let publisher = SinchPushSDK.shared.push.askNotificationPermission() // AnyPublisher<SinchSDKNotificationStatus, Never>
```

## Notification Service Extension and App Group

The extension reports the delivery of every visible push, including after the user
force-quit the app. It is optional but recommended.

1. Add a Notification Service Extension target.
2. Add the `SinchPushSDKNotificationExtension` product (SPM) or pod (CocoaPods) to the
   extension target only.
3. Add the **App Groups** capability to the app and to the extension with the same
   group, and pass it to `initialize` as `options.appGroup`.
4. Call the SDK first thing in `didReceive`:

```swift
import UserNotifications
import SinchPushSDKNotificationExtension

final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        SinchPushNotificationExtension.didReceive(request, appGroup: "group.com.example.app")
        contentHandler(request.content)
    }
}
```

The app must also forward `handleEventsForBackgroundURLSession` (see above) so the SDK
learns the result of the upload. Step-by-step setup, signing, memory limits and
troubleshooting: [`Documentation/NotificationServiceExtension.md`](Documentation/NotificationServiceExtension.md).

## Encrypted pushes

E2EE is opt-in and uses system CryptoKit on iOS 17 and later. iOS 16 continues to
receive pushes and report delivery through the existing APIs. Sinch Push seals
the content to the device's public key when sealing is enabled for your app.
Use an HTTPS Push endpoint that supports sealed-message fetch over gRPC-Web.

To open sealed content before a notification is shown, set
`notificationExtensionConfigured: true` in the app initialization options and
give the app and extension the same App Group.

```swift
let options = SinchPushInitializeOptions(
    appGroup: "group.com.example.app",
    notificationExtensionConfigured: true
)
```

In the extension, use the session overload and forward the system expiry callback.

```swift
import UserNotifications
import SinchPushSDKNotificationExtension

final class NotificationService: UNNotificationServiceExtension {
    private let appGroup = "group.com.example.app"
    private var expireRequest: (() -> Void)?

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        if #available(iOS 17, *) {
            let session = SinchPushNotificationExtension.didReceive(
                request, appGroup: appGroup, contentHandler: contentHandler
            )
            expireRequest = { session.timeWillExpire() }
        } else {
            SinchPushNotificationExtension.didReceive(request, appGroup: appGroup)
            contentHandler(request.content)
        }
    }

    override func serviceExtensionTimeWillExpire() {
        expireRequest?()
    }
}
```

For app-only decryption, set `e2eeWithoutNotificationExtension: true` instead.
APNs shows the fallback while the app is closed, and the SDK can open the message
when the app receives or opens it. Read the device's E2EE mode and key status at
`SinchPushSDK.shared.e2ee.status`.

## Push relay

The relay is a WebSocket to the Sinch push relay, open only while the app is in the
foreground. Messages arrive immediately instead of waiting for APNs; in the background
and after termination pushes arrive through APNs. Nothing is delivered twice.

```swift
let push = SinchPushSDK.shared.push

// Swift concurrency: the current state first, then every change.
for await state in push.socketStates {
    print(state.status)
}

// Each relay message once, in order.
for await received in push.socketMessages {
    push.reportStatus(messageId: received.id, status: .displayed)
}

// The same data through the Combine publishers, unchanged:
push.socketState                 // status, relayEnabled, disabledReason, lastError, reconnectAttempts
push.socketStatePublisher        // every change, on the main thread, replays the current value
push.socketMessagePublisher      // every relay message once, on the main thread
push.installationId              // this installation's id, nil while the Keychain is locked

push.setRelayEnabled(false)      // persisted runtime switch; the identity and subscription stay
push.isRelayEnabled
push.reportStatus(messageId: "message-id", status: .displayed)   // or .dismissed
```

`socketStates` and `socketMessages` each start a fresh subscription when read and cancel
it when the stream terminates (when the `for await` loop leaves), so leaving a loop does
not leak a publisher.

The relay starts after `setIdentity` succeeds when the region has a relay URL, and
stops on `removeIdentity`. Relay messages are posted as local notifications, so the
`UNUserNotificationCenter` delegate forwarding above is required. Full details:
[`Documentation/PushRelay.md`](Documentation/PushRelay.md).

## In-app message alerts

The SDK renders in-app messages itself: it parses the payload of an APNs notification
or of a relay message (`owner` = `sinch`, `protobufPayload` = base64 `AppMessage`) and
presents the alert over the current view controller. Text, media, location, choices,
card and carousel layouts are supported.

```swift
// Turn the built-in rendering off; the SDK then posts a system notification instead.
SinchPushSDK.shared.inAppMessages.isEnabled = true

// Colours, fonts, images and strings. Start from `.default` and override what you need.
var theme = InAppMessageTheme.default
theme.cornerRadius = 16
theme.buttonBackgroundColor = .systemBlue
theme.buttonTitleColor = .white
SinchPushSDK.shared.inAppMessages.theme = theme
```

`InAppMessageDelegate` observes the alerts and can take rendering over. The async
`events` stream delivers the same lifecycle without a delegate:

```swift
for await event in SinchPushSDK.shared.inAppMessages.events {
    switch event {
    case .presented(let message):
        break
    case .actionTapped(let action, let message):
        if case .text(let postbackData) = action {
            sendPostback(postbackData)
        }
    case .dismissed(let message):
        break
    }
}
```

Each access to `events` is an independent consumer; the stream removes itself when
its `for await` loop ends. Multiple consumers, and a delegate alongside them, all get
every event.

The delegate API is unchanged:

```swift
import SinchPushSDK

@MainActor
final class InAppHandler: InAppMessageDelegate {

    // Return false to render the alert yourself; the SDK then shows nothing.
    func shouldPresent(_ message: InAppMessage) -> Bool { true }

    // The SDK opens url / tel: / Maps itself and still reports the tap here.
    // `.text(postbackData:)` has no built-in behaviour: send it to your backend.
    func didTapAction(_ action: InAppChoiceAction, in message: InAppMessage) {
        if case .text(let postbackData) = action {
            sendPostback(postbackData)
        }
    }

    func didDismiss(_ message: InAppMessage) {}
}

SinchPushSDK.shared.inAppMessages.delegate = InAppHandler()
```

`InAppMessages.queue` lists the alerts waiting to be shown, and
`present(_:)` queues one manually. The SDK renders on the main actor: set the delegate
and the theme from the main thread.

## OTP verification

Configure the OTP appearance on the main actor during app launch, before
`initialize` and before forwarding a notification tap. Apply it on every process
launch. The SDK keeps it in memory and uses a snapshot for each new screen.

```swift
@MainActor
func configureVerification() {
    SinchPushSDK.shared.push.otp.setOtpAppearance(.init(
        logoUrl: "https://cdn.example.com/wordmark.png",
        title: "Verify your sign-in",
        description: "Open the app only if you initiated this sign-in.",
        imageUrl: "https://cdn.example.com/verification.png",
        primaryButton: .init(color: "#0B5FFF", style: .filled)
    ))
}
```

Every field is optional. Use `setOtpAppearance(nil)` to reset the next screen.
The default title is **Verification**, with **Confirm it is you** underneath.
The primary button defaults to localized **Approve** or **Done** based on the
request mode. The secondary button defaults to localized **Cancel**. Button styles
are `.filled`, `.outlined` and `.text`. Labels only change the presentation.
The SDK sends the result defined by the request mode.

The title, description and button labels are limited to 120, 300 and 40 UTF-16
units respectively. Empty descriptions hide the subtitle. Blank titles and
button labels use the defaults. Colors accept `#RRGGBB` or `#RRGGBBAA`. The
background is opaque, and the SDK chooses contrasting text. Each media URL accepts
absolute HTTPS with a host and up to 2,048 UTF-16 units. The logo and illustration
load independently, and OTP actions are ready while they load. An unavailable
image leaves its slot hidden.

Use the APNs handlers in [Quick start](#quick-start). An OTP notification or
foreground relay frame is a hint to list the pending requests for the current
identity. The SDK can restore the saved session on a cold notification tap.
The app target owns this flow and the OTP screen. A SwiftUI app can attach
`.sinchOtp()` to its root view to host the screen as a full-screen cover.

To provide your own UI, retain a `SinchOtpDelegate` and assign it to
`SinchPushSDK.shared.push.otp.delegate` at startup. The SDK delivers the request
to the delegate and the app responds through `otp.respond(requestId:result:)`.
Send `OtpResult.approved` for approval requests and `OtpResult.confirmed` for
code requests. Both modes accept `OtpResult.cancelled`. Observe
`otp.events` for the server's answer. SDK rendering emits `.shown`.
`.templateResolved` is reserved for explicit legacy lab fetches. The optional
`OtpRequest.templateHash` is server metadata and does not affect appearance.

OTP requires a Push endpoint that returns `grpc-status` in response headers or a
gRPC-Web body trailer. A native gRPC endpoint that exposes status only in HTTP/2
trailers cannot complete these calls through the iOS `URLSession` transport.
Confirm this endpoint capability and real list and answer behavior in staging
before shipping OTP.

## Coming from `SinchChatSDK.shared.push`

`SinchChatSDK` 2.0.0 depends on SinchPushSDK and re-exports it, so nothing breaks if
you keep using `SinchChatSDK.shared.push`. To use push without chat:

| Before | After |
| --- | --- |
| `import SinchChatSDK` | `import SinchPushSDK` |
| `SinchChatSDK.shared.initialize(SinchInitializeOptions(pushNotificationMode: .prod, appGroup: …))` | `SinchPushSDK.shared.initialize(config: …, options: SinchPushInitializeOptions(environment: .prod, appGroup: …))` |
| `SinchChatSDK.shared.setIdentity(with:identity:)` | `SinchPushSDK.shared.setIdentity(with:identity:)` |
| `SinchChatSDK.shared.push.…` | `SinchPushSDK.shared.push.…` |
| in-app settings on the chat SDK | `SinchPushSDK.shared.inAppMessages` |

The SDK routes OTP hints to verification after delivery reporting and deduplication.
Other notifications continue through the in-app and addressee handlers. The
Keychain accounts, `UserDefaults` keys, App Group directory and background
session identifiers still use `com.sinch.chatsdk` names for migration.

## Documentation

- [`Documentation/NotificationServiceExtension.md`](Documentation/NotificationServiceExtension.md)
- [`Documentation/PushRelay.md`](Documentation/PushRelay.md)
- [`CHANGELOG.md`](CHANGELOG.md)
