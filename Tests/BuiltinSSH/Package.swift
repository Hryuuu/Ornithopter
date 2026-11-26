// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "BuiltinSSHTests",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.0"),
        .package(url: "https://github.com/Joannis/swift-nio-ssh.git", exact: "0.3.5"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.105.2"),
    ],
    targets: [
        .executableTarget(
            name: "BuiltinSSHTests",
            dependencies: [
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
