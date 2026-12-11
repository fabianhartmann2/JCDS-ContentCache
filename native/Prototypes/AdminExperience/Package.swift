// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "JCDSAdminPreview",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(name: "JCDSAdminPreview", path: "Sources"),
        .testTarget(name: "PreviewTests", dependencies: ["JCDSAdminPreview"])
    ]
)
