// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "OpenLiveMix",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/HaishinKit/HaishinKit.swift.git", exact: "2.3.3"),
    ],
    targets: [
        .executableTarget(
            name: "OpenLiveMix",
            dependencies: [
                .product(name: "HaishinKit", package: "HaishinKit.swift"),
                .product(name: "RTMPHaishinKit", package: "HaishinKit.swift"),
            ],
            path: "Sources/OpenLiveMix"
        )
    ],
    swiftLanguageModes: [.v5]
)
