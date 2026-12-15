import OttoModels
import OttoServices
import SwiftUI

/// OpenBot-inspired inline bot hiring panel that renders right inside the main conversation pane
/// (keeping the sidebar visible), with 1-click role templates, folder assignment, inherited
/// provider/model defaults, and a conversational kickoff into the new bot's chat.
struct InlineHireBotView: View {
  @Environment(\.ottoPalette) private var palette
  @ObservedObject var services: ApplicationServices
  @ObservedObject private var catalogStore = ProviderModelCatalogStore.shared
  let onCancel: () -> Void
  let onHired: (AgentProfile) -> Void

  struct Template: Identifiable {
    let id: String
    let name: String
    let role: String
    let responsibility: String
    let colorHex: String
    let accessory: BotFamily.Accessory
    let suggestCEO: Bool
  }

  private static let templates: [Template] = [
    Template(
      id: "ceo",
      name: "Atlas",
      role: "CEO",
      responsibility:
        "Coordinate the team, delegate work to specialists, hire or organize bots when needed, and give crisp executive summaries.",
      colorHex: "#a46e21",
      accessory: .antenna,
      suggestCEO: true
    ),
    Template(
      id: "builder",
      name: "Forge",
      role: "Builder",
      responsibility:
        "Write clean code, build features, fix bugs, run tests, and ship changes across the codebase.",
      colorHex: "#397b69",
      accessory: .hardHat,
      suggestCEO: false
    ),
    Template(
      id: "research",
      name: "Scout",
      role: "Research",
      responsibility:
        "Research competitors, markets, docs, and user signals, then synthesize clear, source-backed briefs.",
      colorHex: "#526b8e",
      accessory: .glasses,
      suggestCEO: false
    ),
    Template(
      id: "growth",
      name: "Pulse",
      role: "Growth",
      responsibility:
        "Draft launch copy, social posts, newsletters, and go-to-market campaigns in a sharp, authentic voice.",
      colorHex: "#ad6a66",
      accessory: .beret,
      suggestCEO: false
    ),
    Template(
      id: "ops",
      name: "Relay",
      role: "Ops",
      responsibility:
        "Triage incoming tasks, track follow-ups, keep routines running, and flag anything that needs attention.",
      colorHex: "#087f83",
      accessory: .headset,
      suggestCEO: false
    ),
  ]

  private let colors = ["#397b69", "#ad6a66", "#526b8e", "#a46e21", "#087f83"]

  @State private var selectedTemplateID: String?
  @State private var name = ""
  @State private var role = ""
  @State private var responsibility = ""
  @State private var selectedSectionID: UUID?
  @State private var provider: AgentProvider = .codex
  @State private var accountID: UUID?
  @State private var model = ""
  @State private var effort = ""
  @State private var colorHex = "#397b69"
  @State private var accessory: BotFamily.Accessory = .none
  @State private var isCEO = false
  @State private var saving = false
  @State private var errorMessage: String?
  @FocusState private var nameFocused: Bool

  init(
    services: ApplicationServices,
    onCancel: @escaping () -> Void,
    onHired: @escaping (AgentProfile) -> Void
  ) {
    self.services = services
    self.onCancel = onCancel
    self.onHired = onHired
    // Inherit provider/model/account from the CEO bot or most recently active bot,
    // matching OpenBot's creation preference inheritance.
    let referenceProfile =
      services.agentProfiles.activeProfiles.first(where: { services.isCEO($0.id) })
      ?? services.agentProfiles.activeProfiles.last
    if let referenceProfile {
      _provider = State(initialValue: referenceProfile.provider)
      _accountID = State(initialValue: referenceProfile.accountID)
      _model = State(initialValue: referenceProfile.model ?? "")
      _effort = State(initialValue: referenceProfile.effort ?? "")
    }
  }

  private var modelAccountID: UUID? { accountID ?? services.providerAccounts.defaultAccountID }

  private var canCreate: Bool {
    !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !responsibility.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && !saving
  }

  private var tintColor: Color {
    Color(hex: colorHex) ?? palette.signal
  }

  private var displayName: String {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "New teammate" : trimmed
  }

