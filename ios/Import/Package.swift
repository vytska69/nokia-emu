// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NokiaImport",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "NokiaImport", targets: ["NokiaImport"])],
    targets: [
        .target(name: "CImport", linkerSettings: [.linkedLibrary("z"), .linkedLibrary("dl", .when(platforms: [.linux]))]),
        .target(name: "NokiaImport", dependencies: ["CImport"]),
        .executableTarget(name: "nokia-import", dependencies: ["NokiaImport"]),
        .testTarget(name: "NokiaImportTests", dependencies: ["NokiaImport", "CImport"]),
    ]
)
