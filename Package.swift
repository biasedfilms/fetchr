// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FetchrCore",
    platforms: [.macOS(.v14)],
    products: [.library(name: "FetchrCore", targets: ["FetchrCore"])],
    targets: [
        .target(name: "FetchrCore"),
        .testTarget(name: "FetchrCoreTests", dependencies: ["FetchrCore"], resources: [.copy("Fixtures")])
    ]
)
