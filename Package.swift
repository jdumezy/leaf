// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Leaf",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Leaf", targets: ["Leaf"]),
        .library(name: "Vellum", targets: ["Vellum"]),
    ],
    targets: [
        .systemLibrary(name: "CLeafCore", path: "Sources/CLeafCore/include"),
        .target(name: "LeafVim"),
        .target(name: "LeafMarkdown"),
        .target(name: "LeafNet"),
        .target(name: "LeafTools"),
        .target(name: "Vellum", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "vellum-bench", dependencies: ["Vellum"], path: "Sources/VellumBench",
                          swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "Leaf",
            dependencies: ["CLeafCore", "LeafVim", "LeafNet", "LeafMarkdown", "Vellum", "LeafTools"],
            exclude: ["Resources"],
            swiftSettings: [.swiftLanguageMode(.v5), .enableUpcomingFeature("BareSlashRegexLiterals")],
            linkerSettings: [.unsafeFlags(["-L", "core/target/release"])]
        ),
        .testTarget(name: "LeafMarkdownTests", dependencies: ["LeafMarkdown", "Leaf"]),
        .testTarget(name: "LeafVimTests", dependencies: ["LeafVim"]),
        .testTarget(name: "LeafNetTests", dependencies: ["LeafNet"]),
        .testTarget(name: "LeafToolsTests", dependencies: ["LeafTools"]),
        .testTarget(name: "VellumTests", dependencies: ["Vellum"], exclude: ["Fixtures"], swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
