// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HongguoModule",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "HongguoModule", targets: ["HongguoModule"])
    ],
    targets: [
        .target(
            name: "HongguoModule",
            path: "Sources/HongguoModule",
            exclude: [
                "Media/README.md",
                "Networking/VERIFICATION.md"
            ],
            resources: [
                .process("Resources"),
                .process("Assets.xcassets")
            ],
            linkerSettings: [
                .linkedLibrary("z")
            ]
        )
    ]
)
