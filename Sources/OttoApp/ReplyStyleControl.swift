import OttoModels
import SwiftUI

/// Small "Reply style" button for the top of a chat: style, emoji on/off and text size.
extension Notification.Name {
  /// Posted by the Reply style box; the chat for `agentID` asks for its last answer again.
  static let ottoRestyleLastAnswer = Notification.Name("otto.restyleLastAnswer")
}

struct ReplyStyleControl: View {
  let palette: OttoPalette
  let agentID: UUID

  @AppStorage(ReplyStyleSettings.styleKey) private var styleRaw = ReplyStyleSettings.Style.classic
    .rawValue
  @AppStorage(ReplyStyleSettings.emojiKey) private var emoji = true
  @AppStorage(ReplyStyleSettings.textScaleKey) private var textScale = 1.0
  @State private var showing = false

  private var style: ReplyStyleSettings.Style {
    ReplyStyleSettings.Style(rawValue: styleRaw) ?? .classic
  }

  var body: some View {
    Button {
      showing.toggle()
    } label: {
      Label("Reply style", systemImage: "textformat.size")
        .font(.ottoDisplay(11))
        .foregroundStyle(palette.paper.opacity(0.86))
    }
    .buttonStyle(.plain)
    .help("Change how replies look: style, emoji and text size")
    .popover(isPresented: $showing, arrowEdge: .bottom) {
      VStack(alignment: .leading, spacing: 12) {
        Text("Reply style").font(.headline)
        VStack(spacing: 8) {
          ForEach(ReplyStyleSettings.Style.allCases, id: \.rawValue) { item in
            styleCard(item)
          }
        }
        Toggle("Use emoji", isOn: $emoji)
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text("Reply text size")
            Spacer()
            Text("\(Int((textScale * 100).rounded()))%").foregroundStyle(.primary.opacity(0.75))
          }
          Slider(
            value: $textScale, in: ReplyStyleSettings.textScaleRange, step: 0.05,
            minimumValueLabel: Text("Smallest\n85%").font(.callout),
            maximumValueLabel: Text("Biggest\n160%").font(.callout)
          ) { Text("Text size") }
          .labelsHidden()
          Text("Changes only the text of replies.")
            .font(.callout).foregroundStyle(.primary.opacity(0.75))
        }
        Button {
          NotificationCenter.default.post(
            name: .ottoRestyleLastAnswer, object: nil, userInfo: ["agentID": agentID])
          showing = false
        } label: {
          Label("Show this style on the last answer", systemImage: "arrow.triangle.2.circlepath")
        }
        HStack {
          Button("Reset") {
            styleRaw = ReplyStyleSettings.Style.classic.rawValue
            emoji = true
            textScale = 1.0
          }
          Spacer()
          Button("Done") { showing = false }.keyboardShortcut(.defaultAction)
        }
        Text("Sizes change right away. Style and emoji apply from your next message.")
          .font(.callout).foregroundStyle(.primary.opacity(0.75))
      }
      .padding(16).frame(width: 380)
    }
  }

  private func styleCard(_ item: ReplyStyleSettings.Style) -> some View {
    let selected = item.rawValue == styleRaw
    return Button {
      styleRaw = item.rawValue
    } label: {
      VStack(alignment: .leading, spacing: 6) {
        HStack {
          Text(item.title).font(.subheadline.weight(.semibold))
          Spacer()
          if selected {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
          }
        }
        Text(item.summary).font(.callout).foregroundStyle(.primary.opacity(0.75))
        Text(item.goodFor).font(.callout.weight(.medium)).foregroundStyle(.primary.opacity(0.85))
          .fixedSize(horizontal: false, vertical: true)
        preview(item)
          .fixedSize(horizontal: false, vertical: true)
          .padding(8)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
      }
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        RoundedRectangle(cornerRadius: 10)
          .stroke(
            selected ? Color.accentColor : Color.primary.opacity(0.15), lineWidth: selected ? 2 : 1)
      )
      .contentShape(RoundedRectangle(cornerRadius: 10))
    }
    .buttonStyle(.plain)
  }

  @ViewBuilder
  private func preview(_ item: ReplyStyleSettings.Style) -> some View {
    let size = 11.0 * textScale
    switch item {
    case .classic:
      VStack(alignment: .leading, spacing: 4) {
        Text(
          "Instagram is best for short videos and building a following. YouTube works better for longer videos people search for, and LinkedIn suits business clients. Start with one platform and post steadily before adding another."
        )
        .font(.system(size: size))
      }
    case .simple:
      VStack(alignment: .leading, spacing: 5) {
        Text("Start with Instagram. It is the fastest way to find clients.")
          .font(.system(size: size, weight: .semibold))
          .lineLimit(nil)
          .fixedSize(horizontal: false, vertical: true)
        VStack(spacing: 0) {
          sampleRow("Platform", "Best for", header: true, size: size)
          Divider()
          sampleRow("Instagram", "Short videos", header: false, size: size)
          Divider()
          sampleRow("YouTube", "Long videos", header: false, size: size)
        }
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.2)))
        Text("Table: where to post and why.").font(.system(size: size - 1)).foregroundStyle(
          .secondary)
      }
    case .rich:
      VStack(alignment: .leading, spacing: 5) {
        Text(emoji ? "1. 🎥 Video apps" : "1. Video apps")
          .font(.system(size: size + 3, weight: .bold))
        Divider()
        sampleIconRow(
          emoji ? "📸 " : "", "Instagram", "Short videos that grow your following.", size: size)
        sampleIconRow(emoji ? "▶️ " : "", "YouTube", "Longer videos people search for.", size: size)
        Divider()
        Text("Want me to build your plan? Say yes.")
          .font(.system(size: size, weight: .semibold))
      }
    }
  }

  private func sampleRow(_ a: String, _ b: String, header: Bool, size: Double) -> some View {
    HStack {
      Text(a).frame(maxWidth: .infinity, alignment: .leading)
      Text(b).frame(maxWidth: .infinity, alignment: .leading)
    }
    .font(.system(size: size, weight: header ? .semibold : .regular))
    .padding(.horizontal, 6).padding(.vertical, 3)
  }

  private func sampleIconRow(_ icon: String, _ name: String, _ line: String, size: Double)
    -> some View
  {
    VStack(alignment: .leading, spacing: 1) {
      Text(icon + name).font(.system(size: size, weight: .bold))
      Text(line).font(.system(size: size - 1)).foregroundStyle(.secondary)
    }
  }
}
