// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "OrbitKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "OrbitKit", targets: ["OrbitKit"]),
        .executable(name: "orbit-sim", targets: ["orbit-sim"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-certificates", from: "1.5.0"),
    ],
    targets: [
        .target(name: "OrbitKit", dependencies: [.product(name: "X509", package: "swift-certificates")]),
        .executableTarget(name: "orbit-sim", dependencies: ["OrbitKit"]),
        .testTarget(name: "OrbitKitTests", dependencies: ["OrbitKit"]),
    ]
)
