import OttoApplicationTools
import OttoModels
import OttoRuntime
import OttoServices
import SwiftUI

/// Full-canvas "New agent" creator inspired by OpenBot's mascot studio + bottom suggestions strip.
struct NewAgentCanvasView: View {
  @Environment(\.ottoPalette) private var palette
  @ObservedObject var services: ApplicationServices
  @ObservedObject private var catalogStore = ProviderModelCatalogStore.shared

  var onCancel: (() -> Void)?
  let onCreated: (AgentProfile) -> Void

  @State private var name = ""
  @State private var purpose = ""
  @State private var colorHex: String = "#7C5CFF"
  @State private var accessory: BotFamily.Accessory = .none
  @State private var provider: AgentProvider = Self.initialProvider()
  @State private var accountID: UUID?
  @State private var model = ""
  @State private var effort = "medium"
  @State private var isCEO = false
  @State private var selectedSectionID: UUID?
  @State private var selectedSuggestionID: String?
  @State private var availability: [AgentProviderInfo] = []
  @State private var saving = false
  @State private var errorMessage: String?

  private static let colorRow1: [String] = [
    "#7C5CFF", "#E5484D", "#F76B15", "#F5A623", "#46A758", "#30A46C", "#12A594", "#0090FF",
    "#3E63DD",
  ]
  private static let colorRow2: [String] = [
    "#3451B2", "#5B5BD6", "#8E4EC6", "#D6409F", "#E93D82", "#AD6A66", "#8D6E63", "#C2A878",
    "#8B8D98",
  ]

