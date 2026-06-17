// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Echo",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Echo", targets: ["Echo"])
    ],
    dependencies: [
        // GRDB.swift - SQLite with type-safe schema migrations, value-type row
        // mapping, and async DatabaseWriter support without bridging headers.
        // Pinned to 6.29.3 (minimum Swift 5.7).
        .package(url: "https://github.com/groue/GRDB.swift.git",
                 exact: "6.29.3"),
        // Sentry-Cocoa - opt-in crash reporting.
        // Pinned to 8.53.1 (macOS 10.13+).
        // Only initialised when the user opts in via crash_reporting_swift_enabled.
        // DSN injected by build-release engineer via Info.plist key "EchoSentryDSN".
        .package(url: "https://github.com/getsentry/sentry-cocoa.git",
                 exact: "8.53.1"),

        // MarkdownUI - GFM markdown rendering in AssistantBubble (headings, fenced
        // code blocks, tables, blockquotes, lists). MIT licence, pure-Swift.
        // Pinned to 2.4.1 (latest stable 2.x; replaced embedded cmark-gfm with
        // swiftlang/swift-cmark for better Swift 6 compatibility).
        // macOS floor: 12.0, safely under Echo's 14.0 floor.
        // Transitive deps (both pure-Swift, no security surface):
        //   gonzalezreal/NetworkImage 6.0.x - async image loading used by
        //     MarkdownUI's Image node.
        //   swiftlang/swift-cmark 0.4.x - CommonMark/GFM C parser wrapper.
        // No syntax highlighter in v1.
        .package(url: "https://github.com/gonzalezreal/swift-markdown-ui.git",
                 exact: "2.4.1"),
    ],
    targets: [
        .executableTarget(
            name: "Echo",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Sentry", package: "sentry-cocoa"),
                .product(name: "MarkdownUI", package: "swift-markdown-ui"),
            ],
            path: "Sources/Echo",
            resources: [
                // sandbox-exec SBPL profile template for the Node child.
                // Loaded at runtime by JSExecutorTool.renderSandboxProfile().
                .copy("Tools/echo-node-sandbox.sb.template"),
            ],
            swiftSettings: [
                .unsafeFlags(["-strict-concurrency=complete"])
            ]
        ),
        .testTarget(
            name: "EchoTests",
            dependencies: [
                "Echo",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Sentry", package: "sentry-cocoa"),
                .product(name: "MarkdownUI", package: "swift-markdown-ui"),
            ],
            path: "Tests/EchoTests"
        )
    ]
)
