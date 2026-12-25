// swift-tools-version: 5.9
import PackageDescription
import AppleProductTypes

let package = Package(
    name: "MuseMulti",
    platforms: [
        .iOS("17.0")
    ],
    products: [
        .iOSApplication(
            name: "MuseMulti",
            targets: ["AppModule"],
            bundleIdentifier: "com.zhangxingyu.musemulti",
            teamIdentifier: "",
            displayVersion: "1.0",
            bundleVersion: "1",
            appIcon: .asset("AppIcon"),
            accentColor: .presetColor(.blue),
            supportedDeviceFamilies: [.phone, .pad],
            supportedInterfaceOrientations: [
                .portrait,
                .landscapeRight,
                .landscapeLeft,
                .portraitUpsideDown
            ]
        )
    ],
    targets: [
        .executableTarget(
            name: "AppModule",
            path: "Sources/AppModule",
            resources: [.process("Assets.xcassets"), .copy("muse-avatar.png")]
        )
    ]
)