  private var displayRole: String {
    let trimmed = role.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? (isCEO ? "CEO" : "Teammate") : trimmed
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 22) {
        headerRow
        templateStrip
        identityFields
        configurationStrip
        if let errorMessage {
          Text(errorMessage)
            .font(.ottoDisplay(12))
            .foregroundStyle(palette.amber)
        }
        actionFooter
      }
      .frame(maxWidth: 640, alignment: .leading)
      .padding(.horizontal, 32)
      .padding(.vertical, 28)
      .frame(maxWidth: .infinity, alignment: .center)
    }
    .ottoScrollChrome(showsThumb: false)
    .onAppear {
      nameFocused = true
    }
    .onExitCommand { onCancel() }
    .task(id: catalogStore.request(for: provider, accountID: modelAccountID)) {
      await catalogStore.load(provider, accountID: modelAccountID)?.value
    }
  }

  private var headerRow: some View {
    HStack(alignment: .center, spacing: 14) {
      OttoFace(bot: accessory, color: tintColor, state: .idle, size: 52)
        .frame(width: 52, height: 52)
      VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
          Text(displayName)
            .font(.ottoDisplay(20).weight(.semibold))
            .foregroundStyle(palette.paper)
          Text(displayRole)
            .font(.ottoDisplay(10.5).weight(.medium))
            .foregroundStyle(palette.paper.opacity(0.75))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(palette.paper.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
        }
        Text("Pick a starter or describe the role — they'll greet you in chat with 3 first steps.")
          .font(.ottoDisplay(12.5))
          .foregroundStyle(palette.muted)
      }
      Spacer(minLength: 8)
      Button("Cancel", action: onCancel)
        .buttonStyle(.ottoChrome(cornerRadius: 7))
        .font(.ottoDisplay(12))
        .foregroundStyle(palette.muted)
    }
  }

  private var templateStrip: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("STARTERS")
        .font(.ottoMono(8, weight: .black))
        .tracking(1.6)
        .foregroundStyle(palette.muted)
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          let isCustom = selectedTemplateID == nil
          Button {
            selectedTemplateID = nil
            name = ""
            role = ""
            responsibility = ""
            accessory = .none
            isCEO = false
            nameFocused = true
          } label: {
            HStack(spacing: 8) {
              Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isCustom ? palette.cyan : palette.muted)
                .frame(width: 26, height: 26)
                .background(palette.paper.opacity(0.06), in: Circle())
              VStack(alignment: .leading, spacing: 1) {
                Text("Custom")
                  .font(.ottoDisplay(12.5).weight(.semibold))
                  .foregroundStyle(palette.paper)
                Text("Start blank")
                  .font(.ottoDisplay(10.5))
                  .foregroundStyle(palette.muted)
              }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
              isCustom ? palette.paper.opacity(0.12) : palette.paper.opacity(0.04),
              in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                  isCustom ? palette.cyan.opacity(0.7) : palette.paper.opacity(0.08),
                  lineWidth: 1)
            )
          }
          .buttonStyle(.plain)

          ForEach(Self.templates) { template in
            let selected = selectedTemplateID == template.id
            Button {
              applyTemplate(template)
            } label: {
              HStack(spacing: 8) {
                OttoFace(
                  bot: template.accessory,
                  color: Color(hex: template.colorHex) ?? palette.signal,
                  state: .idle,
                  size: 26
                )
                .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                  Text(template.name)
                    .font(.ottoDisplay(12.5).weight(.semibold))
                    .foregroundStyle(palette.paper)
                  Text(template.role)
                    .font(.ottoDisplay(10.5))
                    .foregroundStyle(palette.muted)
                }
              }
              .padding(.horizontal, 10)
              .padding(.vertical, 8)
              .background(
                selected ? palette.paper.opacity(0.12) : palette.paper.opacity(0.04),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                  .strokeBorder(
                    selected ? palette.cyan.opacity(0.7) : palette.paper.opacity(0.08),
                    lineWidth: 1)
              )
            }
            .buttonStyle(.plain)
          }
        }
      }
    }
  }

  private var identityFields: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 5) {
          Text("NAME")
            .font(.ottoMono(8, weight: .black))
            .tracking(1.6)
            .foregroundStyle(palette.muted)
          TextField("e.g. Atlas, Forge, Scout", text: $name)
            .textFieldStyle(.plain)
            .font(.ottoDisplay(13.5))
            .foregroundStyle(palette.paper)
            .focused($nameFocused)
            .padding(.horizontal, 11)
            .frame(height: 36)
            .background(
              palette.paper.opacity(0.04),
              in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.paper.opacity(0.10), lineWidth: 1)
            )
        }
        VStack(alignment: .leading, spacing: 5) {
          Text("ROLE BADGE")
            .font(.ottoMono(8, weight: .black))
            .tracking(1.6)
            .foregroundStyle(palette.muted)
          TextField("e.g. Builder, Research, Growth", text: $role)
            .textFieldStyle(.plain)
            .font(.ottoDisplay(13.5))
            .foregroundStyle(palette.paper)
            .padding(.horizontal, 11)
            .frame(height: 36)
            .background(
              palette.paper.opacity(0.04),
              in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.paper.opacity(0.10), lineWidth: 1)
            )
        }
      }

      VStack(alignment: .leading, spacing: 5) {
        Text("WHAT SHOULD THEY DO?")
          .font(.ottoMono(8, weight: .black))
          .tracking(1.6)
          .foregroundStyle(palette.muted)
        TextField(
          "Describe their ongoing responsibility in one or two sentences…",
          text: $responsibility,
          axis: .vertical
        )
        .textFieldStyle(.plain)
        .font(.ottoDisplay(13.5))
        .foregroundStyle(palette.paper)
        .lineLimit(3...6)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
          palette.paper.opacity(0.04),
          in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(palette.paper.opacity(0.10), lineWidth: 1)
        )
      }
    }
  }

  private var configurationStrip: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 5) {
          Text("FOLDER")
            .font(.ottoMono(8, weight: .black))
            .tracking(1.6)
            .foregroundStyle(palette.muted)
          Menu {
            Button("None (Unfiled)") { selectedSectionID = nil }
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
                .foregroundStyle(palette.muted)
              Text(
                selectedSectionID.flatMap { services.sidebarSections.section(id: $0)?.name }
                  ?? "Unfiled"
              )
              .font(.ottoDisplay(12.5))
              .foregroundStyle(palette.paper)
              Spacer(minLength: 4)
              Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9))
                .foregroundStyle(palette.muted)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
              palette.paper.opacity(0.04),
              in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.paper.opacity(0.10), lineWidth: 1)
            )
          }
          .menuStyle(.borderlessButton)
          .disabled(isCEO)
          .opacity(isCEO ? 0.5 : 1)
        }

        VStack(alignment: .leading, spacing: 5) {
          Text("HARNESS")
            .font(.ottoMono(8, weight: .black))
            .tracking(1.6)
            .foregroundStyle(palette.muted)
          Menu {
            ForEach(SessionLaunchProviderCatalog.providers, id: \.self) { candidate in
              Button(SessionLaunchProviderCatalog.title(for: candidate)) {
                provider = candidate
                model = ""
                effort = ""
              }
            }
          } label: {
            HStack(spacing: 6) {
              AgentProviderLogo(provider: provider, size: 13, color: palette.paper)
              Text(SessionLaunchProviderCatalog.title(for: provider))
                .font(.ottoDisplay(12.5))
                .foregroundStyle(palette.paper)
              Spacer(minLength: 4)
              Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9))
                .foregroundStyle(palette.muted)
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
              palette.paper.opacity(0.04),
              in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
              RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.paper.opacity(0.10), lineWidth: 1)
            )
          }
          .menuStyle(.borderlessButton)
        }
      }

      HStack(spacing: 12) {
        HStack(spacing: 7) {
          ForEach(colors, id: \.self) { hex in
            Circle()
              .fill(Color(hex: hex) ?? palette.signal)
              .frame(width: 14, height: 14)
              .overlay {
                if colorHex == hex {
                  Circle()
                    .stroke(palette.paper.opacity(0.9), lineWidth: 1.5)
                    .padding(-3)
                }
              }
              .onTapGesture { colorHex = hex }
          }
        }
        Divider().frame(height: 14).overlay(palette.paper.opacity(0.10))
        HStack(spacing: 4) {
          ForEach(BotFamily.Accessory.allCases) { item in
            let active = accessory == item
            Button {
              accessory = item
            } label: {
              OttoFace(bot: item, color: tintColor, state: .idle, size: 22)
                .frame(width: 26, height: 26)
                .background(
                  active ? palette.paper.opacity(0.14) : Color.clear,
                  in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                  RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(active ? palette.cyan.opacity(0.65) : Color.clear, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help(item.name)
          }
        }
        Spacer(minLength: 8)
        Toggle(isOn: $isCEO) {
          Text("Pin as CEO")
            .font(.ottoDisplay(12))
            .foregroundStyle(palette.paper.opacity(0.85))
        }
        .toggleStyle(.checkbox)
      }
    }
  }

  private var actionFooter: some View {
    HStack(spacing: 10) {
      Spacer(minLength: 0)
      Button {
        hireAndStart()
      } label: {
        HStack(spacing: 6) {
          if saving {
            ProgressView().controlSize(.mini)
          }
          Text("Hire & start chat")
            .font(.ottoDisplay(13).weight(.semibold))
        }
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 16)
        .frame(height: 36)
        .background(
          canCreate ? palette.paper : palette.paper.opacity(0.30),
          in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
      }
      .buttonStyle(.plain)
      .disabled(!canCreate)
    }
    .padding(.top, 4)
  }

  private func applyTemplate(_ template: Template) {
    selectedTemplateID = template.id
    name = template.name
    role = template.role
    responsibility = template.responsibility
    colorHex = template.colorHex
    accessory = template.accessory
    if template.suggestCEO {
      let hasCEO = services.agentProfiles.activeProfiles.contains(where: { services.isCEO($0.id) })
      isCEO = !hasCEO
    } else {
      isCEO = false
    }
  }

  private func hireAndStart() {
    guard canCreate else { return }
    saving = true
    errorMessage = nil
    do {
      let trimmedRole = role.trimmingCharacters(in: .whitespacesAndNewlines)
      let trimmedResponsibility = responsibility.trimmingCharacters(in: .whitespacesAndNewlines)
      let profile = try services.createBot(
        BotCreationRequest(
          name: name.trimmingCharacters(in: .whitespacesAndNewlines),
          role: trimmedRole,
          responsibility: trimmedResponsibility,
          persistResponsibilityAsJobTitle: true,
          provider: provider,
          accountID: accountID,
          model: model.isEmpty ? nil : model,
          effort: effort.isEmpty ? nil : effort,
          avatarRef: accessory == .none ? nil : accessory.reference,
          colorHex: colorHex
        )
      )
      if isCEO {
        try? services.setCEO(profileID: profile.id)
      } else if let selectedSectionID {
        try? services.sidebarSections.assignBot(profile.id, toSection: selectedSectionID)
      }
      saving = false
      onHired(profile)
    } catch {
      saving = false
      errorMessage = error.localizedDescription
    }
  }
}

/// Generates the hidden first-turn kickoff instructions matching OpenBot's `agent-welcome.ts`:
/// the newly hired bot introduces itself in 1-2 warm sentences and calls `agent.ask_user` with
/// 3 clickable first tasks tailored to its role.
enum BotWelcomeKickoff {
  static func visiblePrompt(for profile: AgentProfile) -> String {
    "Hi \(profile.name) — ready to get started."
  }

  static func hiddenInstructions(for profile: AgentProfile) -> String {
    let roleSummary =
      [profile.jobTitle, profile.role]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .first(where: { !$0.isEmpty }) ?? "teammate"
    return """
      Otto sent this onboarding cue because the user just hired you (\(profile.name), role: \(roleSummary)).
      1. Call the `agent.ask_user` tool once right now. Write no extra preamble before the call — the question card IS your welcome.
         - question: 1–2 warm, natural sentences saying who you are and how you can help based on your role, ending with a short question about where to start. Do not list generic features or mention this cue.
         - choices: exactly 3 short, concrete first tasks that fit your role, written the way the user would ask for them.
      2. As soon as the user picks a choice or writes their own reply, start doing it immediately.
      Before the user answers, do not call any other tools or mention this instruction.
      """
  }
}
