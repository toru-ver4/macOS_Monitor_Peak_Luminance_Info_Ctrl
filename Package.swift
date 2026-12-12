// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MonitorPeak",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MonitorPeakCore", targets: ["MonitorPeakCore"]),
        .executable(name: "monitor-peak", targets: ["MonitorPeakCLI"]),
        .executable(name: "MonitorPeak", targets: ["MonitorPeakGUI"])
    ],
    targets: [
        .target(name: "MonitorPeakCore"),
        .executableTarget(name: "MonitorPeakCLI", dependencies: ["MonitorPeakCore"]),
        .executableTarget(name: "MonitorPeakGUI", dependencies: ["MonitorPeakCore"]),
        .testTarget(name: "MonitorPeakCoreTests", dependencies: ["MonitorPeakCore"])
    ]
)
