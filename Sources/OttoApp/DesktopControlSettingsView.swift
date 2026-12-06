import AppKit
import ApplicationServices
import OttoApplicationTools
import OttoRuntime
import SwiftUI

/// Whether desktop control works from this app process, answered without launching anything.
/// Otto spawns agent-desktop itself, so macOS attributes the Accessibility grant to Otto, and
/// `AXIsProcessTrusted` is the same answer the CLI gets.
///
/// macOS ties a grant to the app's code signature. An ad-hoc signed Otto has no stable identity,
/// so a grant made for an earlier build still shows as switched on in System Settings while
/// this build stays untrusted. The fix is to remove the stale entry and grant again.
enum DesktopControlReadiness {
  static var isInstalled: Bool { AgentDesktopLocator.isInstalled }
  static var hasAccessibility: Bool { AXIsProcessTrusted() }
  /// Cached by macOS for the life of the process: a new grant shows only after a relaunch.
  static var hasScreenRecording: Bool { CGPreflightScreenCaptureAccess() }
  static var isReady: Bool { isInstalled && hasAccessibility }

  static var appName: String {
    Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
      ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Otto"
  }
  static var bundleIdentifier: String? { Bundle.main.bundleIdentifier }
  static var appPath: String { Bundle.main.bundleURL.path }
}

@MainActor
final class DesktopControlSetupModel: ObservableObject {
  @Published var installed = DesktopControlReadiness.isInstalled
  @Published var executable: String?
  @Published var version: String?
  @Published var accessibility = DesktopControlReadiness.hasAccessibility
  @Published var screenRecording = DesktopControlReadiness.hasScreenRecording
  @Published var busy: String?
  @Published var message: String?

  private let runner = AgentDesktopRunner()

  var brewPath: String? {
    ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first {
      FileManager.default.isExecutableFile(atPath: $0)
    }
  }

  /// Re-reads the permissions only. Cheap enough to poll while the settings are open.
  func refreshPermissions() {
    accessibility = DesktopControlReadiness.hasAccessibility
    screenRecording = DesktopControlReadiness.hasScreenRecording
  }

  func refresh() async {
    installed = DesktopControlReadiness.isInstalled
    refreshPermissions()
    executable = AgentDesktopLocator.executablePath()
    guard installed else {
      version = nil
      return
    }
    let status = await runner.status()
    version = status.version
  }

  func install() async {
    guard let brew = brewPath else {
      message =
        "Homebrew is not installed. Run `\(AgentDesktopLocator.installCommand)` in Terminal once Homebrew is set up, or install from github.com/vercel-labs/agent-desktop."
      return
    }
    busy = "Installing agent-desktop with Homebrew…"
    message = nil
    let failure = await Self.run(
      executable: brew, arguments: ["install", "agent-desktop"], timeout: .seconds(600))
    busy = nil
    if let failure {
      message = "Homebrew could not install agent-desktop: \(failure)"
    } else {
      message = "Installed. Now grant Otto access to your apps."
    }
    await refresh()
  }

  /// Asks macOS to list this exact Otto build under Accessibility, then opens that pane.
  /// agent-desktop runs as Otto's child, so this is the grant it uses too.
  func grantAccess() async {
    // The value of kAXTrustedCheckOptionPrompt; the global is not concurrency-safe in Swift 6.
    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
    if AXIsProcessTrustedWithOptions(options) {
      message = "Access is already granted."
    } else {
      Self.openPrivacyPane("Privacy_Accessibility")
      message = Self.enableHint(pane: "Accessibility")
    }
    await refresh()
  }

  func requestScreenRecording() async {
    if !CGRequestScreenCaptureAccess() {
      Self.openPrivacyPane("Privacy_ScreenCapture")
      message =
        Self.enableHint(pane: "Screen Recording")
        + " macOS applies Screen Recording only after Otto relaunches."
    }
    await refresh()
  }

  /// Removes Otto's stale grants (made for an older build) so macOS can register this one.
  func resetPermissions() async {
    guard let bundleID = DesktopControlReadiness.bundleIdentifier else { return }
    busy = "Resetting Otto's permissions…"
    message = nil
    var failures: [String] = []
    for service in ["Accessibility", "ScreenCapture"] {
      if let failure = await Self.run(
        executable: "/usr/bin/tccutil", arguments: ["reset", service, bundleID],
        timeout: .seconds(20))
      {
        failures.append(failure)
      }
    }
    busy = nil
    if failures.isEmpty {
      await grantAccess()
      message =
        "Removed the old entries. " + Self.enableHint(pane: "Accessibility")
    } else {
      message =
        "Could not reset: \(failures.joined(separator: "; ")). In System Settings, select Otto, click −, then add it again."
      Self.openPrivacyPane("Privacy_Accessibility")
    }
  }

  func relaunch() {
    do { try OttoRelaunch.now() } catch {
      message = "Could not relaunch Otto: \(error.localizedDescription). Quit and reopen it."
    }
  }

  /// Names the exact app to switch on, since several Otto builds can be listed.
  static func enableHint(pane: String) -> String {
    let id = DesktopControlReadiness.bundleIdentifier.map { ", \($0)" } ?? ""
    return
      "In System Settings › Privacy & Security › \(pane), switch on “\(DesktopControlReadiness.appName)” "
      + "(\(DesktopControlReadiness.appPath)\(id)). If it is already on but Otto still shows it as "
      + "missing, the grant belongs to an older build: click Reset permission."
  }

