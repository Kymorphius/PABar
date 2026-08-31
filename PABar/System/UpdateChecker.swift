import AppKit
import Foundation

struct AppUpdateRelease: Equatable, Identifiable, Sendable {
    let version: String
    let build: Int
    let minimumSystemVersion: String
    let publishedAt: Date?
    let downloadURL: URL
    let releaseNotesURL: URL?
    let releaseNotes: [String]

    var id: String { "\(version)-\(build)" }

    var supportsCurrentSystem: Bool {
        guard let requiredVersion = OperatingSystemVersion(minimumSystemVersion) else {
            return true
        }
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(requiredVersion)
    }
}

@MainActor
final class UpdateChecker: ObservableObject {
    enum Result: Equatable {
        case idle
        case upToDate
        case updateAvailable(AppUpdateRelease)
        case failed(String)
    }

    @Published private(set) var result: Result = .idle
    @Published private(set) var isChecking = false
    @Published private(set) var lastCheckedAt: Date?
    @Published var automaticallyChecksForUpdates: Bool {
        didSet {
            guard automaticallyChecksForUpdates != oldValue else { return }
            defaults.set(automaticallyChecksForUpdates, forKey: Keys.automaticChecks)
            configureAutomaticSchedule()
        }
    }

    let currentVersion: String
    let currentBuild: Int

    var hasAvailableUpdate: Bool {
        if case .updateAvailable = result { return true }
        return false
    }

    private struct Manifest: Codable, Sendable {
        let schemaVersion: Int
        let bundleIdentifier: String
        let version: String
        let build: Int
        let minimumSystemVersion: String
        let publishedAt: Date?
        let downloadURL: URL
        let releaseNotesURL: URL?
        let releaseNotes: [String]

        enum CodingKeys: String, CodingKey {
            case schemaVersion
            case bundleIdentifier
            case version
            case build
            case minimumSystemVersion
            case publishedAt
            case downloadURL
            case releaseNotesURL
            case releaseNotes
        }

        init(
            schemaVersion: Int,
            bundleIdentifier: String,
            version: String,
            build: Int,
            minimumSystemVersion: String,
            publishedAt: Date?,
            downloadURL: URL,
            releaseNotesURL: URL?,
            releaseNotes: [String]
        ) {
            self.schemaVersion = schemaVersion
            self.bundleIdentifier = bundleIdentifier
            self.version = version
            self.build = build
            self.minimumSystemVersion = minimumSystemVersion
            self.publishedAt = publishedAt
            self.downloadURL = downloadURL
            self.releaseNotesURL = releaseNotesURL
            self.releaseNotes = releaseNotes
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
            version = try container.decode(String.self, forKey: .version)
            build = try container.decode(Int.self, forKey: .build)
            minimumSystemVersion = try container.decode(
                String.self,
                forKey: .minimumSystemVersion
            )
            publishedAt = try container.decodeIfPresent(Date.self, forKey: .publishedAt)
            downloadURL = try container.decode(URL.self, forKey: .downloadURL)
            releaseNotesURL = try container.decodeIfPresent(URL.self, forKey: .releaseNotesURL)
            releaseNotes = try container.decodeIfPresent(
                [String].self,
                forKey: .releaseNotes
            ) ?? []
        }

        var release: AppUpdateRelease {
            AppUpdateRelease(
                version: version,
                build: build,
                minimumSystemVersion: minimumSystemVersion,
                publishedAt: publishedAt,
                downloadURL: downloadURL,
                releaseNotesURL: releaseNotesURL,
                releaseNotes: releaseNotes
            )
        }
    }

    private struct GitHubRelease: Decodable, Sendable {
        struct Asset: Decodable, Sendable {
            let name: String
            let browserDownloadURL: URL

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }

