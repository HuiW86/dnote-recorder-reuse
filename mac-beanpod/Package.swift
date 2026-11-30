// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BeanKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "BeanKit", targets: ["BeanKit"]),
        .executable(name: "beanpod", targets: ["beanpod"]),
    ],
    dependencies: [
        // 闻笺's card modules, for the D·NOTE container test (docs/adr/014).
        .package(path: "../app/ReviveKit"),
    ],
    targets: [
        .target(name: "BeanKit"),
        .executableTarget(name: "beanpod", swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "BeanKitTests", dependencies: ["BeanKit"], resources: [.copy("Fixtures")]),
        .testTarget(name: "DNoteBridgeTests", dependencies: [
            "BeanKit", .product(name: "ReviveKit", package: "ReviveKit"),
        ]),
    ]
)
