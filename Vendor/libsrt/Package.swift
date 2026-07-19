// swift-tools-version:5.9
// Vendored binary distribution of libsrt (Haivision SRT, MPL-2.0),
// prebuilt as an xcframework by the HaishinKit project and pinned by checksum.
import PackageDescription

let package = Package(
    name: "libsrt",
    products: [
        .library(name: "libsrt", targets: ["libsrt"])
    ],
    targets: [
        .binaryTarget(
            name: "libsrt",
            url: "https://github.com/HaishinKit/libsrt-xcframework/releases/download/v1.5.4/libsrt.xcframework.zip",
            checksum: "76879e2802e45ce043f52871a0a6764d57f833bdb729f2ba6663f4e31d658c4a"
        )
    ]
)
