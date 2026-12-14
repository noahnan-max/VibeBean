// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FrankBean",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [.library(name: "FrankBeanCore", targets: ["FrankBeanCore"])],
    dependencies: [.package(path: "../openbean")],
    targets: [
        .target(name: "FrankBeanCore", dependencies: [
            .product(name: "OpenBeanKit", package: "openbean")
        ]),
        .testTarget(name: "FrankBeanCoreTests", dependencies: [
            "FrankBeanCore", .product(name: "OpenBeanKit", package: "openbean")
        ])
    ]
)
