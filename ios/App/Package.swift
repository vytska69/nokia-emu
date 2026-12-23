// swift-tools-version:5.9
// Only for testing the parts without UIKit on any computer: `swift test --package-path ios/App`. The app itself is built from ios/project.yml.
import PackageDescription

let package = Package(
    name: "NokiaAppCore",
    targets: [
        .target(name: "NokiaRing", path: "Support", publicHeadersPath: "."),
        .target(name: "NokiaAppCore", path: "Core"),
        .testTarget(name: "CoreTests", dependencies: ["NokiaAppCore", "NokiaRing"], path: "Tests/CoreTests"),
    ]
)
