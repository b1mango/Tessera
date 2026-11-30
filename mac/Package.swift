// swift-tools-version: 6.0
import Foundation
import MachO
import PackageDescription

// Resolve paths from this manifest so the repository may live under a path
// containing spaces or non-ASCII characters.
let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let repoRoot = packageDirectory.deletingLastPathComponent().standardizedFileURL.path
let coreIncludeDir = "\(repoRoot)/core/include"
let coreLibDir: String = {
    if let value = ProcessInfo.processInfo.environment["TESSERA_CORE_LIB_DIR"], !value.isEmpty {
        return value
    }
    return "\(repoRoot)/core/target/debug"
}()

// Swift targets importing CTesseraCore need the generated header directory too.
let coreHeaderSwiftSettings: [SwiftSetting] = [
    .unsafeFlags(["-Xcc", "-I\(coreIncludeDir)"])
]

// With Command Line Tools only, a clean `swift test` intermittently omits the
// Swift Testing macro plugin directory ("plugin for module 'TestingMacros' not
// found"). Point the compiler at the plugin of the toolchain that is evaluating
// this manifest, located through the loaded PackageDescription library.
let swiftTestingPluginDir: String? = {
    let marker = "/usr/lib/swift/pm/ManifestAPI/"
    for index in 0..<_dyld_image_count() {
        guard let name = _dyld_get_image_name(index) else { continue }
        let image = String(cString: name)
        guard let range = image.range(of: marker) else { continue }
        let plugins = "\(image[..<range.lowerBound])/usr/lib/swift/host/plugins/testing"
        return FileManager.default.fileExists(atPath: plugins) ? plugins : nil
    }
    return nil
}()

let testSwiftSettings: [SwiftSetting] =
    coreHeaderSwiftSettings
    + (swiftTestingPluginDir.map { [.unsafeFlags(["-plugin-path", $0])] } ?? [])

let package = Package(
    name: "Tessera",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Tessera", targets: ["Tessera"])
    ],
    targets: [
        .target(
            name: "CTesseraCore",
            path: "Sources/CTesseraCore",
            cSettings: [
                .unsafeFlags(["-I\(coreIncludeDir)"])
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(coreLibDir)", "-ltessera_core"])
            ]
        ),
        .executableTarget(
            name: "Tessera",
            dependencies: ["CTesseraCore"],
            path: "Sources/Tessera",
            exclude: ["Resources/Info.plist", "Resources/AppIcon.icns", "Resources/AppIcon.png"],
            resources: [
                // Plain-text copy: Command Line Tools lack the offline `metal`
                // compiler, so the shader is compiled at runtime.
                .copy("Treemap/Shaders.metal"),
                .copy("Resources/zh-Hans.lproj"),
                .copy("Resources/en.lproj"),
                .copy("Resources/zap-rules.json"),
            ],
            swiftSettings: coreHeaderSwiftSettings,
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("QuickLookUI"),
            ]
        ),
        .testTarget(
            name: "TesseraTests",
            dependencies: ["Tessera", "CTesseraCore"],
            path: "Tests/TesseraTests",
            swiftSettings: testSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
