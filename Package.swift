// swift-tools-version: 6.0
import PackageDescription

// SwiftNIO's modules, for PaddockClient's link on Linux.
let linux = TargetDependencyCondition.when(platforms: [.linux])
let nio: [Target.Dependency] = [
    .product(name: "NIOCore", package: "swift-nio", condition: linux),
    .product(name: "NIOPosix", package: "swift-nio", condition: linux),
    .product(name: "NIOHTTP1", package: "swift-nio", condition: linux),
    .product(name: "NIOWebSocket", package: "swift-nio", condition: linux),
    .product(name: "NIOConcurrencyHelpers", package: "swift-nio", condition: linux),
    .product(name: "NIOSSL", package: "swift-nio-ssl", condition: linux),
]

// What crosses the wire and the client's side of the link, which builds off Apple too, for the
// client on Linux and Windows. PaddockCore re-exports it.
var targets: [Target] = [
    .target(
        name: "PaddockClient",
        dependencies: [
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows])),
            .target(name: "CWinHTTP", condition: .when(platforms: [.windows])),
        ] + nio,
        linkerSettings: [
            .linkedLibrary("winhttp", .when(platforms: [.windows])),
            .linkedLibrary("crypt32", .when(platforms: [.windows])),
        ]
    ),
    // WinHTTP's header for PaddockClient's link on Windows, which Swift's WinSDK module leaves out;
    // it builds to nothing elsewhere.
    .target(name: "CWinHTTP"),
    // The CLI's client commands, which use serve's pool and so run on every OS: login, acquire,
    // exec and the rest. The Mac's paddock adds its own commands to them.
    .target(
        name: "PaddockCommands",
        dependencies: ["PaddockClient", .product(name: "ArgumentParser", package: "swift-argument-parser")]
    ),
    .testTarget(
        name: "PaddockClientTests",
        dependencies: ["PaddockClient", .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux, .windows]))]
    ),
]
var products: [Product] = []
// Every package is declared on every OS, so Package.resolved is one file for all of them: one
// declared on macOS only would be dropped from it by a build elsewhere. Off macOS, SwiftPM warns
// that Yams isn't used.
let dependencies: [Package.Dependency] = [
    .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    // The official MCP SDK, for `paddock mcp`. Pinned exactly: it is pre-1.0 and changes its API.
    .package(url: "https://github.com/modelcontextprotocol/swift-sdk", exact: "0.12.1"),
    // Reads image files for `paddock build`. PaddockCore decodes them with any Decoder, so the
    // guest binaries, which link PaddockCore, don't carry a YAML parser.
    .package(url: "https://github.com/jpsim/Yams", from: "6.2.2"),
    // CryptoKit's API off Apple, for PaddockClient on Linux and Windows.
    .package(url: "https://github.com/apple/swift-crypto", from: "3.15.1"),
    // The link's TLS and WebSocket on Linux, where URLSession can't trust a private CA.
    .package(url: "https://github.com/apple/swift-nio", from: "2.105.2"),
    .package(url: "https://github.com/apple/swift-nio-ssl", from: "2.37.8"),
]

// The rest runs VMs, or drives them on a Mac, so it's declared on macOS only: `swift build` and
// `swift test` elsewhere build PaddockClient and its tests alone.
#if os(macOS)
targets += [
    .target(name: "PaddockCore", dependencies: ["PaddockClient"]),
    .executableTarget(
        name: "paddock",
        dependencies: [
            "PaddockCore",
            "PaddockCommands",
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
            .product(name: "MCP", package: "swift-sdk"),
            .product(name: "Yams", package: "Yams"),
        ]
    ),
    .executableTarget(name: "paddock-guestd", dependencies: ["PaddockCore"]),
    .executableTarget(name: "paddock-session", dependencies: ["PaddockCore"]),
    .executableTarget(name: "paddock-app", dependencies: ["PaddockCore"]),
    .testTarget(name: "PaddockCoreTests", dependencies: ["PaddockCore", .product(name: "Yams", package: "Yams")]),
    .testTarget(name: "PaddockTests", dependencies: ["paddock"]),
]
products += [
    .executable(name: "paddock", targets: ["paddock"]),
    .executable(name: "paddock-guestd", targets: ["paddock-guestd"]),
    .executable(name: "paddock-session", targets: ["paddock-session"]),
    // The menu bar app's executable; scripts/build.sh makes Paddock.app of it.
    .executable(name: "paddock-app", targets: ["paddock-app"]),
]
#else
// paddock off the Mac: the client commands alone, in a binary named paddock too.
targets += [
    .executableTarget(
        name: "paddock-client",
        dependencies: ["PaddockCommands", .product(name: "ArgumentParser", package: "swift-argument-parser")]
    ),
]
products += [.executable(name: "paddock", targets: ["paddock-client"])]
#endif

let package = Package(
    name: "paddock",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: dependencies,
    targets: targets
)
