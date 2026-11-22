// swift-tools-version:5.9
import PackageDescription

// CardCore contains everything that does not need an iPhone: the DESFire
// command encoding, response parsing, the card scanner and the balance logic.
// It builds and tests on macOS and Linux (`swift test`), so the protocol code
// can be verified without NFC hardware.
let package = Package(
    name: "CardCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [
        .library(name: "CardCore", targets: ["CardCore"]),
    ],
    targets: [
        .target(name: "CardCore"),
        .testTarget(name: "CardCoreTests", dependencies: ["CardCore"]),
    ]
)
