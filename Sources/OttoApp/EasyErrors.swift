import Network
import SwiftUI

/// Turns raw failure text ("exit 1", "No space left on device") into plain words: what happened,
/// why, what would help, and one button. Returns nil for text that is not a failure, so ordinary
/// notices are left exactly as they were.
struct EasyError: Equatable {
  enum Action { case retry, fixIt }

  let title: String
  let why: String
  let help: String
  let action: Action

  var buttonTitle: String { action == .retry ? "Retry" : "Fix it" }

  private static let failureHints = [
    "fail", "error", "exit ", "exit code", "denied", "timed out", "timeout", "no space",
    "not found", "no such file", "unauthorized", "refused", "cannot", "could not", "couldn't",
    "not permitted", "rate limit", "can't reach",
  ]

  static func explain(_ raw: String) -> EasyError? {
    let text = raw.lowercased()
    guard failureHints.contains(where: { text.contains($0) }) else { return nil }

    func has(_ words: String...) -> Bool { words.contains { text.contains($0) } }

    if has("no space left", "enospc", "disk full") {
      return EasyError(
        title: "Couldn't finish", why: "Your disk is full.",
        help: "Free up some space, then try again.", action: .fixIt)
    }
    if has("codesign", "code signing") {
      return EasyError(
        title: "Couldn't build the app", why: "macOS couldn't sign it this time.",
        help: "Try again. If it keeps failing, free up disk space.", action: .retry)
    }
    if has(
      "unauthorized", "401", "403", "token expired", "not logged in", "authentication",
      "invalid api key", "sign in")
    {
      return EasyError(
        title: "Couldn't sign in", why: "Your login expired or is missing.",
        help: "Sign in again, then retry.", action: .fixIt)
    }
    if has("rate limit", "429", "overloaded", "too many requests") {
      return EasyError(
        title: "Too busy right now", why: "The service is limiting requests.",
        help: "Wait a minute, then try again.", action: .retry)
    }
    if has("timed out", "timeout") {
      return EasyError(
        title: "Took too long", why: "The step didn't answer in time.",
        help: "Try again.", action: .retry)
    }
    if has(
      "offline", "network", "could not connect", "connection refused", "unreachable",
      "dns", "enotfound", "can't reach")
    {
      return EasyError(
        title: "No connection", why: "Otto couldn't reach the internet or the service.",
        help: "Check your connection. Otto retries by itself once it's back.", action: .retry)
    }
    if has("permission denied", "operation not permitted", "eacces", "not permitted") {
      return EasyError(
        title: "Not allowed", why: "Your Mac blocked this action.",
        help: "Give Otto access to the file or folder, then try again.", action: .fixIt)
    }
    if has("no such file", "not found", "enoent") {
      return EasyError(
        title: "Couldn't find a file", why: "A file or folder was moved or deleted.",
        help: "Point Otto to the right file, then try again.", action: .fixIt)
    }
    return EasyError(
      title: "Something went wrong", why: "A step didn't finish.",
      help: "Try again. If it keeps failing, tap Show details.", action: .retry)
  }
}

/// The plain-words error: title, why, what helps, one button, and the original text one tap away.
struct EasyErrorCard: View {
  let error: EasyError
  let raw: String
  let scale: CGFloat
  let palette: OttoPalette
  let canAct: Bool
  let onAction: () -> Void

  @State private var showDetails = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6 * scale) {
      HStack(spacing: 7 * scale) {
        Image(systemName: "exclamationmark.circle.fill")
          .foregroundStyle(palette.red)
        Text(error.title)
          .font(.ottoDisplay(max(9, 12 * scale)).weight(.semibold))
          .foregroundStyle(palette.paper)
      }
      Text("Why: \(error.why)")
        .font(.ottoDisplay(max(8.5, 11 * scale)))
        .foregroundStyle(palette.muted)
      Text("What helps: \(error.help)")
        .font(.ottoDisplay(max(8.5, 11 * scale)))
        .foregroundStyle(palette.muted)
      HStack(spacing: 10 * scale) {
        Button(error.buttonTitle, action: onAction)
          .buttonStyle(.bordered)
          .disabled(!canAct)
        Button(showDetails ? "Hide details" : "Show details") {
          showDetails.toggle()
        }
        .buttonStyle(.plain)
        .font(.ottoDisplay(max(8, 10 * scale)))
        .foregroundStyle(palette.muted)
      }
      if showDetails {
        Text(raw)
          .font(.ottoMono(max(6.5, 8 * scale)))
          .foregroundStyle(palette.muted)
          .textSelection(.enabled)
      }
    }
    .padding(10 * scale)
    .frame(maxWidth: min(760, 700 * scale), alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 8 * scale, style: .continuous)
        .stroke(palette.red.opacity(0.45), lineWidth: 1)
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(error.title). Why: \(error.why) What helps: \(error.help)")
  }
}

/// Watches the Mac's internet connection so a lost connection is shown right away instead of
/// leaving the chat "thinking". Starts as online and flips as soon as macOS reports no route.
@MainActor
final class OnlineWatcher: ObservableObject {
  @Published private(set) var isOnline = true
  private let monitor = NWPathMonitor()

  init() {
    monitor.pathUpdateHandler = { [weak self] path in
      let online = path.status == .satisfied
      Task { @MainActor in self?.isOnline = online }
    }
    monitor.start(queue: DispatchQueue(label: "otto.online-watcher"))
  }

  deinit { monitor.cancel() }
}
