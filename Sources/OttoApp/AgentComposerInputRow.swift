import AppKit
import OttoModels
import OttoServices
import SwiftUI

/// Isolated 1-on-1 chat composer input row + @mention picker.
/// Owns reading `draft.text` so keystrokes never re-evaluate the 4,000-line AgentConversationBody.
struct AgentComposerInputRow: View {
  @Environment(\.ottoPalette) private var palette
  @Bindable var draft: AgentComposerDraft
  let nodeID: UUID
  let inputPrompt: String
  let scale: Double
  let centered: Bool
  let isWorking: Bool
  let acceptsComposerInput: Bool
  let hasPendingAttachments: Bool
  let estimatedContextTokens: Int
  let mentionProfiles: [AgentProfile]
  let pickImages: () -> Void
  let attachImagesFromPasteboard: () -> Void
  let attachTextFromPasteboard: () -> Void
  var attachDroppedImages: (([URL]) -> Bool)? = nil
  var attachDroppedImage: ((NSImage) -> Bool)? = nil
  let submitText: (String) -> Void
  let interrupt: () -> Void

  @State private var selectedMentionIndex = 0
  @State private var isFocused = false

  private var mentionSuggestions: [AgentProfile] {
    guard let at = draft.text.lastIndex(of: "@") else { return [] }
    let fragment = String(draft.text[draft.text.index(after: at)...])
    if fragment.contains(where: { $0.isWhitespace }) { return [] }
    let needle = fragment.lowercased()
    return mentionProfiles.filter { profile in
      needle.isEmpty
        || profile.handle.hasPrefix(needle)
        || profile.name.lowercased().hasPrefix(needle)
    }.prefix(6).map { $0 }
  }

  private var canSubmit: Bool {
    acceptsComposerInput
      && (PromptSubmission.verbatimText(from: draft.text) != nil || hasPendingAttachments)
  }

  private var inputIsOttoCommand: Bool {
    !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && AgentSlashCommandParser.isCommand(draft.text)
  }

