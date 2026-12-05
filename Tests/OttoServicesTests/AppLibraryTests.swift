import Foundation
import Testing

@testable import OttoServices

@Suite("Apps library: links, recipes and catalogs")
struct AppLibraryTests {
  @Test(
    "GitHub and Hugging Face links parse to trusted parts",
    arguments: [
      (
        "https://github.com/comfyanonymous/ComfyUI", AppSource.github, AppRepositoryKind.repository,
        "comfyanonymous/ComfyUI"
      ),
      ("https://github.com/owner/repo.git", .github, .repository, "owner/repo"),
      ("github.com/owner/repo/tree/main/src", .github, .repository, "owner/repo"),
      ("owner/repo", .github, .repository, "owner/repo"),
      (
        "https://huggingface.co/Wan-AI/Wan2.2-TI2V-5B", .huggingFace, .model,
        "Wan-AI/Wan2.2-TI2V-5B"
      ),
      ("hf.co/black-forest-labs/FLUX.1-dev", .huggingFace, .model, "black-forest-labs/FLUX.1-dev"),
      ("https://huggingface.co/spaces/owner/demo", .huggingFace, .space, "owner/demo"),
      ("hf:owner/model", .huggingFace, .model, "owner/model"),
    ])
  func parsesLinks(link: String, source: AppSource, kind: AppRepositoryKind, fullName: String)
    throws
  {
    let reference = try #require(AppReference.parse(link))
    #expect(reference.source == source)
    #expect(reference.kind == kind)
    #expect(reference.fullName == fullName)
  }

  @Test(
    "Other hosts, credentials, odd characters and non-repository pages are refused",
    arguments: [
      "", "https://gitlab.com/owner/repo", "https://user:pass@github.com/owner/repo",
      "https://github.com/owner", "https://github.com/../etc", "https://github.com/owner/re po",
      "https://huggingface.co/datasets/owner/data", "file:///etc/passwd",
      "https://github.com:8443/owner/repo", "owner/repo;rm -rf", "-owner/repo",
      "https://evilgithub.com/owner/repo",
    ])
  func refusesBadLinks(link: String) {
    #expect(AppReference.parse(link) == nil)
  }

  @Test("Clone and web URLs are rebuilt from parts, and slugs are folder-safe")
  func urlsAndSlugs() throws {
    let github = try #require(AppReference.parse("https://github.com/Owner/My.Repo"))
    #expect(github.cloneURL.absoluteString == "https://github.com/Owner/My.Repo.git")
    #expect(github.slug == "github-owner-my-repo")
    let space = try #require(AppReference.parse("https://huggingface.co/spaces/a/b"))
    #expect(space.cloneURL.absoluteString == "https://huggingface.co/spaces/a/b")
    #expect(space.slug == "hf-space-a-b")
  }

  @Test("Pipeline tags and topics map to image, video and voice")
  func capabilities() {
    #expect(AppCapability.infer(pipelineTag: "text-to-video", topics: []) == .videoGeneration)
    #expect(AppCapability.infer(pipelineTag: nil, topics: ["Stable-Diffusion"]) == .imageGeneration)
    #expect(AppCapability.infer(pipelineTag: "text-to-speech", topics: []) == .voice)
    #expect(AppCapability.infer(pipelineTag: nil, topics: ["cli", "productivity"]) == .tool)
  }

