// swift-tools-version: 5.9
import PackageDescription

// PrinterKit: everything Layerpeek knows about talking to the printers, with no UI in it, so it can be
// built and exercised on a Mac (`swift test`, `swift run printerprobe ...`) as well as inside the app.
let package = Package(
    name: "PrinterKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "PrinterKit", targets: ["PrinterKit"]),
        .executable(name: "printerprobe", targets: ["printerprobe"]),
    ],
    targets: [
        .target(name: "PrinterKit"),
        .executableTarget(name: "printerprobe", dependencies: ["PrinterKit"]),
        .testTarget(name: "PrinterKitTests", dependencies: ["PrinterKit"]),
    ]
)
