// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "JCDSCachePlatform",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "PlatformIPC", targets: ["PlatformIPC"]),
        .executable(name: "JCDSCacheGateway", targets: ["CacheGateway"]),
        .executable(name: "JCDSCacheHelper", targets: ["CacheHelper"]),
        .executable(name: "JCDSSettingsAuthorization", targets: ["SettingsAuthorization"]),
        .executable(name: "JCDSServiceRegistration", targets: ["ServiceRegistration"]),
        .executable(name: "JCDSAssetCache", targets: ["CacheCLI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.3"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.28.0"),
    ],
    targets: [
        .target(name: "PlatformIPC"),
        .target(name: "CacheTransfer", dependencies: [
            "PlatformIPC",
            .product(name: "NIOCore", package: "swift-nio"),
            .product(name: "NIOHTTP1", package: "swift-nio"),
            .product(name: "NIOPosix", package: "swift-nio"),
            .product(name: "NIOTransportServices", package: "swift-nio-transport-services"),
        ]),
        .target(name: "PlatformDaemon", dependencies: ["PlatformIPC", "CacheTransfer"]),
        .executableTarget(name: "CacheGateway", dependencies: ["PlatformDaemon"]),
        .executableTarget(name: "CacheHelper", dependencies: ["PlatformDaemon"]),
        .executableTarget(name: "SettingsAuthorization", dependencies: ["PlatformIPC"]),
        .executableTarget(name: "ServiceRegistration", dependencies: ["PlatformIPC"]),
        .executableTarget(name: "CacheCLI", dependencies: ["PlatformIPC"]),
        .testTarget(name: "PlatformTests", dependencies: ["PlatformDaemon", "PlatformIPC", "CacheTransfer"]),
    ]
)
