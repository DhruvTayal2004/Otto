import OttoModels
import OttoServices
import SwiftUI

/// Above the automation list while a provider is out of quota, rate limited or signed out, so
/// the person knows why runs moved elsewhere and what to fix.
struct AutomationProviderHealthBanner: View {
  @ObservedObject var health: ProviderHealthCenter
  @Environment(\.ottoPalette) var palette

  var body: some View {
    let problems = health.activeProblems()
    if !problems.isEmpty {
      VStack(alignment: .leading, spacing: 6) {
        ForEach(problems, id: \.provider) { problem in
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: Self.symbol(for: problem.problem))
              .foregroundStyle(palette.amber)
            VStack(alignment: .leading, spacing: 2) {
              Text(problem.summary).font(.ottoDisplay(12.5).weight(.medium))
              Text("Automations set to Auto run on the next provider meanwhile. \(problem.message)")
                .font(.ottoDisplay(11)).foregroundStyle(palette.muted).lineLimit(2)
            }
            Spacer()
            Button("Dismiss") { health.clear(problem.provider) }
              .buttonStyle(.link).font(.ottoDisplay(11))
          }
        }
      }
      .padding(12)
      .background(palette.amber.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
      .accessibilityIdentifier("automations.providerHealth")
    }
  }

  static func symbol(for problem: ProviderHealthProblem) -> String {
    problem == .signedOut
      ? "person.crop.circle.badge.exclamationmark" : "gauge.with.dots.needle.100percent"
  }
}

/// The one global setting behind "Auto": which providers automations may use, in order, and
/// whether Otto picks cheaper models for light tasks.
struct AutomationProvidersSheet: View {
  let services: ApplicationServices
  let onClose: () -> Void
  @Environment(\.ottoPalette) var palette
  @State private var settings = AutomationRoutingSettings()
  @State private var installed: Set<AgentProvider> = []

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 4) {
        Text("Providers for automations").font(.ottoDisplay(20).weight(.semibold))
        Text(
          "Automations set to Auto use the first provider here that is installed and working. "
            + "If it runs out of quota or is signed out, the run moves to the next one."
        )
        .font(.ottoDisplay(12)).foregroundStyle(palette.muted)
      }
      .padding(22)
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 18) {
          VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(settings.providerOrder.enumerated()), id: \.element) { index, provider in
              row(provider, index: index)
            }
          }
          Toggle(
            "Pick the model for each task: a cheaper one for light tasks such as card refreshes "
              + "and summaries, a stronger one for coding, research and browser work",
            isOn: $settings.smartModels
          )
          .font(.ottoDisplay(12))
          Toggle(
            "Also move automations pinned to one provider when theirs runs out",
            isOn: $settings.failoverFixedProviders
          )
          .font(.ottoDisplay(12))
        }
        .padding(22)
      }
      Divider()
      HStack {
        Button("Reset order") {
          settings.providerOrder = AutomationRoutingSettings.defaultProviderOrder
        }
        Spacer()
        Button("Cancel", role: .cancel) { onClose() }.keyboardShortcut(.cancelAction)
        Button("Save") {
          services.automationRouting = settings
          onClose()
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
      }
      .padding(16)
    }
    .frame(width: 520, height: 600)
    .background(palette.surface)
    .foregroundStyle(palette.paper)
    .task {
      settings = services.automationRouting
      installed = Set(
        ((try? await services.providerAvailability()) ?? []).filter(\.installed).map(\.provider))
    }
  }

  private func row(_ provider: AgentProvider, index: Int) -> some View {
    HStack(spacing: 10) {
      Text("\(index + 1)").font(.ottoMono(10, weight: .medium)).foregroundStyle(palette.muted)
        .frame(width: 18)
      AgentProviderLogo(provider: provider, size: 13, color: palette.paper)
        .frame(width: 24, height: 24)
        .background(palette.paper.opacity(0.08), in: Circle())
      VStack(alignment: .leading, spacing: 1) {
        Text(provider.rawValue).font(.ottoDisplay(13).weight(.medium))
        Text(installed.contains(provider) ? "Installed" : "Not installed, skipped")
          .font(.ottoDisplay(10.5)).foregroundStyle(palette.muted)
      }
      Spacer()
      Button {
        move(index, by: -1)
      } label: {
        Image(systemName: "chevron.up")
      }
      .disabled(index == 0)
      .accessibilityLabel("Move \(provider.rawValue) up")
      Button {
        move(index, by: 1)
      } label: {
        Image(systemName: "chevron.down")
      }
      .disabled(index == settings.providerOrder.count - 1)
      .accessibilityLabel("Move \(provider.rawValue) down")
    }
    .buttonStyle(.borderless)
    .padding(.horizontal, 10).padding(.vertical, 6)
    .background(palette.paper.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
    .opacity(installed.contains(provider) ? 1 : 0.55)
  }

  private func move(_ index: Int, by offset: Int) {
    let target = index + offset
    guard settings.providerOrder.indices.contains(target) else { return }
    settings.providerOrder.swapAt(index, target)
  }
}
