# The version is read from Sources/ApptorPush/Version.swift, the one place it is written.
version = File.read(File.join(__dir__, 'Sources/ApptorPush/Version.swift'))[/sdkVersion = "([^"]+)"/, 1]
raise 'sdkVersion not found in Sources/ApptorPush/Version.swift' unless version

Pod::Spec.new do |s|
  s.name             = 'ApptorPush'
  s.version          = version
  s.summary          = 'Apptor push notifications for iOS: device registration, receipts and taps.'
  s.description      = <<-DESC
    Registers an iOS app's devices with Apptor push notifications and reports
    receipts and taps. The Core subspec is the app SDK; the Extension subspec is
    for the app's notification service extension (image attachment, received receipt).
  DESC
  s.homepage         = 'https://github.com/Apptor-AI/apptor-ios-sdk'
  s.license          = { :type => 'MIT', :file => 'LICENSE' }
  s.author           = { 'Apptor' => 'info@apptor-ai.com' }
  s.source           = { :git => 'https://github.com/Apptor-AI/apptor-ios-sdk.git', :tag => "v#{s.version}" }

  s.ios.deployment_target = '15.0'
  s.swift_versions   = ['5.9']
  s.frameworks       = 'Foundation', 'UserNotifications'

  # CocoaPods compiles a pod into ONE module, `ApptorPush`, whichever subspecs are
  # used: the shared ApptorPushCore files join it (hence the `#if SWIFT_PACKAGE`
  # guard on `import ApptorPushCore`), and the sources' `package` declarations need
  # a package name, which SwiftPM would otherwise pass.
  s.pod_target_xcconfig = { 'OTHER_SWIFT_FLAGS' => '$(inherited) -package-name ApptorPush' }

  s.default_subspecs = 'Core'

  # The app SDK. Link to the app target.
  s.subspec 'Core' do |core|
    core.source_files   = 'Sources/ApptorPushCore/**/*.swift', 'Sources/ApptorPush/**/*.swift'
    # Resources.swift reads SwiftPM's Bundle.module and exists for the tests only.
    core.exclude_files  = 'Sources/ApptorPush/Internal/Resources.swift'
    core.resource_bundles = { 'ApptorPush_Privacy' => ['Sources/ApptorPush/Resources/PrivacyInfo.xcprivacy'] }
    core.frameworks     = 'UIKit', 'Security'
  end

  # For the notification service extension. It must not pull in the app SDK,
  # which uses UIApplication.shared and cannot be built for an extension.
  s.subspec 'Extension' do |ext|
    ext.source_files    = 'Sources/ApptorPushCore/**/*.swift', 'Sources/ApptorPushExtension/**/*.swift'
    ext.exclude_files   = 'Sources/ApptorPushExtension/Resources.swift'
    ext.resource_bundles = { 'ApptorPushExtension_Privacy' => ['Sources/ApptorPushExtension/Resources/PrivacyInfo.xcprivacy'] }
  end
end
