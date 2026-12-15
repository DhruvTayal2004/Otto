import Foundation
import Testing

@testable import OttoRuntime

@Suite("Codex binary selection")
struct CodexBinarySelectionTests {
  @Test("Codex executable candidates include standalone Codex.app alongside ChatGPT.app")
  func codexAppCandidatePaths() throws {
    let root = FileManager.default.temporaryDirectory.appending(
      path: "otto-codex-candidates-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }
    let appsDir = root.appending(path: "Applications", directoryHint: .isDirectory)
    let pathBin = root.appending(path: "bin", directoryHint: .isDirectory)

    let codexAppWrapper = appsDir.appending(
      path: "Codex.app/Contents/Resources/codex-cli/bin/codex")
    let codexAppLegacy = appsDir.appending(path: "Codex.app/Contents/Resources/codex")
    let chatGPTWrapper = appsDir.appending(
      path: "ChatGPT.app/Contents/Resources/codex-cli/bin/codex")
    let chatGPTLegacy = appsDir.appending(path: "ChatGPT.app/Contents/Resources/codex")
    let pathCodex = pathBin.appending(path: "codex")

    for executable in [codexAppWrapper, codexAppLegacy, chatGPTWrapper, chatGPTLegacy, pathCodex] {
      try makeExecutableStub(at: executable, version: "codex-cli 0.177.4")
    }

    let candidates = CodexAdapter.executableCandidates(
      applicationDirectories: [appsDir.path],
      environment: ["PATH": pathBin.path],
      homeDirectory: root.path
    )

    let expectedPrefix = [
      codexAppWrapper.standardizedFileURL.path,
      codexAppLegacy.standardizedFileURL.path,
      chatGPTWrapper.standardizedFileURL.path,
      chatGPTLegacy.standardizedFileURL.path,
      pathCodex.standardizedFileURL.path,
    ]
    #expect(Array(candidates.prefix(expectedPrefix.count)) == expectedPrefix)
  }

  @Test("Semver parser compares major.minor.patch and ranks pre-release below stable")
  func semverComparison() throws {
    let alpha1 = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.0-alpha.1"))
    let alpha2 = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.0-alpha.2"))
    let alpha10 = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.0-alpha.10"))
    let beta1 = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.0-beta.1"))
    let rc1 = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.0-rc.1"))
    let stable = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.0"))
    let stableWithBuild = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.0+build.42"))
    let patch = try #require(CodexAdapter.Semver.parse("codex-cli 0.178.1"))
    let old = try #require(CodexAdapter.Semver.parse("codex-cli 0.160.1"))

    #expect(old < alpha1)
    #expect(alpha1 < alpha2)
    #expect(alpha2 < alpha10)
    #expect(alpha10 < beta1)
    #expect(beta1 < rc1)
    #expect(rc1 < stable)
    #expect(stable == stableWithBuild)
    #expect(!(stable < stableWithBuild))
    #expect(!(stableWithBuild < stable))
    #expect(stable < patch)
    #expect(CodexAdapter.Semver.parse("codex-cli dev") == nil)
  }

  @Test("Highest semver candidate wins even when listed later, and pre-release loses to stable")
  func highestVersionSelection() async throws {
    let root = FileManager.default.temporaryDirectory.appending(
      path: "otto-codex-semver-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: root) }

    let broken = root.appending(path: "broken-codex")
    let older = root.appending(path: "older-codex")
    let prerelease = root.appending(path: "prerelease-codex")
    let stable = root.appending(path: "stable-codex")

    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try Data("#!/bin/sh\nexit 126\n".utf8).write(to: broken)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.path)
    try makeExecutableStub(at: older, version: "codex-cli 0.160.1")
    try makeExecutableStub(at: prerelease, version: "codex-cli 0.177.4-rc.1")
    try makeExecutableStub(at: stable, version: "codex-cli 0.177.4")

    let selected = await CodexAdapter.highestVersionWorking(
      candidates: [broken.path, older.path, prerelease.path, stable.path]
    )
    #expect(selected?.path == stable.path)
    #expect(selected?.version == "codex-cli 0.177.4")

    // When only older and prerelease are present, higher minor/patch prerelease beats older stable.
    let selectedPre = await CodexAdapter.highestVersionWorking(
      candidates: [older.path, prerelease.path]
    )
    #expect(selectedPre?.path == prerelease.path)
  }

  @Test("Equal semver versions tie-break by candidate preference order")
  func tieBreakByPreferenceOrder() async {
    let first = "/Applications/Codex.app/Contents/Resources/codex-cli/bin/codex"
    let second = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
    let third = "/opt/homebrew/bin/codex"

    let selected = await CodexAdapter.highestVersionWorking(
      candidates: [first, second, third],
      probe: { path in
        switch path {
        case first: "codex-cli 0.177.4"
        case second: "codex-cli 0.177.4"
        case third: "codex-cli 0.160.1"
        default: nil
        }
      }
    )
    #expect(selected?.path == first)
    #expect(selected?.version == "codex-cli 0.177.4")
  }

  @Test("Parseable semver beats unparseable output; unparseable outputs tie-break by preference")
  func unparseableVersionHandling() async {
    let first = "/preferred/codex"
    let second = "/fallback/codex"

    let parseableWins = await CodexAdapter.highestVersionWorking(
      candidates: [first, second],
      probe: { $0 == first ? "codex-cli dev" : "codex-cli 0.177.4" }
    )
    #expect(parseableWins?.path == second)

    let bothUnparseable = await CodexAdapter.highestVersionWorking(
      candidates: [first, second],
      probe: { $0 == first ? "codex-cli dev-a" : "codex-cli dev-b" }
    )
    #expect(bothUnparseable?.path == first)
  }

  @Test("A later probe finishing first does not change equal-version preference")
  func completionOrderDoesNotChangePreference() async {
    let selected = await CodexAdapter.highestVersionWorking(
      candidates: ["first", "second"],
      probe: { path in
        if path == "first" { try? await Task.sleep(for: .milliseconds(50)) }
        return "codex-cli 0.177.4"
      })
    #expect(selected?.path == "first")
    #expect(await CodexAdapter.highestVersionWorking(candidates: [], probe: { _ in nil }) == nil)
  }

  @Test("Selection scans candidates beyond the concurrency limit without exceeding it")
  func everyCandidateIsProbedWithBoundedConcurrency() async {
    let tracker = ProbeTracker()
    let selected = await CodexAdapter.highestVersionWorking(
      candidates: (0..<12).map(String.init),
      probe: { path in
        await tracker.start()
        try? await Task.sleep(for: .milliseconds(10))
        await tracker.finish()
        return "codex-cli 0.177.\(path)"
      })
    let totals = await tracker.totals()
    #expect(selected?.path == "11")
    #expect(totals.count == 12)
    #expect(totals.maximum <= 4)
  }

  private actor ProbeTracker {
    private var active = 0
    private var count = 0
    private var maximum = 0

    func start() {
      active += 1
      count += 1
      maximum = max(maximum, active)
    }

    func finish() { active -= 1 }
    func totals() -> (count: Int, maximum: Int) { (count, maximum) }
  }

  @Test("Version probes terminate a hung launcher even when it ignores TERM")
  func hungProbeIsBounded() async throws {
    let script = try makeProbeScript("trap '' TERM\nexec sleep 60")
    defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
    let clock = ContinuousClock()
    let start = clock.now
    let version = await CodexAdapter.probeVersion(
      executable: script.path, timeout: .milliseconds(100))
    #expect(version == nil)
    #expect(start.duration(to: clock.now) < .seconds(5))
  }

  @Test("Oversized output is rejected and the probe is stopped")
  func oversizedProbeIsBounded() async throws {
    let script = try makeProbeScript("exec /usr/bin/yes codex-cli-0.177.4")
    defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
    #expect(await CodexAdapter.probeVersion(executable: script.path) == nil)
  }

  @Test("Cancellation stops an in-flight launcher and cannot return an installation")
  func cancelledProbeIsStopped() async throws {
    let script = try makeProbeScript("exec sleep 60")
    defer { try? FileManager.default.removeItem(at: script.deletingLastPathComponent()) }
    let pending = Task {
      await CodexAdapter.probeVersion(executable: script.path, timeout: .seconds(60))
    }
    try await Task.sleep(for: .milliseconds(50))
    pending.cancel()
    #expect(await pending.value == nil)
  }

  private func makeProbeScript(_ body: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "codex-probe-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let script = directory.appending(path: "codex")
    try Data("#!/bin/sh\n\(body)\n".utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    return script
  }

  private func makeExecutableStub(at url: URL, version: String) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nprintf '\(version)\\n'\n".utf8).write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
  }
}
