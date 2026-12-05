import Foundation
import Testing

@testable import OttoSecurity

@Suite("Development secrets file")
struct DevelopmentSecretFileTests {
  @Test func aChosenFileOrTheEnvironmentOverrideKeepsSecretsOutOfTheRealFile() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "dev-secrets-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let service = "io.openotto.test.\(UUID().uuidString)"

    let chosen = folder.appending(path: "chosen.json")
    let store = DevelopmentFileSecretStore(service: service, fileURL: chosen)
    try await store.set("value-1", for: "key")
    #expect(try await store.value(for: "key") == "value-1")
    #expect(FileManager.default.fileExists(atPath: chosen.path))

    // A helper process sees the same file through the environment variable.
    let viaEnvironment = DevelopmentFileSecretStore(
      service: service,
      environment: [DevelopmentFileSecretStore.fileEnvironmentKey: chosen.path])
    #expect(try await viaEnvironment.value(for: "key") == "value-1")

    let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      .first!.appending(path: "Otto/dev-secrets.json")
    if let data = try? Data(contentsOf: real) {
      #expect(!String(decoding: data, as: UTF8.self).contains(service))
    }
  }

  @Test func testRunsNeverUseTheRealSecretsFileOrTheKeychain() async throws {
    let real = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
      .first!.appending(path: "Otto/dev-secrets.json")
    // This very process is a test runner, so a default store must stay away from the real file.
    let store = DevelopmentFileSecretStore(service: "io.openotto.test.\(UUID().uuidString)")
    #expect(store.file.standardizedFileURL != real.standardizedFileURL)
    #expect(store.file.path.hasPrefix(FileManager.default.temporaryDirectory.path))

    #expect(DevelopmentFileSecretStore.isTestRunner(environment: [:], processName: "xctest"))
    #expect(
      DevelopmentFileSecretStore.isTestRunner(
        environment: [:], processName: "swiftpm-testing-helper"))
    #expect(
      DevelopmentFileSecretStore.isTestRunner(environment: [:], processName: "OttoPackageTests"))
    #expect(
      DevelopmentFileSecretStore.isTestRunner(
        environment: ["XCTestConfigurationFilePath": "/tmp/x"], processName: "Otto"))
    #expect(!DevelopmentFileSecretStore.isTestRunner(environment: [:], processName: "Otto"))
    let app = DevelopmentFileSecretStore(environment: [:], processName: "Otto")
    #expect(app.file.standardizedFileURL == real.standardizedFileURL)
  }
}