        let tagName: String
        let body: String?
        let publishedAt: Date?
        let htmlURL: URL
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body
            case publishedAt = "published_at"
            case htmlURL = "html_url"
            case assets
        }
    }

    private enum FetchOutcome: Sendable {
        case success(Manifest)
        case failure(String)
    }

    private enum Keys {
        static let automaticChecks = "PABar.Updates.AutomaticChecks"
        static let lastCheckedAt = "PABar.Updates.LastCheckedAt"
        static let cachedManifest = "PABar.Updates.CachedGitHubRelease.v2"
    }

    private static let automaticCheckInterval: TimeInterval = 24 * 60 * 60
    private static let schedulePollInterval: TimeInterval = 6 * 60 * 60
    private static let maximumManifestSize = 256 * 1_024

    private let defaults: UserDefaults
    private let bundle: Bundle
    private var hasStarted = false
    private var automaticScheduleTask: Task<Void, Never>?
    private var activeCheckTask: Task<FetchOutcome, Never>?
    private var activeCheckGeneration: UUID?

    init(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        self.bundle = bundle
        self.defaults = defaults
        currentVersion = bundle.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "0"
        currentBuild = Int(
            bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        ) ?? 0
        automaticallyChecksForUpdates = defaults.object(
            forKey: Keys.automaticChecks
        ) as? Bool ?? true
        if defaults.object(forKey: Keys.lastCheckedAt) != nil {
            lastCheckedAt = Date(
                timeIntervalSince1970: defaults.double(forKey: Keys.lastCheckedAt)
            )
        }
        if lastCheckedAt != nil,
           let cachedData = defaults.data(forKey: Keys.cachedManifest),
           let cachedManifest = Self.decodeManifest(cachedData),
           Self.isValid(
            cachedManifest,
            expectedBundleIdentifier: bundle.bundleIdentifier
                ?? "dev.polarisatlas.pabar"
           ) {
            if Self.isNewer(
                remoteVersion: cachedManifest.version,
                remoteBuild: cachedManifest.build,
                thanVersion: currentVersion,
                build: currentBuild
            ) {
                result = .updateAvailable(cachedManifest.release)
            } else {
                result = .upToDate
            }
        }
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        configureAutomaticSchedule()
    }

    func stop() {
        hasStarted = false
        automaticScheduleTask?.cancel()
        automaticScheduleTask = nil
        activeCheckGeneration = nil
        activeCheckTask?.cancel()
        activeCheckTask = nil
        isChecking = false
    }

    func checkNow() async {
        await performCheck(userInitiated: true)
    }

    func openDownload(for release: AppUpdateRelease) {
        guard release.downloadURL.scheme?.lowercased() == "https" else { return }
        NSWorkspace.shared.open(release.downloadURL)
    }

    func openReleaseNotes(for release: AppUpdateRelease) {
        guard let url = release.releaseNotesURL,
              url.scheme?.lowercased() == "https"
        else { return }
        NSWorkspace.shared.open(url)
    }

    private func configureAutomaticSchedule() {
        automaticScheduleTask?.cancel()
        automaticScheduleTask = nil
        guard hasStarted, automaticallyChecksForUpdates else { return }

        automaticScheduleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.checkAutomaticallyIfNeeded()

            while !Task.isCancelled {
                do {
                    try await Task.sleep(
                        for: .seconds(Self.schedulePollInterval)
                    )
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self.checkAutomaticallyIfNeeded()
            }
        }
    }

    private func checkAutomaticallyIfNeeded() async {
        guard automaticallyChecksForUpdates else { return }
        if result != .idle,
           let lastCheckedAt,
           Date().timeIntervalSince(lastCheckedAt) < Self.automaticCheckInterval {
            return
        }
        await performCheck(userInitiated: false)
    }

    private func performCheck(userInitiated: Bool) async {
        guard activeCheckTask == nil else { return }
        guard let manifestURL else {
            if userInitiated {
                result = .failed("更新地址无效，请重新安装 PABar。")
            }
            return
        }

        isChecking = true
        let generation = UUID()
        activeCheckGeneration = generation
        let expectedBundleIdentifier = bundle.bundleIdentifier
            ?? "dev.polarisatlas.pabar"
        let minimumSystemVersion = bundle.object(
            forInfoDictionaryKey: "LSMinimumSystemVersion"
        ) as? String ?? "14.0"
        let task = Task {
            await Self.fetchManifest(
                from: manifestURL,
                expectedBundleIdentifier: expectedBundleIdentifier,
                minimumSystemVersion: minimumSystemVersion
            )
        }
        activeCheckTask = task
        let outcome = await task.value

        guard activeCheckGeneration == generation else { return }
        activeCheckGeneration = nil
        activeCheckTask = nil
        isChecking = false

        switch outcome {
        case .success(let manifest):
            let checkedAt = Date()
            lastCheckedAt = checkedAt
            defaults.set(checkedAt.timeIntervalSince1970, forKey: Keys.lastCheckedAt)
            if let cachedData = Self.encodeManifest(manifest) {
                defaults.set(cachedData, forKey: Keys.cachedManifest)
            }
            if Self.isNewer(
                remoteVersion: manifest.version,
                remoteBuild: manifest.build,
                thanVersion: currentVersion,
                build: currentBuild
            ) {
                result = .updateAvailable(manifest.release)
            } else {
                result = .upToDate
            }

        case .failure(let message):
            if userInitiated || result == .idle {
                result = .failed(message)
            }
        }
    }

    private var manifestURL: URL? {
#if DEBUG
        if let override = ProcessInfo.processInfo.environment[
            "PABAR_GITHUB_RELEASE_URL"
        ], let url = URL(string: override) {
            return url
        }
#endif
        guard let value = bundle.object(
            forInfoDictionaryKey: "PABarGitHubLatestReleaseURL"
        ) as? String else { return nil }
        return URL(string: value)
    }

    private static func fetchManifest(
        from url: URL,
        expectedBundleIdentifier: String,
        minimumSystemVersion: String
    ) async -> FetchOutcome {
        let isAllowedURL: Bool
#if DEBUG
        isAllowedURL = url.scheme?.lowercased() == "https"
            || url.host == "127.0.0.1"
            || url.host == "localhost"
#else
        isAllowedURL = url.scheme?.lowercased() == "https"
#endif
        guard isAllowedURL else {
            return .failure("更新地址不安全，请重新安装 PABar。")
        }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(
            "PABar/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")",
            forHTTPHeaderField: "User-Agent"
        )

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                return .failure("更新服务器返回了无法识别的响应。")
            }
            guard httpResponse.statusCode == 200 else {
                return .failure("更新服务器暂时不可用（\(httpResponse.statusCode)）。")
            }
            guard data.count <= maximumManifestSize else {
                return .failure("更新信息大小异常，请稍后重试。")
            }

            guard let githubRelease = decodeGitHubRelease(data),
                  let manifest = manifest(
                    from: githubRelease,
                    bundleIdentifier: expectedBundleIdentifier,
                    minimumSystemVersion: minimumSystemVersion
                  )
            else {
                return .failure("GitHub Release 中没有可下载的 DMG 或 ZIP。")
            }

            guard isValid(
                manifest,
                expectedBundleIdentifier: expectedBundleIdentifier
            ) else {
                return .failure("更新信息未通过校验，请稍后重试。")
            }
            return .success(manifest)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return .failure("当前没有可用网络，请联网后重试。")
            case .timedOut:
                return .failure("检查更新超时，请稍后重试。")
            default:
                return .failure("无法连接更新服务器，请稍后重试。")
            }
        } catch {
            return .failure("检查更新失败，请稍后重试。")
        }
    }

    private static func decodeManifest(_ data: Data) -> Manifest? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Manifest.self, from: data)
    }

    private static func decodeGitHubRelease(_ data: Data) -> GitHubRelease? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(GitHubRelease.self, from: data)
    }

    private static func manifest(
        from release: GitHubRelease,
        bundleIdentifier: String,
        minimumSystemVersion: String
    ) -> Manifest? {
        guard let parsedTag = parseReleaseTag(release.tagName) else { return nil }
        let preferredAsset = release.assets.first {
            $0.name.lowercased().hasSuffix(".dmg")
        } ?? release.assets.first {
            $0.name.lowercased().hasSuffix(".zip")
        }
        guard let preferredAsset else { return nil }

        return Manifest(
            schemaVersion: 1,
            bundleIdentifier: bundleIdentifier,
            version: parsedTag.version,
            build: parsedTag.build,
            minimumSystemVersion: minimumSystemVersion,
            publishedAt: release.publishedAt,
            downloadURL: preferredAsset.browserDownloadURL,
            releaseNotesURL: release.htmlURL,
            releaseNotes: releaseNotes(from: release.body)
        )
    }

    private static func parseReleaseTag(_ tag: String) -> (version: String, build: Int)? {
        var normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.first?.lowercased() == "v" {
            normalized.removeFirst()
        }

        let pieces = normalized.split(separator: "+", maxSplits: 1).map(String.init)
        let version = pieces[0]
        guard SemanticVersion(version) != nil else { return nil }

        let build: Int
        if pieces.count == 2 {
            let buildText = pieces[1]
                .lowercased()
                .replacingOccurrences(of: "build.", with: "")
                .replacingOccurrences(of: "build", with: "")
            guard let parsedBuild = Int(buildText), parsedBuild > 0 else { return nil }
            build = parsedBuild
        } else {
            build = 1
        }
        return (version, build)
    }

    private static func releaseNotes(from body: String?) -> [String] {
        guard let body else { return [] }
        return body
            .split(whereSeparator: \.isNewline)
            .map { line in
                var note = line.trimmingCharacters(in: .whitespacesAndNewlines)
                for prefix in ["- ", "* ", "+ "] where note.hasPrefix(prefix) {
                    note.removeFirst(prefix.count)
                    break
                }
                return note
            }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .prefix(20)
            .map { $0 }
    }

    private static func encodeManifest(_ manifest: Manifest) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(manifest)
    }

    private static func isValid(
        _ manifest: Manifest,
        expectedBundleIdentifier: String
    ) -> Bool {
        manifest.schemaVersion == 1
            && manifest.bundleIdentifier == expectedBundleIdentifier
            && !manifest.version.trimmingCharacters(
                in: .whitespacesAndNewlines
            ).isEmpty
            && manifest.build > 0
            && OperatingSystemVersion(manifest.minimumSystemVersion) != nil
            && manifest.downloadURL.scheme?.lowercased() == "https"
            && manifest.downloadURL.host != nil
            && (
                manifest.releaseNotesURL == nil
                    || (
                        manifest.releaseNotesURL?.scheme?.lowercased() == "https"
                            && manifest.releaseNotesURL?.host != nil
                    )
            )
    }

    private static func isNewer(
        remoteVersion: String,
        remoteBuild: Int,
        thanVersion currentVersion: String,
        build currentBuild: Int
    ) -> Bool {
        if let remote = SemanticVersion(remoteVersion),
           let current = SemanticVersion(currentVersion) {
            if remote != current { return remote > current }
            return remoteBuild > currentBuild
        }

        let comparison = remoteVersion.compare(
            currentVersion,
            options: [.numeric, .caseInsensitive]
        )
        if comparison != .orderedSame {
            return comparison == .orderedDescending
        }
        return remoteBuild > currentBuild
    }
}

