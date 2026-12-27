import CryptoKit
import Foundation
import Testing
@testable import Shark

@MainActor
struct EngineUpdaterTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func testRelease(for contents: Data) throws -> EngineUpdater.Release {
        let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        return try EngineUpdater.Release(data: Data("""
            {"tag_name":"2026.12.12","assets":[{"name":"yt-dlp_macos","digest":"sha256:\(hash)"}]}
            """.utf8))
    }

    @Test func requiresMacAssetAndDigest() {
        for asset in [#"{"name":"yt-dlp_macos"}"#, #"{"name":"yt-dlp_macos","digest":"sha256:bad"}"#,
                      #"{"name":"yt-dlp_linux"}"#] {
            let data = Data("""
                {"tag_name":"2026.12.12","assets":[\(asset)]}
                """.utf8)
            #expect(throws: EngineUpdater.UpdateError.invalidRelease) {
                _ = try EngineUpdater.Release(data: data)
            }
        }
    }

    @Test func respectsDisabledChecksAndRecentLaunches() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "checkForUpdates")
        let updater = EngineUpdater(defaults: defaults, directory: directory)
        #expect(!updater.automaticUpdates)
        updater.updateYtDlp(automatic: true)
        #expect(!updater.isUpdating)
        defaults.set(Date().addingTimeInterval(3600), forKey: "nextYtDlpCheck")
        updater.automaticUpdates = true
        try await Task.sleep(for: .milliseconds(50))
        #expect(updater.status == nil)
        updater.automaticUpdates = false
    }

    @Test func verifiesBeforeReplacingAndPersistsRollback() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: directory)
        }
        let updater = EngineUpdater(defaults: defaults, directory: directory)
        #expect(updater.automaticUpdates)
        let installed = directory.appendingPathComponent("yt-dlp")
        let file = directory.appendingPathComponent("download")
        let previous = Data("previous".utf8)
        try previous.write(to: installed)
        let valid = Data("#!/bin/sh\necho 2026.12.12\n".utf8)
        let release = try testRelease(for: valid)
        #expect(release.url.absoluteString == "https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/yt-dlp_macos")
        try Data("incomplete".utf8).write(to: file)
        await #expect(throws: EngineUpdater.UpdateError.checksumMismatch) {
            try await updater.install(file, release: release)
        }
        #expect(try Data(contentsOf: installed) == previous)
        let wrongVersion = Data("#!/bin/sh\necho 2026.07.04\n".utf8)
        try wrongVersion.write(to: file)
        let mismatch = try testRelease(for: wrongVersion)
        await #expect(throws: EngineUpdater.UpdateError.verificationFailed) {
            try await updater.install(file, release: mismatch)
        }
        #expect(try Data(contentsOf: installed) == previous)
        try valid.write(to: file)
        try await updater.install(file, release: release)
        #expect(try Data(contentsOf: installed) == valid)
        #expect(manager.isExecutableFile(atPath: installed.path))
        updater.revertToBundled()
        #expect(!updater.hasUpdate)
        #expect(!EngineUpdater(defaults: defaults, directory: directory).automaticUpdates)
        #expect(try manager.contentsOfDirectory(atPath: directory.path).isEmpty)
    }
}
