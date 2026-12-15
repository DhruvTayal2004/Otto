import AppKit
import OttoModels
import SwiftUI
import UniformTypeIdentifiers

struct TeamComposerMention: Identifiable, Equatable {
  let id: String
  let profileID: UUID?
  let handle: String
  let title: String
}

/// Isolated team-chat composer: owns its own draft, @mention state, and native AppKit NSTextView
/// so keystrokes never re-evaluate the 6,000-line ChatWorkspaceView.
struct TeamComposerView: View {
  @Environment(\.ottoPalette) private var palette
  let channel: BotChannel
  let memberProfiles: [AgentProfile]
  let workspacePath: String
  let teamError: String?
  let teamNotice: String?
  let onSubmit: (_ text: String, _ prose: String, _ hasMentions: Bool) -> Void

  @State private var draft = ""
  @State private var mentions: [TeamComposerMention] = []
  @State private var mentionSelection = 0
  @State private var focusToken = 0
  @State private var pendingImages: [ChatImageAttachment] = []
  @State private var attachmentError: String?
  @State private var isDropTargeted = false

  private var imageStore: ChatImageAttachmentStore {
    ChatImageAttachmentStore(
      directory: (workspacePath as NSString).appendingPathComponent(".otto/chat-attachments")
    )
  }