private struct SemanticVersion: Comparable {
    private enum Identifier: Equatable {
        case number(Int)
        case text(String)
    }

    private let core: [Int]
    private let prerelease: [Identifier]?

    init?(_ value: String) {
        var normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.first?.lowercased() == "v" {
            normalized.removeFirst()
        }
        normalized = normalized.split(separator: "+", maxSplits: 1).first.map(String.init) ?? normalized
        let pieces = normalized.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let coreParts = pieces[0].split(separator: ".", omittingEmptySubsequences: false)
        guard !coreParts.isEmpty else { return nil }

        var parsedCore: [Int] = []
        for part in coreParts {
            guard !part.isEmpty, let number = Int(part), number >= 0 else { return nil }
            parsedCore.append(number)
        }
        core = parsedCore

        if pieces.count == 1 {
            prerelease = nil
        } else {
            let identifiers = pieces[1].split(separator: ".", omittingEmptySubsequences: false)
            guard !identifiers.isEmpty, identifiers.allSatisfy({ !$0.isEmpty }) else {
                return nil
            }
            prerelease = identifiers.map { identifier in
                if let number = Int(identifier), number >= 0 {
                    return .number(number)
                }
                return .text(identifier.lowercased())
            }
        }
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        let count = max(lhs.core.count, rhs.core.count)
        for index in 0..<count {
            let left = index < lhs.core.count ? lhs.core[index] : 0
            let right = index < rhs.core.count ? rhs.core[index] : 0
            if left != right { return left < right }
        }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (.some, nil):
            return true
        case (nil, .some):
            return false
        case (.some(let left), .some(let right)):
            for index in 0..<min(left.count, right.count) {
                if left[index] == right[index] { continue }
                switch (left[index], right[index]) {
                case (.number(let lhs), .number(let rhs)):
                    return lhs < rhs
                case (.number, .text):
                    return true
                case (.text, .number):
                    return false
                case (.text(let lhs), .text(let rhs)):
                    return lhs < rhs
                }
            }
            return left.count < right.count
        }
    }
}

private extension OperatingSystemVersion {
    init?(_ value: String) {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              let major = Int(parts[0]),
              major >= 0
        else { return nil }

        let minor: Int
        let patch: Int
        if parts.count > 1 {
            guard let parsedMinor = Int(parts[1]), parsedMinor >= 0 else { return nil }
            minor = parsedMinor
        } else {
            minor = 0
        }
        if parts.count > 2 {
            guard let parsedPatch = Int(parts[2]), parsedPatch >= 0 else { return nil }
            patch = parsedPatch
        } else {
            patch = 0
        }

        self.init(majorVersion: major, minorVersion: minor, patchVersion: patch)
    }
}
