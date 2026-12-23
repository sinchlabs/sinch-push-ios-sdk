Pod::Spec.new do |s|
  s.name             = 'SinchPushSDKNotificationExtension'
  s.version          = '1.3.1'
  s.summary          = 'Sinch Push delivery reporting and optional notification decryption'
  s.description      = <<-DESC
    The Notification Service Extension part of SinchPushSDK. Add this pod to the
    extension target only: `SinchPushNotificationExtension.didReceive(_:appGroup:)`
    reports the delivery of a Sinch push. The session overload also opens
    sealed notifications with system CryptoKit on iOS 17 and later.
    The extension uses system frameworks and has no third-party dependencies.
  DESC
  s.homepage         = 'https://github.com/sinchlabs/sinch-push-ios-sdk'
  s.license          = { :type => 'MIT', :file => 'LICENSE.md' }
  s.author           = { 'Sinch' => 'https://sinch.com' }
  s.source           = { :git => 'https://github.com/sinchlabs/sinch-push-ios-sdk.git', :tag => s.version.to_s }
  s.platform         = :ios, '16.0'
  s.swift_version    = '6.0'
  s.source_files     = 'Sources/SinchPushSDKNotificationExtension/**/*.swift'
  s.resource_bundles = {
    'SinchPushSDKNotificationExtension' => ['Sources/SinchPushSDKNotificationExtension/PrivacyInfo.xcprivacy']
  }
  s.frameworks       = 'Foundation', 'UserNotifications', 'CryptoKit'
  # CocoaPods compiles every subspec into one module, so the extension is a pod of
  # its own and shares the `package` symbols of SinchPushSDK. Both podspecs must pass
  # the same package name, otherwise the package-scoped API does not line up.
  s.pod_target_xcconfig = {
    'OTHER_SWIFT_FLAGS' => '$(inherited) -package-name SinchPushSDK',
    'BUILD_LIBRARY_FOR_DISTRIBUTION' => 'YES'
  }
end
