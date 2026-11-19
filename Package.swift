// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "ScreenPin", platforms: [.macOS(.v13)],
  products: [
    .executable(name: "ScreenPin", targets: ["ScreenPin"]),
    .executable(name: "SnapinMCP", targets: ["SnapinMCP"]),
  ],
  targets: [
    .target(name: "SnapinAgentProtocol"),
    .executableTarget(
      name: "ScreenPin", dependencies: ["SnapinAgentProtocol"],
      linkerSettings: [
        .linkedFramework("AppKit"), .linkedFramework("Carbon"), .linkedFramework("Vision"),
        .linkedFramework("Security"),
      ]),
    .executableTarget(name: "SnapinMCP", dependencies: ["SnapinAgentProtocol"]),
    .testTarget(name: "ScreenPinTests", dependencies: ["ScreenPin"]),
    .testTarget(name: "SnapinMCPTests", dependencies: ["SnapinMCP"]),
    .testTarget(name: "SnapinAgentProtocolTests", dependencies: ["SnapinAgentProtocol"]),
  ])
