// swift-tools-version:5.9
// libssh2 with the OpenSSL backend, prebuilt by build.sh into one static
// universal library. See VERSIONS.txt and licenses/.
import PackageDescription

let package = Package(
    name: "CLibssh2",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CLibssh2", targets: ["CLibssh2"])
    ],
    targets: [
        .binaryTarget(name: "CLibssh2", path: "CLibssh2.xcframework")
    ]
)