  private func pickImages() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.allowedContentTypes = [.image]
    panel.prompt = "Attach"
    guard panel.runModal() == .OK else { return }
    attachmentError = nil
    for url in panel.urls { attachImageURL(url) }
  }

  private func attachImageURL(_ url: URL) {
    do {
      pendingImages.append(try imageStore.saveFile(url))
    } catch {
      attachmentError = error.localizedDescription
    }
  }

  private func attachImagesFromPasteboard() {
    attachmentError = nil
    do {
      pendingImages.append(contentsOf: try imageStore.paste(from: .general))
    } catch {
      attachmentError = error.localizedDescription
    }
  }

  private var choices: [TeamComposerMention] {
    guard let at = draft.lastIndex(of: "@") else { return [] }
    let fragment = String(draft[draft.index(after: at)...])
    guard !fragment.contains(where: { $0.isWhitespace }) else { return [] }
    let needle = fragment.lowercased()
    let channelMention = TeamComposerMention(
      id: "channel", profileID: nil, handle: "channel",
      title: "Everyone in \(channel.name ?? "team")")
    let members = memberProfiles.map { profile in
      TeamComposerMention(
        id: profile.id.uuidString, profileID: profile.id, handle: profile.handle,
        title: profile.name)
    }
    return ([channelMention] + members).filter { choice in
      !mentions.contains(where: { $0.id == choice.id })
        && (needle.isEmpty || choice.handle.hasPrefix(needle)
          || choice.title.lowercased().hasPrefix(needle))
    }
  }

  var body: some View {
    let currentChoices = choices
    VStack(spacing: 7) {
      if !currentChoices.isEmpty {
        VStack(spacing: 0) {
          ForEach(Array(currentChoices.enumerated()), id: \.element.id) { index, choice in
            Button {
              insertMention(choice)
            } label: {
              HStack(spacing: 9) {
                Image(
                  systemName: choice.profileID == nil ? "person.3.fill" : "person.crop.circle.fill"
                )
                .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                  Text(choice.title).font(.ottoDisplay(11).weight(.semibold))
                  Text("@\(choice.handle)").font(.ottoMono(7))
                }
                Spacer()
                if index == mentionSelection {
                  Text("↵").font(.ottoMono(7, weight: .black))
                }
              }
              .foregroundStyle(index == mentionSelection ? palette.ink : palette.paper)
              .padding(.horizontal, 10)
              .frame(height: 40)
              .background(index == mentionSelection ? palette.signal : Color.clear)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
        .background(palette.raised, in: RoundedRectangle(cornerRadius: 11))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(palette.paper.opacity(0.1)))
        .shadow(color: palette.ink.opacity(0.3), radius: 16, y: 7)
      }
      if !pendingImages.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(pendingImages) { image in
              HStack(spacing: 5) {
                if let nsImage = NSImage(contentsOfFile: image.path) {
                  Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                } else {
                  Image(systemName: "photo")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.muted)
                }
                Text(image.name)
                  .font(.ottoDisplay(10.5))
                  .foregroundStyle(palette.paper)
                  .lineLimit(1)
                  .frame(maxWidth: 110, alignment: .leading)
                Button {
                  pendingImages.removeAll { $0.id == image.id }
                } label: {
                  Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(palette.muted)
                }
                .buttonStyle(.plain)
              }
              .padding(.horizontal, 7)
              .padding(.vertical, 4)
              .background(palette.raised, in: RoundedRectangle(cornerRadius: 8))
              .overlay(RoundedRectangle(cornerRadius: 8).stroke(palette.paper.opacity(0.08)))
            }
          }
        }
      }
      if let attachmentError {
        Text(attachmentError)
          .font(.ottoMono(7))
          .foregroundStyle(palette.red)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      HStack(spacing: 7) {
        Button(action: pickImages) {
          Image(systemName: "paperclip")
            .font(.system(size: 10.5, weight: .medium))
            .frame(width: 22, height: 24)
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.muted)
        .help("Attach images (or paste / drag them here)")
        .accessibilityLabel("Attach images")
        if !mentions.isEmpty {
          ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
              ForEach(mentions) { mention in
                Button {
                  mentions.removeAll { $0.id == mention.id }
                } label: {
                  mentionChip(mention)
                }
                .buttonStyle(.plain)
                .help("Remove @\(mention.handle)")
              }
            }
          }
          .fixedSize(horizontal: true, vertical: false)
        }
        OttoComposerTextView(
          text: $draft,
          placeholder: "Message \(channel.name ?? "team")",
          font: NSFont.systemFont(ofSize: 12),
          textColor: NSColor(palette.paper),
          placeholderColor: NSColor(palette.muted.opacity(0.75)),
          tintColor: NSColor(palette.signal),
          minHeight: 20,
          maxHeight: 140,
          isEnabled: true,
          focusToken: focusToken,
          accessibilityLabel: "Message \(channel.name ?? "team")",
          onSubmit: { submit(forceSend: false) },
          onMoveSelection: { delta in
            moveMentionSelection(delta)
          },
          onPasteImage: {
            attachImagesFromPasteboard()
            return true
          },
          onDropImageURLs: { urls in
            attachmentError = nil
            for url in urls { attachImageURL(url) }
            return !urls.isEmpty
          },
          onDropImage: { image in
            attachmentError = nil
            do {
              pendingImages.append(try imageStore.saveImage(image))
              return true
            } catch {
              attachmentError = error.localizedDescription
              return false
            }
          }
        )
        .onChange(of: draft) { _, text in
          if mentionSelection != 0 { mentionSelection = 0 }
          ComposerDrafts.save(text, for: "team:\(channel.id)")
        }
        .onChange(of: channel.id, initial: true) { old, new in
          if old != new { ComposerDrafts.save(draft, for: "team:\(old)") }
          draft = ComposerDrafts.text(for: "team:\(new)")
          mentions = []
        }
        Button {
          submit(forceSend: true)
        } label: {
          Image(systemName: "arrow.up")
            .font(.system(size: 9, weight: .bold))
            .frame(width: 27, height: 27)
            .foregroundStyle(palette.ink)
            .background(palette.signal, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(
          draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && mentions.isEmpty && pendingImages.isEmpty)
      }
      .padding(.horizontal, 11)
      .padding(.vertical, 9)
      .background(palette.raised, in: RoundedRectangle(cornerRadius: 14))
      .overlay(
        RoundedRectangle(cornerRadius: 14)
          .stroke(
            isDropTargeted ? palette.signal.opacity(0.75) : palette.paper.opacity(0.1),
            lineWidth: isDropTargeted ? 1.5 : 1)
      )
      .onDrop(of: ChatImageAttachmentStore.dropContentTypes, isTargeted: $isDropTargeted) {
        providers in
        ChatImageAttachmentStore.acceptDrop(
          providers: providers,
          onURL: { url in
            attachmentError = nil
            attachImageURL(url)
          },
          onImage: { image in
            attachmentError = nil
            do {
              pendingImages.append(try imageStore.saveImage(image))
            } catch {
              attachmentError = error.localizedDescription
            }
          }
        )
      }
      if let teamError {
        Text(teamError)
          .font(.ottoMono(7))
          .foregroundStyle(palette.red)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      if let teamNotice {
        Text(teamNotice)
          .font(.ottoMono(7, weight: .bold))
          .foregroundStyle(palette.signal)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 12)
  }

  private func mentionChip(_ mention: TeamComposerMention) -> some View {
    HStack(spacing: 4) {
      Image(systemName: mention.profileID == nil ? "person.2.fill" : "at")
        .font(.system(size: 8, weight: .bold))
      Text("@\(mention.handle)")
        .lineLimit(1)
    }
    .font(.ottoMono(8, weight: .bold))
    .foregroundStyle(palette.ink)
    .padding(.horizontal, 8)
    .frame(height: 24)
    .background(palette.signal.opacity(0.92), in: Capsule())
    .overlay(Capsule().stroke(palette.ink.opacity(0.08), lineWidth: 1))
  }

  private func insertMention(_ mention: TeamComposerMention) {
    if let at = draft.lastIndex(of: "@") {
      draft = String(draft[..<at])
    }
    if !mentions.contains(where: { $0.id == mention.id }) { mentions.append(mention) }
    mentionSelection = 0
    focusToken += 1
  }

  private func moveMentionSelection(_ delta: Int) -> Bool {
    let current = choices
    guard !current.isEmpty else { return false }
    mentionSelection = (mentionSelection + delta % current.count + current.count) % current.count
    return true
  }

  private func submit(forceSend: Bool) {
    let currentChoices = choices
    if !forceSend, !currentChoices.isEmpty {
      insertMention(currentChoices[min(mentionSelection, currentChoices.count - 1)])
      return
    }
    let prose = draft.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = mentions.map { "@\($0.handle)" }.joined(separator: " ")
    let rawBase = [prefix, prose].filter { !$0.isEmpty }.joined(separator: " ")
    guard !rawBase.isEmpty || !pendingImages.isEmpty else { return }
    let text: String
    if pendingImages.isEmpty {
      text = rawBase
    } else {
      let base =
        rawBase.isEmpty
        ? "Please look at the attached image\(pendingImages.count == 1 ? "" : "s")."
        : rawBase
      text = AgentConversationBody.promptText(base, referencing: pendingImages.map(\.path))
    }
    let hasMentions = !mentions.isEmpty
    draft = ""
    mentions = []
    pendingImages.removeAll()
    attachmentError = nil
    onSubmit(text, prose, hasMentions)
  }
}
