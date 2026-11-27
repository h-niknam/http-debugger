// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "HTTPDebugger",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "HTTPDebugger", targets: ["HTTPDebuggerApp"]),
        .executable(name: "httpdebugger-proxy", targets: ["httpdebugger-proxy"]),
        .library(name: "HTTPDebuggerCore", targets: ["HTTPDebuggerCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.65.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.27.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.5.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", "3.0.0"..<"5.0.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.1.0"),
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.21.0"),
        // 1.17+ uses a language attribute newer than Swift 6.2.
        .package(url: "https://github.com/apple/swift-log.git", "1.6.0"..<"1.17.0"),
    ],
    targets: [
        .target(
            name: "HTTPDebuggerCore",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
            ]
        ),
        .executableTarget(
            name: "HTTPDebuggerApp",
            dependencies: ["HTTPDebuggerCore"]
        ),
        .executableTarget(
            name: "httpdebugger-proxy",
            dependencies: ["HTTPDebuggerCore"]
        ),
        .testTarget(
            name: "HTTPDebuggerCoreTests",
            dependencies: ["HTTPDebuggerCore"]
        ),
    ]
)
