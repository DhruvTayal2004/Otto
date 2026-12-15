import OttoModels
import OttoServices
import SwiftUI

/// Filter pills at the top of the conversation sidebar, matching OpenBot's `All | Unread` bar.
enum SidebarConversationFilter: String, CaseIterable {
  case all
  case attention
}

/// Slim 44pt far-left app rail for top-level Otto places, freeing 100% of the sidebar column
/// for folders, bots, teams, and sessions.
struct WorkspaceIconRail: View {
  @Environment(\.ottoPalette) private var palette
  let services: ApplicationServices
  let isHome: Bool
  let destination: ChatSurfaceDestination
  let activityCount: Int
  let ticketCount: Int
  let selectHome: () -> Void
  let select: (ChatSurfaceDestination) -> Void
  let currentThemeID: String?
  let selectTheme: (String) -> Void
  let openSettings: () -> Void
  let sendFeedback: () -> Void
  let openDiscord: () -> Void

  var body: some View {
    VStack(spacing: 4) {
      railButton(
        symbol: "house",
        title: "Home",
        active: isHome,
        badge: 0,
        action: selectHome
      )

      railButton(
        symbol: "bubble.left.and.bubble.right",
        title: "Chats",
        active: !isHome && destination == .conversation,
        badge: 0
      ) { select(.conversation) }

      Divider().overlay(palette.paper.opacity(0.08)).padding(.horizontal, 10).padding(.vertical, 3)

      railButton(
        symbol: "tray",
        title: "Activity",
        active: !isHome && destination == .activity,
        badge: activityCount,
        badgeColor: palette.cyan
      ) { select(.activity) }

      railButton(
        symbol: "checklist",
        title: "Tickets",
        active: !isHome && destination == .tickets,
        badge: ticketCount,
        badgeColor: palette.signal
      ) { select(.tickets) }

      railButton(
        symbol: "clock",
        title: "Automations",
        active: !isHome && destination == .routines,
        badge: 0
      ) { select(.routines) }

      railButton(
        symbol: "globe",
        title: "Browser",
        active: !isHome && destination == .browser,
        badge: 0
      ) { select(.browser) }

      railButton(
        symbol: "chart.bar.xaxis",
        title: "Dashboards",
        active: !isHome && destination == .dashboards,
        badge: 0
      ) { select(.dashboards) }

      railButton(
        symbol: "doc.richtext",
        title: "Documents",
        active: !isHome && destination == .documents,
        badge: 0
      ) { select(.documents) }

      railButton(
        symbol: "doc.text",
        title: "Files & notes",
        active: !isHome && destination == .files,
        badge: 0
      ) { select(.files) }

      railButton(
        symbol: "sparkles",
        title: "Skills",
        active: !isHome && destination == .skills,
        badge: 0
      ) { select(.skills) }

      Spacer(minLength: 0)

      ProviderUsageRingsStrip(services: services, limits: services.usageLimits, axis: .vertical)
        .padding(.bottom, 4)

      Divider().overlay(palette.paper.opacity(0.08)).padding(.horizontal, 10).padding(.vertical, 3)

      Menu {
        let resolvedThemeID = OttoThemeCatalog.theme(id: currentThemeID).id
        ForEach(OttoThemeCatalog.all, id: \.id) { theme in
          Button {
            selectTheme(theme.id)
          } label: {
            if resolvedThemeID == theme.id {
              Label(theme.displayName, systemImage: "checkmark")
            } else {
              Text(theme.displayName)
            }
          }
        }
      } label: {
        Image(systemName: "paintpalette")
          .font(.system(size: 13, weight: .regular))
          .foregroundStyle(palette.muted)
          .frame(width: 32, height: 32)
          .contentShape(RoundedRectangle(cornerRadius: 8))
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .fixedSize()
      .help("Change theme")
      .accessibilityLabel("Change theme")

      railButton(
        symbol: "bubble.left.and.exclamationmark.bubble.right",
        title: "Send feedback",
        active: false,
        badge: 0,
        action: sendFeedback
      )

      railButton(
        symbol: "gearshape",
        title: "Settings",
        active: false,
        badge: 0,
        action: openSettings
      )

      Button(action: openDiscord) {
        DiscordGlyph(size: 13, color: palette.muted)
          .frame(width: 32, height: 32)
          .contentShape(RoundedRectangle(cornerRadius: 8))
      }
      .buttonStyle(.ottoChrome(cornerRadius: 8))
      .help("Join the Otto community on Discord")
      .accessibilityLabel("Join the Otto community on Discord")
    }
    .padding(.vertical, 8)
    .frame(width: 44)
    .overlay(alignment: .trailing) {
      Rectangle().fill(palette.paper.opacity(0.06)).frame(width: 1)
    }
  }

  private func railButton(
    symbol: String,
    title: String,
    active: Bool,
    badge: Int,
    badgeColor: Color = .clear,
    action: @escaping () -> Void
  ) -> some View {
    Button(action: action) {
      ZStack(alignment: .topTrailing) {
        Image(systemName: symbol)
          .font(.system(size: 13, weight: active ? .semibold : .regular))
          .foregroundStyle(active ? palette.paper : palette.muted)
          .frame(width: 32, height: 32)
          .background(
            active ? palette.paper.opacity(0.11) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
          )
        if badge > 0 {
          Text(badge > 99 ? "99+" : "\(badge)")
            .font(.system(size: 8, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(palette.ink)
            .padding(.horizontal, 4)
            .frame(minWidth: 14, minHeight: 14)
            .background(badgeColor, in: Capsule())
            .offset(x: 3, y: -2)
        }
      }
      .contentShape(RoundedRectangle(cornerRadius: 8))
    }
    .buttonStyle(.plain)
    .help(title)
    .accessibilityLabel(title)
  }
}

/// Header for a user-created sidebar category/folder (e.g. "Launch", "Research").
struct SidebarCategoryHeaderView: View {
  @Environment(\.ottoPalette) private var palette
  @Environment(\.ottoMotion) private var motion
  let section: SidebarSection
  let itemCount: Int
  let attentionCount: Int
  var isDropTargeted: Bool = false
  let onToggle: () -> Void
  let onRename: () -> Void
  let onDelete: () -> Void
  @State private var isHovered = false

  var body: some View {
    HStack(spacing: 5) {
      Button(action: onToggle) {
        HStack(spacing: 5) {
          Text(section.name)
            .font(.ottoDisplay(11.5).weight(.semibold))
            .foregroundStyle(palette.paper.opacity(0.72))
            .lineLimit(1)
          if section.isCollapsed && attentionCount > 0 {
            Text("\(attentionCount)")
              .font(.system(size: 8.5, weight: .bold))
              .monospacedDigit()
              .foregroundStyle(palette.ink)
              .padding(.horizontal, 4.5)
              .frame(minHeight: 14)
              .background(palette.cyan, in: Capsule())
          } else if section.isCollapsed && itemCount > 0 {
            Text("\(itemCount)")
              .font(.ottoMono(8))
              .foregroundStyle(palette.muted)
          }
          Image(systemName: "chevron.down")
            .font(.system(size: 7, weight: .bold))
            .foregroundStyle(palette.muted)
            .rotationEffect(.degrees(section.isCollapsed ? -90 : 0))
            .opacity(isHovered || section.isCollapsed ? 1 : 0)
            .animation(motion.enter(.fast), value: section.isCollapsed)
          Spacer(minLength: 0)
          Image(systemName: section.isCollapsed ? "folder" : "folder.fill")
            .font(.system(size: 10, weight: .regular))
            .foregroundStyle(palette.muted.opacity(0.8))
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, 8)
    .frame(height: 26)
    .background(
      isDropTargeted ? palette.cyan.opacity(0.14) : Color.clear,
      in: RoundedRectangle(cornerRadius: 6, style: .continuous)
    )
    .overlay(
      RoundedRectangle(cornerRadius: 6, style: .continuous)
        .strokeBorder(isDropTargeted ? palette.cyan.opacity(0.75) : Color.clear, lineWidth: 1)
    )
    .padding(.top, 10)
    .onHover { hovering in
      if isHovered != hovering { isHovered = hovering }
    }
    .contextMenu {
      Button("Rename folder…", systemImage: "pencil", action: onRename)
      Divider()
      Button("Delete folder", systemImage: "trash", role: .destructive, action: onDelete)
    }
  }
}

/// 2-line bot row with a subtle role pill (e.g. `CEO`, `Builder`, `Research`) and last-message
/// preview, styled in Otto's palette.
struct SidebarBotRowLabel<Avatar: View>: View {
  @Environment(\.ottoPalette) private var palette
  let name: String
  let roleTag: String?
  let preview: String
  let active: Bool
  let needsYou: Bool
  let running: Bool
  var activeDelegationCount: Int = 0
  let avatarSize: CGFloat
  @ViewBuilder let avatar: () -> Avatar

  private var runningAccent: Color {
    Color(red: 0.28, green: 0.84, blue: 0.58)
  }

  private var delegatingAccent: Color {
    Color(red: 0.96, green: 0.72, blue: 0.28)
  }

  private var isWaitingOnDelegation: Bool {
    !needsYou && !running && activeDelegationCount > 0
  }

  var body: some View {
    HStack(spacing: 9) {
      ZStack(alignment: .bottomTrailing) {
        avatar()
          .frame(width: avatarSize, height: avatarSize)
          .overlay {
            if running && !needsYou {
              Circle()
                .stroke(runningAccent.opacity(0.85), lineWidth: 1.75)
                .shadow(color: runningAccent.opacity(0.45), radius: 4)
            }
          }
        if needsYou {
          Circle()
            .fill(palette.cyan)
            .frame(width: 8, height: 8)
            .overlay(Circle().stroke(palette.ink, lineWidth: 1.5))
            .offset(x: 2, y: 2)
        } else if running {
          Circle()
            .fill(runningAccent)
            .frame(width: 8, height: 8)
            .overlay(Circle().stroke(palette.ink, lineWidth: 1.5))
            .offset(x: 2, y: 2)
        } else if isWaitingOnDelegation {
          Circle()
            .fill(delegatingAccent)
            .frame(width: 7, height: 7)
            .overlay(Circle().stroke(palette.ink, lineWidth: 1.5))
            .offset(x: 2, y: 2)
        }
      }
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 5) {
          OttoWeightStableText(
            name, size: 13, active: active,
            activeColor: palette.paper, restingColor: palette.paper.opacity(0.88))
          if running && !needsYou {
            Circle()
              .fill(runningAccent)
              .frame(width: 5.5, height: 5.5)
              .shadow(color: runningAccent.opacity(0.55), radius: 3)
          }
          if let roleTag, !roleTag.isEmpty {
            Text(roleTag)
              .font(.ottoDisplay(9.5).weight(.medium))
              .foregroundStyle(palette.muted)
              .lineLimit(1)
              .padding(.horizontal, 5)
              .padding(.vertical, 1)
              .background(palette.paper.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
          }
          Spacer(minLength: 2)
          if running {
            ProgressView().controlSize(.mini)
              .frame(width: 14, height: 14)
              .accessibilityLabel("Working")
          } else if isWaitingOnDelegation {
            HStack(spacing: 2) {
              Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 8.5, weight: .semibold))
              Text("\(activeDelegationCount)")
                .font(.ottoDisplay(9.5).weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(delegatingAccent.opacity(0.92))
            .padding(.horizontal, 4.5)
            .padding(.vertical, 1.5)
            .background(delegatingAccent.opacity(0.14), in: Capsule())
            .accessibilityLabel(
              "Waiting on \(activeDelegationCount) delegated task\(activeDelegationCount == 1 ? "" : "s")"
            )
          }
        }
        Text(preview)
          .font(.ottoDisplay(11))
          .foregroundStyle(
            needsYou
              ? palette.cyan.opacity(0.9)
              : (running
                ? runningAccent.opacity(0.92)
                : (isWaitingOnDelegation ? delegatingAccent.opacity(0.88) : palette.muted))
          )
          .lineLimit(1)
          .truncationMode(.tail)
      }
    }
    .padding(.horizontal, 7)
    .frame(height: 44)
    .contentShape(Rectangle())
  }
}
