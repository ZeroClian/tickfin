// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "StockBar",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "StockCore", targets: ["StockCore"]),
        .executable(name: "StockBar", targets: ["StockBar"]),
        .executable(name: "TickfinTerminalData", targets: ["TickfinTerminalData"])
    ],
    targets: [
        .target(name: "StockCore"),
        .executableTarget(name: "StockBar", dependencies: ["StockCore"]),
        .executableTarget(name: "TickfinTerminalData", dependencies: ["StockCore"]),
        .testTarget(name: "StockCoreTests", dependencies: ["StockCore"]),
        .testTarget(name: "StockBarTests", dependencies: ["StockBar", "StockCore"])
    ]
)