  @Test("Run recipes come from the repository's files")
  func recipes() throws {
    let repo = try #require(AppReference.parse("owner/repo"))
    let node = AppRunRecipe.detect(
      reference: repo, files: ["package.json", "README.md"],
      packageJSON: Data(#"{"scripts":{"dev":"vite"}}"#.utf8))
    #expect(node.kind == .node)
    #expect(node.setup == ["npm install"])
    #expect(node.run == "npm run dev")

    let python = AppRunRecipe.detect(reference: repo, files: ["requirements.txt", "app.py"])
    #expect(python.kind == .python)
    #expect(python.run == ".venv/bin/python app.py")

    #expect(AppRunRecipe.detect(reference: repo, files: ["Dockerfile"]).kind == .docker)
    #expect(AppRunRecipe.detect(reference: repo, files: ["README.md"]).kind == .unknown)

    let model = try #require(AppReference.parse("hf:owner/model"))
    let weights = AppRunRecipe.detect(
      reference: model, files: ["model_index.json"], capability: .imageGeneration)
    #expect(weights.kind == .huggingFaceModel)
    #expect(weights.notes.contains("diffusers"))
  }

  @Test("GitHub and Hugging Face responses parse into candidates")
  func catalogParsing() throws {
    let search = Data(
      #"""
      {"items":[
        {"full_name":"a/flux-ui","name":"flux-ui","description":"Make images","stargazers_count":900,
         "topics":["text-to-image"],"license":{"spdx_id":"MIT"}},
        {"full_name":"bad host/../x","name":"x"}
      ]}
      """#.utf8)
    let candidates = try AppCatalogClient.parseGitHubSearch(search)
    #expect(candidates.count == 1)
    #expect(candidates[0].metadata.capability == .imageGeneration)
    #expect(candidates[0].metadata.license == "MIT")
    #expect(candidates[0].metadata.popularity == 900)

    let models = Data(
      #"""
      [{"id":"Wan-AI/Wan2.2-TI2V-5B","likes":1111,"pipeline_tag":"text-to-video",
        "library_name":"diffusers","tags":["diffusers","text-to-video","license:apache-2.0"]}]
      """#.utf8)
    let hf = try AppCatalogClient.parseHuggingFaceList(models)
    #expect(hf.first?.reference.fullName == "Wan-AI/Wan2.2-TI2V-5B")
    #expect(hf.first?.metadata.capability == .videoGeneration)
    #expect(hf.first?.metadata.license == "apache-2.0")
    #expect(hf.first?.metadata.summary == "Text To Video model for diffusers")
  }

  @Test("Explore merges both sources and survives one being down")
  func exploreMerges() async throws {
    let client = AppCatalogClient(fetch: { url in
      if url.host == "api.github.com" { throw AppCatalogError.rateLimited("GitHub") }
      return Data(#"[{"id":"o/m","likes":3,"tags":[]}]"#.utf8)
    })
    let results = try await client.explore(.trending)
    #expect(results.map(\.reference.fullName) == ["o/m"])

    let down = AppCatalogClient(fetch: { _ in throw AppCatalogError.rateLimited("GitHub") })
    await #expect(throws: AppCatalogError.self) { try await down.explore(.video) }
  }

  @Test("Replacements need the same capability and clearly more popularity")
  func replacements() throws {
    let old = InstalledApp(
      reference: try #require(AppReference.parse("a/old-video")),
      metadata: AppMetadata(displayName: "old", popularity: 200, capability: .videoGeneration),
      status: .ready)
    let tool = InstalledApp(
      reference: try #require(AppReference.parse("a/tool")),
      metadata: AppMetadata(displayName: "tool", popularity: 1, capability: .tool), status: .ready)
    func candidate(_ name: String, _ stars: Int, _ capability: AppCapability) -> AppCandidate {
      AppCandidate(
        reference: AppReference.parse("b/\(name)")!,
        metadata: AppMetadata(displayName: name, popularity: stars, capability: capability))
    }
    let suggestions = AppReplacement.suggestions(
      installed: [old, tool],
      trending: [
        candidate("close", 350, .videoGeneration), candidate("best", 5000, .videoGeneration),
        candidate("image", 90000, .imageGeneration), candidate("other-tool", 90000, .tool),
      ])
    #expect(suggestions.count == 1)
    #expect(suggestions.first?.installed == old.id)
    #expect(suggestions.first?.candidate.metadata.displayName == "best")
  }

  @Test("git is started with hooks, submodules, symlinks, other protocols and LFS switched off")
  func cloneHardening() {
    let arguments = AppRepositoryCloner.arguments(
      source: URL(string: "https://github.com/a/b.git")!,
      destination: URL(fileURLWithPath: "/tmp/apps/x/repo"))
    #expect(arguments.contains("core.hooksPath=/dev/null"))
    #expect(arguments.contains("core.symlinks=false"))
    #expect(arguments.contains("protocol.allow=never"))
    #expect(arguments.contains("--no-recurse-submodules"))
    #expect(arguments.suffix(3) == ["--", "https://github.com/a/b.git", "/tmp/apps/x/repo"])
    #expect(AppRepositoryCloner.environment["GIT_LFS_SKIP_SMUDGE"] == "1")
    #expect(AppRepositoryCloner.environment["GIT_CONFIG_GLOBAL"] == "/dev/null")
    #expect(AppRepositoryCloner.environment["GIT_TERMINAL_PROMPT"] == "0")
  }

  @Test("The live cloner refuses hosts other than GitHub and Hugging Face")
  func liveClonerHosts() async {
    await #expect(throws: AppCloneError.self) {
      try await AppRepositoryCloner.liveClone(
        URL(string: "https://example.com/a/b.git")!, URL(fileURLWithPath: "/tmp/never"))
    }
  }
}

/// A workspace whose app downloads are fake: the "clone" writes the given files.
@MainActor
struct AppWorkspace {
  let root = FileManager.default.temporaryDirectory.appending(path: "otto-apps-\(UUID())")

  static let firstCommit = String(repeating: "a", count: 40)

  static func cloner(
    files: [String: String], fail: Bool = false, commit: String = firstCommit
  ) -> AppRepositoryCloner {
    AppRepositoryCloner { _, destination in
      if fail { throw AppCloneError.failed("fatal: repository not found") }
      let git = destination.appending(path: ".git/refs/heads")
      try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
      try Data("ref: refs/heads/main\n".utf8).write(to: destination.appending(path: ".git/HEAD"))
      try Data("\(commit)\n".utf8).write(to: git.appending(path: "main"))
      for (name, text) in files {
        try Data(text.utf8).write(to: destination.appending(path: name))
      }
    }
  }

  static let catalog = AppCatalogClient(fetch: { url in
    if url.host == "api.github.com" {
      return Data(
        #"{"full_name":"acme/painter","name":"painter","description":"Paints pictures","stargazers_count":42,"topics":["text-to-image"]}"#
          .utf8)
    }
    throw AppCatalogError.unavailable("test")
  })

  /// Approvals live outside the space in real use; here they get their own temporary folder.
  var approvals: URL { root.appending(path: "approvals-outside-space") }

  func store(
    files: [String: String] = ["package.json": #"{"scripts":{"start":"node x"}}"#],
    fail: Bool = false, commit: String = firstCommit
  ) -> AppLibraryStore {
    AppLibraryStore(
      workspacePath: root.path, catalog: Self.catalog,
      cloner: Self.cloner(files: files, fail: fail, commit: commit), approvalsDirectory: approvals)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}

@MainActor
@Suite("Apps library store")
struct AppLibraryStoreTests {
  @Test("Adding downloads into the app's own folder, unapproved, and is saved")
  func addSaveReload() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let store = workspace.store()
    let app = try await store.add(link: "https://github.com/acme/painter")
    #expect(app.status == .ready)
    #expect(app.runApproved == false)
    #expect(app.metadata.summary == "Paints pictures")
    #expect(app.metadata.capability == .imageGeneration)
    #expect(app.recipe?.run == "npm start")
    let folder = store.folder(of: app)
    #expect(folder.path.hasPrefix(workspace.root.appending(path: ".otto/apps").path))
    #expect(FileManager.default.fileExists(atPath: folder.appending(path: "package.json").path))

    await #expect(throws: AppLibraryStore.AppError.alreadyAdded("painter")) {
      try await store.add(link: "acme/painter")
    }

    let reloaded = workspace.store()
    #expect(reloaded.apps.map(\.id) == [app.id])
    #expect(reloaded.app(named: "acme/painter")?.id == app.id)
    #expect(reloaded.app(named: "painter")?.id == app.id)
  }

  @Test("A failed download is listed with the reason and can be retried; retries reset approval")
  func failureAndRetry() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let failing = workspace.store(fail: true)
    let failed = try await failing.add(link: "acme/painter")
    #expect(failed.status == .failed)
    #expect(failed.statusMessage?.contains("repository not found") == true)

    let working = workspace.store()
    let retried = try await working.add(link: "acme/painter")
    #expect(retried.status == .ready)
    try working.setRunApproved(true, for: retried.id)
    #expect(working.app(id: retried.id)?.runApproved == true)
    #expect(working.app(id: retried.id)?.approvedAt != nil)
  }

  @Test("A download cut off by quitting reads as failed on the next launch")
  func interruptedDownload() throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let file = workspace.root.appending(path: ".otto/apps/apps.json")
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let app = InstalledApp(
      reference: AppReference.parse("acme/painter")!,
      metadata: AppMetadata(displayName: "painter"), status: .downloading)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    struct Saved: Encodable {
      var schemaVersion = 1
      var apps: [InstalledApp]
    }
    try encoder.encode(Saved(apps: [app])).write(to: file)
    let store = workspace.store()
    #expect(store.apps.first?.status == .failed)
    #expect(store.apps.first?.statusMessage?.contains("interrupted") == true)
  }

  @Test("Removing deletes only that app's folder")
  func remove() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let store = workspace.store()
    let app = try await store.add(link: "acme/painter")
    let other = try await store.add(link: "acme/other")
    let freed = try await store.remove(app.id)
    #expect(freed > 0)
    #expect(store.apps.map(\.id) == [other.id])
    #expect(!FileManager.default.fileExists(atPath: store.folder(of: app).path))
    #expect(FileManager.default.fileExists(atPath: store.folder(of: other).path))
    await #expect(throws: AppLibraryStore.AppError.self) { try await store.remove(app.id) }
  }

  @Test("Swapping keeps the old app when the new download fails")
  func swapKeepsOldOnFailure() async throws {
    let workspace = AppWorkspace()
    defer { workspace.remove() }
    let store = workspace.store()
    let old = try await store.add(link: "acme/painter")
    let replacement = AppReplacement(
      installed: old.id,
      candidate: AppCandidate(
        reference: AppReference.parse("acme/better")!,
        metadata: AppMetadata(displayName: "better", popularity: 9000)))
    let failing = workspace.store(fail: true)
    _ = try await failing.swap(replacement)
    #expect(failing.app(id: old.id) != nil)

    let working = workspace.store()
    let added = try await working.swap(replacement)
    #expect(added.status == .ready)
    #expect(working.app(id: old.id) == nil)
  }
}