  private static func openPrivacyPane(_ anchor: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
      NSWorkspace.shared.open(url)
    }
  }

  /// Runs a setup command and returns why it failed, or nil when it succeeded.
  private static func run(executable: String, arguments: [String], timeout: Duration) async
    -> String?
  {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.environment = [
      "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
      "HOME": NSHomeDirectory(), "HOMEBREW_NO_AUTO_UPDATE": "1", "NONINTERACTIVE": "1",
    ]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    let errors = Pipe()
    process.standardError = errors
    do { try process.run() } catch { return error.localizedDescription }
    let watchdog = Task {
      try? await Task.sleep(for: timeout)
      if !Task.isCancelled, process.isRunning { process.terminate() }
    }
    let stderr = await Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }.value
    while process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
    watchdog.cancel()
    guard process.terminationStatus == 0 else {
      let text = String(decoding: stderr, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return text.isEmpty ? "exit status \(process.terminationStatus)" : String(text.suffix(300))
    }
    return nil
  }
}

struct DesktopControlSettingsView: View {
  @StateObject private var model = DesktopControlSetupModel()

  var body: some View {
    Form {
      Section {
        HStack(alignment: .top, spacing: 14) {
          Image(systemName: "macwindow.on.rectangle")
            .font(.system(size: 34, weight: .light))
            .foregroundStyle(.secondary)
            .frame(width: 64)
          VStack(alignment: .leading, spacing: 3) {
            Text("Let bots use your Mac's apps").font(.headline)
            Text(
              "Bots read an app's buttons and fields through macOS accessibility and act on them in the background: Mail, Notes, Finder, Slack, System Settings, the menu bar. No screenshots, no stolen cursor. Anything that needs a real click, real keystrokes or a picture of your screen shows you an Allow / Deny card first."
            )
            .font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
        }
        .padding(.vertical, 4)
      }

      Section("Setup") {
        statusRow(
          title: "agent-desktop command",
          detail: model.installed
            ? "Installed" + (model.version.map { " · \($0)" } ?? "")
            : "Not installed",
          ok: model.installed
        ) {
          if !model.installed {
            Button("Install") { Task { await model.install() } }
          }
        }
        statusRow(
          title: "Accessibility",
          detail: model.accessibility
            ? "Otto can see and operate your apps"
            : "Otto needs permission to see and operate your apps",
          ok: model.accessibility
        ) {
          if !model.accessibility {
            Button("Grant access") { Task { await model.grantAccess() } }
            Button("Reset permission") { Task { await model.resetPermissions() } }
          }
        }
        statusRow(
          title: "Screen Recording",
          detail: model.screenRecording
            ? "Bots may take screenshots when you allow one"
            : "Only needed for screenshots. Switched it on already? macOS applies it after Otto relaunches.",
          ok: model.screenRecording
        ) {
          if !model.screenRecording {
            Button("Allow") { Task { await model.requestScreenRecording() } }
            Button("Relaunch Otto") { model.relaunch() }
          }
        }
        if !model.accessibility || !model.screenRecording {
          LabeledContent("App to switch on") {
            Text("\(DesktopControlReadiness.appName) · \(DesktopControlReadiness.appPath)")
              .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
          }
        }
        HStack {
          Button("Check again") { Task { await model.refresh() } }
          if let busy = model.busy {
            ProgressView().controlSize(.small)
            Text(busy).font(.callout).foregroundStyle(.secondary)
          }
          Spacer()
        }
        if let message = model.message {
          Text(message).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        }
        if !model.installed, model.brewPath == nil {
          LabeledContent("Install by hand") {
            Text(AgentDesktopLocator.installCommand)
              .font(.system(.body, design: .monospaced))
              .textSelection(.enabled)
          }
        }
      }
      .disabled(model.busy != nil)

      Section("How it works") {
        Text(
          "Ask a bot in plain words: “Archive every recruiter thread in Mail from this week” or “Turn my Monday note into a checklist”. It reads the app, acts on named elements, and reads again to check. The app stays where it is and your cursor stays yours."
        )
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        Text(
          "Snapshots of your apps can contain private content. They stay on this Mac, under Otto's own folder in Application Support, and never in a synced workspace."
        )
        .font(.callout).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        if let executable = model.executable {
          LabeledContent("Command") {
            Text(executable).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
          }
        }
      }
    }
    .formStyle(.grouped)
    .task {
      await model.refresh()
      // System Settings can sit beside Otto, so keep watching while this view is open.
      while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(2))
        model.refreshPermissions()
      }
    }
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
    ) { _ in Task { await model.refresh() } }
  }

  @ViewBuilder
  private func statusRow<Action: View>(
    title: String, detail: String, ok: Bool, @ViewBuilder action: () -> Action
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Image(systemName: ok ? "checkmark.circle.fill" : "circle")
        .foregroundStyle(ok ? .green : .secondary)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
        Text(detail).font(.callout).foregroundStyle(.secondary)
      }
      Spacer()
      action()
    }
  }
}
