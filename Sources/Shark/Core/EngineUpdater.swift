import AppKit
import CryptoKit

/// Обновление yt-dlp хранится в Application Support. Tools ищет его раньше
/// вложенной версии, поэтому подпись Shark и возможность отката сохраняются.
@MainActor
final class EngineUpdater: ObservableObject {
    static let shared = EngineUpdater()

    @Published private(set) var isUpdating = false
    @Published private(set) var status: String?
    @Published private(set) var failed = false

    @Published var automaticUpdates: Bool {
        didSet {
            defaults.set(automaticUpdates, forKey: Self.enabledKey)
            if automaticUpdates {
                scheduleCheck()
            } else {
                scheduled?.cancel()
                automaticCheck?.cancel()
            }
        }
    }

    private static let enabledKey = "automaticYtDlpUpdates"
    private static let nextCheckKey = "nextYtDlpCheck"
    private let defaults: UserDefaults
    private let destination: URL
    private var scheduled: Task<Void, Never>?
    private var automaticCheck: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, directory: URL = Tools.supportDirectory) {
        self.defaults = defaults
        destination = directory.appendingPathComponent("yt-dlp")
        // Уважаем ранее отключённые проверки при первом запуске новой версии.
        automaticUpdates = defaults.object(forKey: Self.enabledKey) as? Bool
            ?? defaults.object(forKey: "checkForUpdates") as? Bool ?? true
    }

    /// Проверяем и при долгой работе в строке меню. CLI таймер не запускает.
    func scheduleCheck() {
        scheduled?.cancel()
        guard automaticUpdates, !isUpdating else { return }
        let next = defaults.object(forKey: Self.nextCheckKey) as? Date ?? .distantPast
        let delay = min(next.timeIntervalSinceNow, 24 * 60 * 60)
        scheduled = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled, let self, self.automaticUpdates else { return }
            self.updateYtDlp(automatic: true)
        }
    }

    func updateYtDlp(automatic: Bool = false) {
        guard !isUpdating, !automatic || automaticUpdates else { return }
        isUpdating = true
        failed = false
        status = L("Checking for updates…")

        let task = Task {
            defer {
                automaticCheck = nil
                isUpdating = false
                scheduleCheck()
            }
            do {
                try await performUpdate()
                defaults.set(Date().addingTimeInterval(24 * 60 * 60), forKey: Self.nextCheckKey)
            } catch {
                if Task.isCancelled {
                    status = nil
                } else {
                    failed = true
                    status = error.localizedDescription
                    // Не повторяем запрос в цикле, если GitHub недоступен.
                    defaults.set(Date().addingTimeInterval(60 * 60), forKey: Self.nextCheckKey)
                }
            }
        }
        if automatic { automaticCheck = task }
    }

    private func performUpdate() async throws {
        let endpoint = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!
        let (data, response) = try await URLSession.shared.data(from: endpoint)
        try Self.validate(response)
        let release = try Release(data: data)
        try Task.checkCancellation()
        let current = await Tools.version(of: .ytdlp)
        try Task.checkCancellation()
        if let current, !AppUpdater.isNewer(release.version, than: current) {
            status = String(format: L("yt-dlp is up to date (%@)"), current)
            return
        }

        status = L("Downloading…")
        let (file, download) = try await URLSession.shared.download(from: release.url)
        defer { try? FileManager.default.removeItem(at: file) }
        try Self.validate(download)
        status = L("Verifying…")
        try await install(file, release: release)
        status = String(format: L("Updated to %@"), release.version)
    }

    private static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw UpdateError.invalidRelease }
        guard http.statusCode == 200 else { throw UpdateError.badResponse(http.statusCode) }
    }

    /// Привязываем файл и его SHA-256 к одному выпуску, даже если latest
    /// успеет смениться между проверкой и скачиванием.
    struct Release: Sendable {
        let version: String
        let digest: String
        let url: URL

        init(data: Data) throws {
            struct Metadata: Decodable {
                struct Asset: Decodable {
                    let name: String
                    let digest: String?
                }
                let tag_name: String
                let assets: [Asset]
            }
            guard let metadata = try? JSONDecoder().decode(Metadata.self, from: data),
                  metadata.tag_name.wholeMatch(of: /[0-9]{4}\.[0-9]{2}\.[0-9]{2}(\.[0-9]+)?/) != nil,
                  let digest = metadata.assets.first(where: { $0.name == "yt-dlp_macos" })?.digest,
                  digest.wholeMatch(of: /sha256:[0-9a-f]{64}/) != nil else {
                throw UpdateError.invalidRelease
            }
            version = metadata.tag_name
            self.digest = digest
            url = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/download/\(version)/yt-dlp_macos")!
        }

        nonisolated func verify(_ file: URL) async throws {
            let hash = SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe))
            guard digest == "sha256:" + hash.map({ String(format: "%02x", $0) }).joined() else {
                throw UpdateError.checksumMismatch
            }
        }
    }

    func install(_ file: URL, release: Release) async throws {
        let manager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".yt-dlp-\(UUID().uuidString)")
        try manager.moveItem(at: file, to: staging)
        defer { try? manager.removeItem(at: staging) }

        try await release.verify(staging)
        try Task.checkCancellation()
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staging.path)
        let check = try await ProcessRunner.capture(staging, ["--version"])
        guard check.ok, check.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == release.version else {
            throw UpdateError.verificationFailed
        }

        // Оба пути на одном томе. У работающей загрузки остаётся прежний
        // исполняемый файл, а следующая сразу увидит новый.
        try Task.checkCancellation()
        guard rename(staging.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func revertToBundled() {
        guard !isUpdating else { return }
        do {
            try FileManager.default.removeItem(at: destination)
            automaticUpdates = false
            status = L("Reverted to the bundled version")
            failed = false
        } catch {
            status = error.localizedDescription
            failed = true
        }
    }

    var hasUpdate: Bool { FileManager.default.fileExists(atPath: destination.path) }

    enum UpdateError: LocalizedError, Equatable {
        case badResponse(Int)
        case invalidRelease
        case checksumMismatch
        case verificationFailed

        var errorDescription: String? {
            switch self {
            case .badResponse(let code):
                return String(format: L("Download failed (HTTP %@)"), "\(code)")
            case .invalidRelease:
                return L("GitHub returned an unexpected answer.")
            case .checksumMismatch:
                return L("The yt-dlp checksum did not match. The update was discarded.")
            case .verificationFailed:
                return L("The downloaded file does not run — the update was not applied.")
            }
        }
    }
}
