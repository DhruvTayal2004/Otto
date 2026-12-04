import Foundation
import Testing

@testable import OttoMemory

/// Agents learn from their bootstrap which channels exist (issue #130), and nothing
/// credential-shaped ever reaches the packet.
struct ConnectedEcosystemTests {
  private func bootstrap(_ lines: [String]?) -> AgentMemoryBootstrap {
    AgentMemoryBootstrap(
      charter: AgentCharter(layers: [AgentCharter.ottoSafetyLayer]), personalEntries: [],
      operatingEntries: [], project: "Demo", brainPath: "/tmp/brain",
      permissionSummary: "read-only", connectedEcosystem: lines,
      generatedAt: Date(timeIntervalSince1970: 0))
  }

  @Test func ecosystemSectionListsChannelsAndPointsAtNotifyUser() {
    let packet = bootstrap([
      "Telegram — connected as @otto_bot; paired to a private chat; bots allowed: @scout",
      "Gmail — 2 accounts connected",
      "Home brief — available",
    ])
    let text = packet.promptText
    #expect(text.contains("## Connected ecosystem"))
    #expect(text.contains("- Telegram — connected as @otto_bot; paired to a private chat"))
    #expect(text.contains("- Gmail — 2 accounts connected"))
    #expect(text.contains("notify.user"))
    // It sits before the memory rules, after the project facts.
    if let ecosystem = text.range(of: "## Connected ecosystem"),
      let rules = text.range(of: "## Memory rules")
    {
      #expect(ecosystem.lowerBound < rules.lowerBound)
    } else {
      Issue.record("Both sections should be present")
    }
  }

  @Test func noEcosystemMeansNoSectionAndAStableHash() {
    #expect(!bootstrap(nil).promptText.contains("Connected ecosystem"))
    #expect(!bootstrap([]).promptText.contains("Connected ecosystem"))
    #expect(
      bootstrap(["Home brief — available"]).contentHash
        == bootstrap(["Home brief — available"]).contentHash)
    #expect(bootstrap(["Home brief — available"]).contentHash != bootstrap(nil).contentHash)
  }

  @Test func credentialShapedTextNeverReachesThePacket() {
    let secrets = [
      "123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw",
      "sk-ant-api03-abcdefghijklmnopqrstuvwxyz",
      "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
      "xoxb-1234567890-abcdefghijkl",
      "Bearer eyJhbGciOiJIUzI1NiJ9.payload.signature",
      "person@example.com",
      "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5",
    ]
    let packet = bootstrap(secrets.map { "Leaky connector — token \($0)" })
    let text = packet.promptText
    for secret in secrets {
      #expect(!text.contains(secret), "\(secret) leaked")
    }
    #expect(text.contains("[redacted]"))
    // Handles and plain status survive.
    let safe = ConnectedEcosystem.sanitized(["Telegram — connected as @otto_bot"])
    #expect(safe == ["Telegram — connected as @otto_bot"])
  }

  @Test func ecosystemIsBounded() {
    let many = (0..<40).map { "Service \($0) — " + String(repeating: "x", count: 10) }
    #expect(ConnectedEcosystem.sanitized(many).count == ConnectedEcosystem.maxLines)
    let long = ConnectedEcosystem.sanitized([String(repeating: "word ", count: 200)])
    #expect(long.first?.count == ConnectedEcosystem.maxLineLength)
    #expect(ConnectedEcosystem.sanitized(["", "  ", "a\nb"]) == ["a b"])
  }
}
