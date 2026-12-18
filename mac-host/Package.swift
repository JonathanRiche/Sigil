// swift-tools-version:5.9
// Sigil macOS host: a Gliff protocol v1 server for the Sigil Android client.
// Build on the Mac with `swift build -c release`; scripts/build-app.sh assembles
// "Sigil Host.app" and the `gliff-server` command.
import PackageDescription

let package = Package(
    name: "SigilMacHost",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SigilHost", targets: ["SigilHost"]),
        .executable(name: "gliff-server", targets: ["GliffServerShim"]),
    ],
    targets: [
        // Pure Swift: CBOR, framing, messages, keycode map, Annex B conversion.
        .target(name: "GliffProto"),
        // The menu-bar app that owns Screen Recording and Accessibility.
        .executableTarget(name: "SigilHost", dependencies: ["GliffProto"]),
        // The command sshd runs: relays stdio to the app's Unix socket.
        .executableTarget(name: "GliffServerShim", dependencies: ["GliffProto"]),
        .testTarget(name: "GliffProtoTests", dependencies: ["GliffProto"]),
        .testTarget(name: "SigilHostTests", dependencies: ["SigilHost"]),
    ]
)