  var body: some View {
    VStack(spacing: 0) {
      let suggestions = mentionSuggestions
      if !suggestions.isEmpty {
        mentionPicker(suggestions)
          .padding(.horizontal, 14 * scale)
          .padding(.top, 8 * scale)
      }
      HStack(alignment: .center, spacing: 8 * scale) {
        Button(action: pickImages) {
          Image(systemName: "paperclip")
            .font(.system(size: max(8, 9 * scale), weight: .medium))
            .frame(width: 20 * scale, height: 24 * scale)
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.muted)
        .disabled(!acceptsComposerInput)
        .help("Attach images (or paste them directly)")
        .accessibilityLabel("Attach images")

        OttoComposerTextView(
          text: $draft.text,
          placeholder: inputPrompt,
          font: NSFont.systemFont(ofSize: max(9, 11 * scale)),
          textColor: NSColor(palette.paper),
          placeholderColor: NSColor(palette.muted.opacity(0.75)),
          tintColor: NSColor(palette.signal),
          minHeight: max(18, 20 * scale),
          maxHeight: 170 * scale,
          isEnabled: acceptsComposerInput,
          focusToken: draft.focusToken,
          accessibilityLabel: inputPrompt,
          accessibilityHint: "Press Return to send or Shift-Return for a new line",
          onFocusChange: { focused in
            if isFocused != focused { isFocused = focused }
          },
          onSubmit: submitOrInsertMention,
          onMoveSelection: { delta in
            moveMentionSelection(delta)
          },
          onPasteImage: {
            attachImagesFromPasteboard()
            return true
          },
          onPasteLargeText: {
            attachTextFromPasteboard()
            return true
          },
          onDropImageURLs: attachDroppedImages,
          onDropImage: attachDroppedImage
        )
        .onChange(of: draft.text) { _, text in
          if selectedMentionIndex != 0 { selectedMentionIndex = 0 }
          ComposerDrafts.save(text, for: ComposerDrafts.agentKey(nodeID))
        }

        if estimatedContextTokens > 0 {
          ComposerContextRing(tokens: estimatedContextTokens, scale: scale)
        }
        if isWorking {
          if inputIsOttoCommand {
            Button(action: triggerSubmit) {
              Image(systemName: "arrow.up")
                .font(.system(size: max(7, 8 * scale), weight: .bold))
                .frame(width: 24 * scale, height: 24 * scale)
            }
            .buttonStyle(.plain)
            .foregroundStyle(canSubmit ? palette.ink : palette.muted)
            .background(canSubmit ? palette.signal : palette.raised, in: Circle())
            .disabled(!canSubmit)
            .help("Run Otto command")
          }
          if !inputIsOttoCommand {
            Button(action: triggerSubmit) {
              Label("Add to queue", systemImage: "text.badge.plus")
                .font(.system(size: max(10, 11 * scale), weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(canSubmit ? palette.signal : palette.muted)
            .disabled(!canSubmit)
            .help("Send after the current run finishes (Return)")
          }
          Button(action: interrupt) {
            Image(systemName: "stop.fill")
              .font(.system(size: max(6, 7 * scale), weight: .bold))
              .frame(width: 24 * scale, height: 24 * scale)
          }
          .buttonStyle(.plain)
          .foregroundStyle(palette.ink)
          .background(palette.amber, in: Circle())
          .help("Stop current run and pause queued messages")
        } else {
          Button(action: triggerSubmit) {
            Image(systemName: "arrow.up")
              .font(.system(size: max(7, 8 * scale), weight: .bold))
              .frame(width: 24 * scale, height: 24 * scale)
          }
          .buttonStyle(.plain)
          .foregroundStyle(canSubmit ? palette.ink : palette.muted)
          .background(canSubmit ? palette.signal : palette.raised, in: Circle())
          .disabled(!canSubmit)
          .help("Send prompt")
        }
      }
      .padding(.horizontal, 11 * scale)
      .padding(.vertical, 9 * scale)
      .contentShape(RoundedRectangle(cornerRadius: 12 * scale))
      .onTapGesture {
        guard acceptsComposerInput else { return }
        draft.focusToken += 1
      }
      .padding(.vertical, centered ? 5 * scale : 0)
      .background(
        palette.raised.opacity(centered ? 0.96 : 0.92),
        in: RoundedRectangle(cornerRadius: (centered ? 15 : 12) * scale)
      )
      .overlay {
        if centered {
          RoundedRectangle(cornerRadius: 15 * scale)
            .stroke(palette.paper.opacity(isFocused ? 0.16 : 0.07), lineWidth: 1)
        } else {
          RoundedRectangle(cornerRadius: 12 * scale)
            .stroke(
              isFocused ? palette.signal.opacity(0.7) : palette.paper.opacity(0.08),
              lineWidth: 1
            )
        }
      }
      .shadow(color: .black.opacity(centered ? 0.22 : 0), radius: 16, y: 8)
      .padding(.horizontal, centered ? 0 : 10 * scale)
      .padding(.top, 9 * scale)
      .background(centered ? Color.clear : palette.paneSurface)
    }
  }

  private func mentionPicker(_ suggestions: [AgentProfile]) -> some View {
    VStack(spacing: 0) {
      ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, profile in
        Button {
          insertMention(profile)
        } label: {
          HStack(spacing: 9 * scale) {
            ZStack {
              Circle().fill(
                index == selectedMentionIndex ? palette.ink.opacity(0.12) : palette.raised)
              Text(String(profile.name.prefix(1)).uppercased())
                .font(.ottoLabel(max(6.5, 7.5 * scale), weight: .black))
            }
            .frame(width: 24 * scale, height: 24 * scale)
            VStack(alignment: .leading, spacing: 1 * scale) {
              Text(profile.name)
                .font(.ottoDisplay(max(8, 10 * scale)).weight(.semibold))
              HStack(spacing: 5 * scale) {
                Text("@\(profile.handle)")
                if let jobTitle = profile.jobTitle, !jobTitle.isEmpty {
                  Text("· \(jobTitle)")
                }
              }
              .font(.ottoLabel(max(5.5, 6.5 * scale)))
              .foregroundStyle(
                index == selectedMentionIndex ? palette.ink.opacity(0.64) : palette.muted)
            }
            Spacer(minLength: 8 * scale)
            if index == selectedMentionIndex {
              Text("↵")
                .font(.ottoMono(max(6, 7 * scale), weight: .black))
                .foregroundStyle(palette.ink.opacity(0.58))
            }
          }
          .foregroundStyle(index == selectedMentionIndex ? palette.ink : palette.paper)
          .padding(.horizontal, 9 * scale)
          .frame(height: 38 * scale)
          .background(index == selectedMentionIndex ? palette.signal : Color.clear)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Mention \(profile.name), @\(profile.handle)")
        if index < suggestions.count - 1 {
          Rectangle().fill(palette.paper.opacity(0.06)).frame(height: 1)
        }
      }
      HStack(spacing: 5 * scale) {
        Text("↑↓")
        Text("choose")
        Text("·")
        Text("↵")
        Text("insert")
        Spacer()
      }
      .font(.ottoLabel(max(5.5, 6.5 * scale), weight: .bold))
      .foregroundStyle(palette.muted)
      .padding(.horizontal, 10 * scale)
      .frame(height: 24 * scale)
      .background(palette.ink.opacity(0.22))
    }
    .background(palette.raised, in: RoundedRectangle(cornerRadius: 10 * scale))
    .clipShape(RoundedRectangle(cornerRadius: 10 * scale))
    .overlay(
      RoundedRectangle(cornerRadius: 10 * scale)
        .stroke(palette.paper.opacity(0.1), lineWidth: 1)
    )
    .shadow(color: palette.ink.opacity(0.28), radius: 14 * scale, y: 6 * scale)
  }

  private func insertMention(_ profile: AgentProfile) {
    if let at = draft.text.lastIndex(of: "@") {
      draft.text = String(draft.text[..<at]) + "@\(profile.handle) "
    } else {
      draft.text += "@\(profile.handle) "
    }
  }

  private func moveMentionSelection(_ delta: Int) -> Bool {
    let count = mentionSuggestions.count
    guard count > 0 else { return false }
    selectedMentionIndex = MentionPickerPolicy.movedIndex(
      from: selectedMentionIndex, delta: delta, count: count)
    return true
  }

  private func submitOrInsertMention() {
    let suggestions = mentionSuggestions
    if !suggestions.isEmpty {
      insertMention(suggestions[min(selectedMentionIndex, suggestions.count - 1)])
      return
    }
    triggerSubmit()
  }

  private func triggerSubmit() {
    submitText(draft.text)
  }
}

/// Compact circular context-window fill ring in the composer bar (inspired by OpenBot).
private struct ComposerContextRing: View {
  @Environment(\.ottoPalette) private var palette
  let tokens: Int
  let scale: Double
  private static let budget = 128_000.0

  private var ratio: Double {
    min(1, max(0, Double(tokens) / Self.budget))
  }

  private var strokeColor: Color {
    if ratio >= 0.85 { return palette.red }
    if ratio >= 0.65 { return palette.amber }
    return palette.muted.opacity(0.85)
  }

  private var tokenLabel: String {
    tokens >= 1000 ? "\(tokens / 1000)k" : "\(tokens)"
  }

  var body: some View {
    ZStack {
      Circle()
        .stroke(palette.paper.opacity(0.14), lineWidth: 1.8)
      Circle()
        .trim(from: 0, to: max(0.06, ratio))
        .stroke(strokeColor, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        .rotationEffect(.degrees(-90))
    }
    .frame(width: 15 * scale, height: 15 * scale)
    .help("Estimated context: ~\(tokenLabel) / 128k tokens")
    .accessibilityLabel("Context usage \(Int((ratio * 100).rounded())) percent")
  }
}
