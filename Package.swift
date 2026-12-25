// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "BackgroundDownloaderIntegrityTests",
    platforms: [.macOS(.v13)],
    dependencies: [.package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.21")],
    targets: [
        .target(name: "DownloadIntegrity", dependencies: [.product(name: "ZIPFoundation", package: "ZIPFoundation")], path: "Sources", sources: ["DownloadIntegrity.swift"]),
        .testTarget(name: "DownloadIntegrityTests", dependencies: ["DownloadIntegrity"], path: "Tests")
    ]
)