  struct AgentSuggestion: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let prompt: String
    let colorHex: String
    let accessory: BotFamily.Accessory
    var suggestsCEO: Bool = false
  }

  private static let suggestions: [AgentSuggestion] = [
    AgentSuggestion(
      id: "ceo-chief",
      title: "Chief",
      subtitle: "CEO of your agents — delegates goals, reviews work, and hires specialists.",
      prompt:
        "Act as the CEO of my agents. Break goals into clear tasks, delegate to the right specialist, review their work objectively using up-to-date information, and hire or organize new bots when needed.",
      colorHex: "#F5A623",
      accessory: .antenna,
      suggestsCEO: true
    ),
    AgentSuggestion(
      id: "inbox-triage",
      title: "Inbox Triage",
      subtitle: "Summarizes urgent threads and drafts replies ready to send.",
      prompt:
        "Keep on top of my inbox and calendar, draft clear replies in my voice, and flag follow-ups before they slip.",
      colorHex: "#D6409F",
      accessory: .headset
    ),
    AgentSuggestion(
      id: "deep-research",
      title: "Deep Research",
      subtitle: "Compares options and delivers briefs backed by sources.",
      prompt:
        "Research questions deeply, compare options side by side, and deliver concise summaries backed by sources.",
      colorHex: "#0090FF",
      accessory: .glasses
    ),
    AgentSuggestion(
      id: "daily-planner",
      title: "Daily Planner",
      subtitle: "Turns rough notes and loose ends into a clear action list.",
      prompt:
        "Turn scattered notes, errands, and loose ends into a clean daily plan with realistic next steps.",
      colorHex: "#F5A623",
      accessory: .antenna
    ),
    AgentSuggestion(
      id: "code-partner",
      title: "Code Partner",
      subtitle: "Ships features, traces bugs, and explains changes clearly.",
      prompt:
        "Help build features, debug tricky issues, review pull requests, and explain changes in plain language.",
      colorHex: "#3E63DD",
      accessory: .hardHat
    ),
    AgentSuggestion(
      id: "sales-scout",
      title: "Sales Scout",
      subtitle: "Researches accounts, spots signals, and drafts outreach.",
      prompt:
        "Research target accounts, surface timely buying signals, and draft concise personalized outreach.",
      colorHex: "#30A46C",
      accessory: .glasses
    ),
    AgentSuggestion(
      id: "writing-editor",
      title: "Writing Editor",
      subtitle: "Drafts, tightens, and sharpens posts in your voice.",
      prompt:
        "Draft posts, memos, and emails in my voice, tightening structure and cutting fluff without losing clarity.",
      colorHex: "#8E4EC6",
      accessory: .beret
    ),
  ]

  init(
    services: ApplicationServices,
    onCancel: (() -> Void)? = nil,
    onCreated: @escaping (AgentProfile) -> Void
  ) {
    self.services = services
    self.onCancel = onCancel
    self.onCreated = onCreated
  }

  var body: some View {
    VStack(spacing: 0) {
      headerBar
      Divider().overlay(palette.paper.opacity(0.06))

      ScrollView {
        VStack(spacing: 0) {
          mascotStudio
            .padding(.top, 30)

          formFields
            .frame(maxWidth: 440)
            .padding(.top, 22)

          if let errorMessage {
            Text(errorMessage)
              .font(.ottoDisplay(12))
              .foregroundStyle(palette.red)
              .padding(.top, 10)
          }

          Button {
            createAgent()
          } label: {
            Text(saving ? "Creating…" : "Create agent")
              .font(.ottoDisplay(14).weight(.semibold))
              .foregroundStyle(Color(red: 0.08, green: 0.085, blue: 0.095))
              .padding(.horizontal, 24)
              .frame(height: 38)
              .background(Color.white.opacity(0.95), in: RoundedRectangle(cornerRadius: 9))
          }
          .buttonStyle(.plain)
          .disabled(saving)
          .keyboardShortcut(.defaultAction)
          .padding(.top, 20)
          .accessibilityIdentifier("new-agent.create")

          suggestionsStrip
            .padding(.top, 42)
            .padding(.bottom, 28)
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity)
      }
      .scrollIndicators(.hidden)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color(red: 0.09, green: 0.094, blue: 0.102).opacity(0.92))
    .foregroundStyle(.white)
    .preferredColorScheme(.dark)
    .task(id: catalogStore.request(for: provider, accountID: effectiveAccountID)) {
      await catalogStore.load(provider, accountID: effectiveAccountID, force: true)?.value
    }
    .task {
      availability = (try? await services.providerAvailability()) ?? []
      if availability.first(where: { $0.provider == provider })?.installed != true,
        let firstReady = hireableProviders.first(where: { p in
          availability.first(where: { $0.provider == p })?.installed == true
        })
      {
        provider = firstReady
      }
      alignSelections(for: provider)
      // Pre-warm catalogs for all installed providers in parallel so switching providers
      // surfaces models immediately without waiting.
      let installed = hireableProviders.filter { p in
        p == provider || availability.first(where: { $0.provider == p })?.installed == true
      }
      for p in installed {
        catalogStore.load(p, accountID: effectiveAccountID)
      }
    }
  }

  // MARK: - Header

  private var headerBar: some View {
    HStack(spacing: 10) {
      OttoFace(
        size: 20,
        bodyColor: Color(hex: colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0),
        showsSparks: false,
        accessory: accessory
      )
      Text(displayHeaderTitle)
        .font(.ottoDisplay(13.5).weight(.semibold))
        .foregroundStyle(Color.white.opacity(0.92))
      Spacer()
      if let onCancel {
        Button {
          onCancel()
        } label: {
          Image(systemName: "xmark")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.55))
            .frame(width: 26, height: 26)
            .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .help("Close")
      }
    }
    .padding(.horizontal, 18)
    .frame(height: 44)
  }

  private var displayHeaderTitle: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "New agent" : trimmed
  }

  // MARK: - Mascot Studio

  private var mascotStudio: some View {
    let activeColor = Color(hex: colorHex) ?? Color(red: 0.49, green: 0.36, blue: 1.0)
    return VStack(spacing: 18) {
      OttoFace(
        size: 72,
        bodyColor: activeColor,
        showsSparks: false,
        accessory: accessory
      )
      .shadow(color: activeColor.opacity(0.32), radius: 18, y: 6)

      VStack(spacing: 9) {
        colorSwatchRow(Self.colorRow1)
        colorSwatchRow(Self.colorRow2)
      }

      HStack(spacing: 8) {
        ForEach(BotFamily.Accessory.allCases) { item in
          let selected = accessory == item
          Button {
            accessory = item
          } label: {
            OttoFace(
              size: 28,
              bodyColor: activeColor,
              showsSparks: false,
              accessory: item
            )
            .frame(width: 40, height: 40)
            .background(
              selected ? Color.white.opacity(0.11) : Color.white.opacity(0.035),
              in: RoundedRectangle(cornerRadius: 10)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                  selected ? Color(red: 0.34, green: 0.62, blue: 1.0) : Color.white.opacity(0.08),
                  lineWidth: selected ? 1.5 : 1)
            )
          }
          .buttonStyle(.plain)
          .help(item.name)
          .accessibilityLabel(item.name)
        }
      }
    }
  }

  private func colorSwatchRow(_ hexes: [String]) -> some View {
    HStack(spacing: 10) {
      ForEach(hexes, id: \.self) { hex in
        let selected = colorHex.caseInsensitiveCompare(hex) == .orderedSame
        Button {
          colorHex = hex
        } label: {
          Circle()
            .fill(Color(hex: hex) ?? .accentColor)
            .frame(width: 19, height: 19)
            .padding(3)
            .overlay(
              Circle()
                .strokeBorder(selected ? Color.white.opacity(0.92) : Color.clear, lineWidth: 1.75)
            )
        }
        .buttonStyle(.plain)
      }
    }
  }

  // MARK: - Form Fields

  private var formFields: some View {
    VStack(alignment: .leading, spacing: 14) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 2) {
          Text("Name")
            .font(.ottoDisplay(12.5).weight(.medium))
            .foregroundStyle(Color.white.opacity(0.86))
          Text("*")
            .font(.ottoDisplay(12.5).weight(.semibold))
            .foregroundStyle(Color(red: 0.95, green: 0.36, blue: 0.34))
        }
        TextField(
          "",
          text: $name,
          prompt: Text("New agent").foregroundStyle(Color.white.opacity(0.36))
        )
        .textFieldStyle(.plain)
        .font(.ottoDisplay(14))
        .padding(.horizontal, 13)
        .frame(height: 38)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
          RoundedRectangle(cornerRadius: 9)
            .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .accessibilityIdentifier("new-agent.name")
      }

      VStack(alignment: .leading, spacing: 6) {
        Text("What’s their job?")
          .font(.ottoDisplay(12.5).weight(.medium))
          .foregroundStyle(Color.white.opacity(0.86))

        ZStack(alignment: .topLeading) {
          if purpose.isEmpty {
            Text("Describe what this agent owns, how they work, or what to watch for.")
              .font(.ottoDisplay(13.5))
              .foregroundStyle(Color.white.opacity(0.36))
              .padding(.horizontal, 13)
              .padding(.vertical, 10)
              .allowsHitTesting(false)
          }
          TextEditor(text: $purpose)
            .font(.ottoDisplay(13.5))
            .scrollContentBackground(.hidden)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(height: 68)
        }
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
          RoundedRectangle(cornerRadius: 9)
            .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .accessibilityIdentifier("new-agent.purpose")
      }

      modelRow
      orgOptionsRow
    }
  }

  private var modelRow: some View {
    HStack(spacing: 10) {
      Menu {
        ForEach(hireableProviders, id: \.self) { option in
          Button {
            provider = option
            model = ""
            alignSelections(for: option)
            catalogStore.load(option, accountID: effectiveAccountID)
          } label: {
            if option == provider {
              Label(Self.providerDisplayName(option), systemImage: "checkmark")
            } else {
              Text(Self.providerDisplayName(option))
            }
          }
        }
      } label: {
        HStack(spacing: 7) {
          AgentProviderLogo(provider: provider, size: 15, color: .white)
          Text(Self.providerDisplayName(provider))
            .font(.ottoDisplay(13).weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(1)
          Spacer(minLength: 4)
          Image(systemName: "chevron.down")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.5))
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
          RoundedRectangle(cornerRadius: 9)
            .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .contentShape(Rectangle())
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .frame(width: 152)

      Menu {
        Button {
          model = ""
          alignSelections(for: provider)
        } label: {
          if model.isEmpty {
            Label("Default (recommended)", systemImage: "checkmark")
          } else {
            Text("Default (recommended)")
          }
        }
        if !availableModels.isEmpty {
          Divider()
          ForEach(availableModels, id: \.id) { option in
            Button {
              model = option.id
              alignSelections(for: provider)
            } label: {
              if model == option.id {
                Label(option.displayName, systemImage: "checkmark")
              } else {
                Text(option.displayName)
              }
            }
          }
        }
        if !availableEfforts.isEmpty {
          Divider()
          Section("Reasoning effort") {
            ForEach(availableEfforts, id: \.self) { level in
              Button {
                effort = level
              } label: {
                if effort == level {
                  Label(level.capitalized, systemImage: "checkmark")
                } else {
                  Text(level.capitalized)
                }
              }
            }
          }
        }
        if ProviderModelCatalogStore.isDiscovered(provider) {
          Divider()
          Button("Refresh models") {
            catalogStore.load(provider, accountID: effectiveAccountID, force: true)
          }
        }
      } label: {
        HStack(spacing: 7) {
          if isLoadingModels {
            ProgressView().controlSize(.mini)
          }
          Text(selectedModelDisplayName)
            .font(.ottoDisplay(13).weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(1)
          if !effort.isEmpty {
            Text("· \(effort.capitalized)")
              .font(.ottoDisplay(12.5))
              .foregroundStyle(Color.white.opacity(0.55))
              .lineLimit(1)
          }
          Spacer(minLength: 4)
          Image(systemName: "chevron.down")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.5))
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
          RoundedRectangle(cornerRadius: 9)
            .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .contentShape(Rectangle())
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .frame(maxWidth: .infinity)
    }
  }

  private var orgOptionsRow: some View {
    HStack(spacing: 12) {
      Menu {
        Button("Unfiled") { selectedSectionID = nil }
        if !services.sidebarSections.sections.isEmpty {
          Divider()
          ForEach(services.sidebarSections.sections) { section in
            Button(section.name) { selectedSectionID = section.id }
          }
        }
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "folder")
            .font(.system(size: 11))
            .foregroundStyle(Color.white.opacity(0.55))
          Text(
            selectedSectionID.flatMap { services.sidebarSections.section(id: $0)?.name }
              ?? "Unfiled"
          )
          .font(.ottoDisplay(12.5))
          .foregroundStyle(Color.white.opacity(0.85))
          Image(systemName: "chevron.up.chevron.down")
            .font(.system(size: 9))
            .foregroundStyle(Color.white.opacity(0.45))
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
          RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .disabled(isCEO)
      .opacity(isCEO ? 0.45 : 1)

      Spacer(minLength: 8)

      Toggle(isOn: $isCEO) {
        Text("Pin as CEO")
          .font(.ottoDisplay(12.5))
          .foregroundStyle(Color.white.opacity(0.85))
      }
      .toggleStyle(.checkbox)
    }
  }

  private var isLoadingModels: Bool {
    ProviderModelCatalogStore.isDiscovered(provider)
      && catalogStore.catalog(for: provider, accountID: effectiveAccountID) == nil
  }

  // MARK: - Suggestions Strip

  private var suggestionsStrip: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Suggestions")
        .font(.ottoDisplay(12.5).weight(.medium))
        .foregroundStyle(Color.white.opacity(0.55))

      ScrollView(.horizontal) {
        HStack(spacing: 12) {
          ForEach(Self.suggestions) { item in
            suggestionCard(item)
          }
        }
        .padding(.vertical, 2)
      }
      .scrollIndicators(.hidden)
    }
    .frame(maxWidth: 780)
  }

  private func suggestionCard(_ item: AgentSuggestion) -> some View {
    let selected = selectedSuggestionID == item.id
    let tint = Color(hex: item.colorHex) ?? .accentColor
    return Button {
      selectedSuggestionID = item.id
      name = item.title
      purpose = item.prompt
      colorHex = item.colorHex
      accessory = item.accessory
      if item.suggestsCEO {
        let hasCEO = services.agentProfiles.activeProfiles.contains { services.isCEO($0.id) }
        isCEO = !hasCEO
      } else {
        isCEO = false
      }
    } label: {
      HStack(alignment: .center, spacing: 12) {
        OttoFace(size: 32, bodyColor: tint, showsSparks: false, accessory: item.accessory)
          .frame(width: 42, height: 42)
          .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 11))

        VStack(alignment: .leading, spacing: 3) {
          Text(item.title)
            .font(.ottoDisplay(13.5).weight(.semibold))
            .foregroundStyle(.white)
          Text(item.subtitle)
            .font(.ottoDisplay(12))
            .foregroundStyle(Color.white.opacity(0.55))
            .lineLimit(2)
            .multilineTextAlignment(.leading)
        }
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
      .frame(width: 244, alignment: .leading)
      .background(
        selected ? Color.white.opacity(0.08) : Color.white.opacity(0.035),
        in: RoundedRectangle(cornerRadius: 13)
      )
      .overlay(
        RoundedRectangle(cornerRadius: 13)
          .strokeBorder(
            selected ? tint.opacity(0.75) : Color.white.opacity(0.08),
            lineWidth: 1)
      )
    }
    .buttonStyle(.plain)
  }

  // MARK: - Model & Creation Helpers

  private var effectiveAccountID: UUID? {
    accountID ?? services.providerAccounts.defaultAccountID
  }

  private var hireableProviders: [AgentProvider] {
    [.codex, .claudeCode, .pi, .antigravity, .cursor, .openCode, .grok, .kimi, .hermes, .openAI]
  }

  private var availableModels: [AgentModel] {
    catalogStore.catalog(for: provider, accountID: effectiveAccountID)
      ?? (ProviderModelCatalogStore.isDiscovered(provider)
        ? [] : AgentModelCatalog.options(for: provider))
  }

  private var availableEfforts: [String] {
    AgentModelCatalog.effortLevels(for: provider, modelID: model)
  }

  private var selectedModelDisplayName: String {
    if !model.isEmpty, let match = availableModels.first(where: { $0.id == model }) {
      return match.displayName
    }
    if let first = availableModels.first {
      return first.displayName
    }
    return Self.providerDisplayName(provider)
  }

  private func alignSelections(for provider: AgentProvider) {
    let models = availableModels
    if !model.isEmpty, !models.contains(where: { $0.id == model }) {
      model = ""
    }
    let efforts = AgentModelCatalog.effortLevels(for: provider, modelID: model)
    if !efforts.isEmpty, !efforts.contains(effort) {
      effort = efforts.contains("medium") ? "medium" : (efforts.first ?? "")
    } else if efforts.isEmpty {
      effort = ""
    }
  }

  private func createAgent() {
    saving = true
    errorMessage = nil
    let finalName =
      name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      ? "New agent"
      : name.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedPurpose = purpose.trimmingCharacters(in: .whitespacesAndNewlines)

    Task {
      do {
        let profile = try services.createBot(
          BotCreationRequest(
            name: finalName,
            responsibility: trimmedPurpose,
            instructions: trimmedPurpose.isEmpty ? nil : trimmedPurpose,
            provider: provider,
            accountID: accountID,
            model: model.isEmpty ? nil : model,
            effort: effort.isEmpty ? nil : effort,
            permissionMode: AgentPermissionMode.workspaceWrite.rawValue,
            avatarRef: accessory.reference,
            shape: "rounded",
            colorHex: colorHex
          ))
        if isCEO {
          try? services.setCEO(profileID: profile.id)
        } else if let selectedSectionID {
          try? services.sidebarSections.assignBot(profile.id, toSection: selectedSectionID)
        }
        saving = false
        onCreated(profile)
      } catch {
        errorMessage = error.localizedDescription
        saving = false
      }
    }
  }

  private static func initialProvider() -> AgentProvider {
    if let raw = UserDefaults.standard.string(forKey: FirstRunPreferences.defaultProvider),
      let saved = AgentProvider(rawValue: raw), saved != .shell
    {
      return saved
    }
    return .codex
  }

  private static func providerDisplayName(_ provider: AgentProvider) -> String {
    switch provider {
    case .codex: "ChatGPT"
    case .claudeCode: "Claude"
    case .openAI: "Otto Harness"
    default: provider.rawValue
    }
  }
}
