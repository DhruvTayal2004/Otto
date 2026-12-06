import OttoModels
import OttoRuntime
import OttoServices
import SwiftUI

/// Turns a one-off session into a saved bot. Otto drafts the name, job and instructions from the
/// conversation; the harness, account, model, effort, permissions, strategy and folder are the
/// session's own and are shown, not edited, so the bot launches exactly like the session did.
struct SessionToBotSheet: View {
  @Environment(\.ottoPalette) private var palette
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var services: ApplicationServices
  let sessionID: UUID
  let sessionName: String
  let converted: (AgentProfile) -> Void

  @State private var draft: SessionBotDraft?
  @State private var name = ""
  @State private var jobTitle = ""
  @State private var instructions = ""
  @State private var closeOriginal = false
  @State private var showingHistory = false
  @State private var saving = false
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      header
      if let draft {
        ScrollView {
          VStack(alignment: .leading, spacing: 16) {
            field("NAME", text: $name, prompt: draft.sessionName)
            field("RESPONSIBILITY", text: $jobTitle, prompt: "What this bot is responsible for")
            instructionsEditor
            keptSettings(draft)
            history(draft)
            closeToggle
          }
          .padding(.horizontal, 28)
          .padding(.top, 20)
        }
      } else if errorMessage == nil {
        ProgressView("Reading the conversation…")
          .font(.ottoDisplay(12))
          .foregroundStyle(palette.muted)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        Spacer(minLength: 0)
      }
      footer
    }
    .frame(width: 540, height: 720)
    .background(palette.surface)
    .task { await loadDraft() }
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("TURN INTO BOT")
        .font(.ottoMono(8, weight: .black))
        .tracking(2)
        .foregroundStyle(palette.signal)
      Text("Keep \(sessionName) as a saved bot.")
        .font(.ottoDisplay(20).weight(.semibold))
        .foregroundStyle(palette.paper)
        .fixedSize(horizontal: false, vertical: true)
      Text(
        "Otto drafted its job from the conversation. It keeps the session's setup and a summary "
          + "of what it was doing, and opens in Bots."
      )
      .font(.ottoDisplay(12))
      .foregroundStyle(palette.muted)
      .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.horizontal, 28)
    .padding(.top, 24)
  }

  private var instructionsEditor: some View {
    VStack(alignment: .leading, spacing: 7) {
      label("HOW THEY WORK")
      TextEditor(text: $instructions)
        .font(.ottoMono(10.5))
        .scrollContentBackground(.hidden)
        .foregroundStyle(palette.paper)
        .padding(8)
        .frame(minHeight: 150)
        .background(palette.ink.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.paper.opacity(0.1)))
        .accessibilityLabel("Bot instructions")
    }
  }

  private func keptSettings(_ draft: SessionBotDraft) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      label("KEPT FROM THE SESSION")
      VStack(alignment: .leading, spacing: 5) {
        settingRow("Harness", draft.provider == .openAI ? "Otto Harness" : draft.provider.rawValue)
        settingRow("Account", accountName(draft.accountID))
        settingRow("Model", [draft.model, draft.effort].compactMap { $0 }.joined(separator: " · "))
        settingRow("Permissions", permissionLabel(draft.permissionMode))
        settingRow("Strategy", strategyLabel(draft.executionStrategy))
        settingRow("Folder", abbreviatedPath(draft.workingDirectory))
      }
      .padding(12)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
  }

  private func history(_ draft: SessionBotDraft) -> some View {
    VStack(alignment: .leading, spacing: 7) {
      Button {
        withAnimation(OttoMotion.moderate.enter) { showingHistory.toggle() }
      } label: {
        HStack(spacing: 6) {
          label("WHAT IT REMEMBERS")
          Image(systemName: showingHistory ? "chevron.down" : "chevron.right")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(palette.muted)
        }
      }
      .buttonStyle(.plain)
      .accessibilityLabel(showingHistory ? "Hide session summary" : "Show session summary")
      Text(
        "A summary of the session is saved to the bot's notes, so its chat picks up where the "
          + "session left off."
      )
      .font(.ottoDisplay(11.5))
      .foregroundStyle(palette.muted)
      .fixedSize(horizontal: false, vertical: true)
      if showingHistory {
        ScrollView {
          Text(draft.historySummary)
            .font(.ottoMono(9.5))
            .foregroundStyle(palette.paper.opacity(0.85))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
        }
        .frame(height: 140)
        .background(palette.ink.opacity(0.7), in: RoundedRectangle(cornerRadius: 8))
      }
    }
  }

  private var closeToggle: some View {
    Toggle(isOn: $closeOriginal) {
      VStack(alignment: .leading, spacing: 2) {
        Text("Close the original session")
          .font(.ottoDisplay(13).weight(.medium))
          .foregroundStyle(palette.paper)
        Text("Off keeps \(sessionName) in Sessions as it is.")
          .font(.ottoDisplay(11.5))
          .foregroundStyle(palette.muted)
      }
    }
    .toggleStyle(.checkbox)
    .padding(.bottom, 8)
    .accessibilityIdentifier("sessionToBot.closeOriginal")
  }

  private var footer: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let errorMessage {
        Text(errorMessage).font(.ottoMono(8)).foregroundStyle(palette.red)
      }
      HStack(spacing: 10) {
        Spacer(minLength: 8)
        Button("Cancel") { dismiss() }
          .buttonStyle(.plain)
          .font(.ottoDisplay(12.5).weight(.medium))
          .foregroundStyle(palette.muted)
        Button(action: save) {
          Text(saving ? "Saving…" : "Turn into bot")
            .font(.ottoDisplay(12.5).weight(.semibold))
            .foregroundStyle(canSave ? palette.onSignal : palette.paper)
            .padding(.horizontal, 16)
            .frame(height: 32)
            .background(
              canSave ? palette.signal : palette.raised,
              in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .opacity(canSave ? 1 : 0.6)
        }
        .buttonStyle(.plain)
        .disabled(!canSave)
        .keyboardShortcut(.defaultAction)
      }
    }
    .padding(.horizontal, 28)
    .padding(.top, 18)
    .padding(.bottom, 22)
  }

  private var canSave: Bool {
    draft != nil && !saving
      && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !jobTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private func loadDraft() async {
    do {
      let loaded = try await services.sessionBotDraft(sessionID: sessionID)
      name = loaded.name
      jobTitle = loaded.jobTitle
      instructions = loaded.instructions
      draft = loaded
    } catch {
      errorMessage = error.localizedDescription
    }
  }

  private func save() {
    guard let draft else { return }
    saving = true
    errorMessage = nil
    Task {
      await convert(draft)
    }
  }

  private func convert(_ draft: SessionBotDraft) async {
    do {
      let profile = try await services.convertSessionToBot(
        SessionBotConversionRequest(
          sessionID: draft.sessionID,
          name: name,
          jobTitle: jobTitle,
          instructions: instructions,
          historySummary: draft.historySummary,
          closeOriginal: closeOriginal
        ))
      converted(profile)
      dismiss()
    } catch {
      errorMessage = error.localizedDescription
      saving = false
    }
  }

  private func field(_ title: String, text: Binding<String>, prompt: String) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      label(title)
      TextField("", text: text, prompt: Text(prompt).foregroundStyle(palette.muted.opacity(0.8)))
        .textFieldStyle(.plain)
        .font(.ottoDisplay(13))
        .foregroundStyle(palette.paper)
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
          RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(palette.paper.opacity(0.1))
        )
        .accessibilityLabel(title.capitalized)
    }
  }

  private func label(_ text: String) -> some View {
    Text(text)
      .font(.ottoMono(7, weight: .black))
      .tracking(1.4)
      .foregroundStyle(palette.muted)
  }

  private func settingRow(_ title: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(title)
        .font(.ottoDisplay(11.5))
        .foregroundStyle(palette.muted)
        .frame(width: 84, alignment: .leading)
      Text(value.isEmpty ? "Default" : value)
        .font(.ottoMono(10))
        .foregroundStyle(palette.paper)
        .lineLimit(1)
        .truncationMode(.middle)
    }
  }

  private func accountName(_ id: UUID?) -> String {
    guard let id, let account = services.providerAccounts.account(id: id) else {
      return "Workspace default"
    }
    return account.name
  }

  private func permissionLabel(_ raw: String) -> String {
    switch AgentPermissionMode(rawValue: raw) {
    case .readOnly: "Read only"
    case .workspaceWrite: "Workspace write"
    case .unrestricted: "Unrestricted"
    case nil: raw
    }
  }

  private func strategyLabel(_ strategy: AgentExecutionStrategy) -> String {
    switch strategy {
    case .direct: "Direct"
    case .delegated: "Delegated to subagents"
    case .scriptedWorkflow: "Scripted workflow"
    }
  }

  private func abbreviatedPath(_ path: String) -> String {
    (path as NSString).abbreviatingWithTildeInPath
  }
}
