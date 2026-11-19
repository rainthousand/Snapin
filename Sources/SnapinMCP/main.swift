import Foundation

// This process intentionally has no AppKit, ScreenCaptureKit, UI, or TCC code. It only adapts
// MCP stdio JSON-RPC to Snapin.app's authenticated local Unix-domain socket.
if UnixSocketBrokerClient.runSingleRequestRelayIfRequested() {
  // Upgrade relay uses private pipes and completes exactly one broker request.
} else if CommandLine.arguments.dropFirst().contains("--diagnose") {
  MCPDiagnostics.run()
} else {
  MCPServer().run()
}
