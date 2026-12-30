import Foundation

public struct SemVer: Comparable, Equatable, Sendable, CustomStringConvertible {
    public let major: Int, minor: Int, patch: Int
    public var description: String { "\(major).\(minor).\(patch)" }
    public init(major: Int, minor: Int, patch: Int) { (self.major, self.minor, self.patch) = (major, minor, patch) }

    public init?(_ raw: String) {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = (s.first == "v" || s.first == "V") ? s.dropFirst() : Substring(s)
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        let nums = parts.compactMap {
            (!$0.isEmpty && ($0 == "0" || $0.first != "0") && $0.allSatisfy { $0 >= "0" && $0 <= "9" }) ? Int($0) : nil
        }
        guard parts.count == 3, nums.count == 3 else { return nil }
        self.init(major: nums[0], minor: nums[1], patch: nums[2])
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

public struct AvailableUpdate: Equatable, Sendable {
    public let version: SemVer
    public let url: URL
    public let archiveURL: URL?
    public let signatureURL: URL?

    public var canSelfUpdate: Bool { archiveURL != nil && signatureURL != nil }

    public init(version: SemVer, url: URL, archiveURL: URL? = nil, signatureURL: URL? = nil) {
        self.version = version
        self.url = url
        self.archiveURL = archiveURL
        self.signatureURL = signatureURL
    }
}

public enum UpdateCheckOutcome: Equatable, Sendable {
    case upToDate
    case updateAvailable(AvailableUpdate)
    case failed
}

public enum UpdateChecker {
    public static let fallbackVersion = SemVer(major: 0, minor: 2, patch: 8)
    public static let lastPromptAtKey = "NanoParrotLastUpdatePromptAt"
    public static let promptCooldown: TimeInterval = 30 * 24 * 3600
    public static let latestReleaseAPI = URL(string: "https://api.github.com/repos/fatoncn/nanoparrot/releases/latest")!
    public static let allowedURLPrefix = "https://github.com/fatoncn/nanoparrot/releases/tag/"
    public static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"
    ]

    private struct ReleaseAsset: Decodable {
        let name: String
        let browser_download_url: String
    }

    private struct ReleasePayload: Decodable {
        let tag_name: String
        let html_url: String
        let draft: Bool
        let prerelease: Bool
        let assets: [ReleaseAsset]?
    }

    /// Reads the official SemVer from the app bundle Info.plist, returning `nil` if missing, non-official, or non-release.
    public static func bundleVersion(bundle: Bundle = .main) -> SemVer? {
        guard bundle.bundleIdentifier == SelfUpdater.expectedBundleIdentifier else { return nil }
        if let display = (bundle.object(forInfoDictionaryKey: "NanoParrotDisplayVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !display.isEmpty {
            return SemVer(display)
        }
        if let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            return SemVer(short)
        }
        return nil
    }

    public static func currentVersion(bundle: Bundle = .main) -> SemVer {
        bundleVersion(bundle: bundle) ?? fallbackVersion
    }

    public static func shouldCheck(now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        shouldCheck(now: now, defaults: defaults, ignoreCooldown: false)
    }

    public static func shouldCheck(
        now: Date = Date(), defaults: UserDefaults = .standard, ignoreCooldown: Bool
    ) -> Bool {
        if ignoreCooldown { return true }
        let nowTs = now.timeIntervalSince1970
        let last = (defaults.object(forKey: lastPromptAtKey) as? NSNumber)?.doubleValue
        if let last, last.isFinite, last > 0, nowTs < last {
            defaults.set(nowTs, forKey: lastPromptAtKey)
            return false
        }
        return shouldCheck(now: nowTs, lastPromptAt: last)
    }

    public static func shouldCheck(now: TimeInterval, lastPromptAt: TimeInterval?) -> Bool {
        guard let last = lastPromptAt, last.isFinite, last > 0 else { return true }
        return now >= last && (now - last) >= promptCooldown
    }

    public static func recordPrompt(at now: Date = Date(), defaults: UserDefaults = .standard) {
        defaults.set(now.timeIntervalSince1970, forKey: lastPromptAtKey)
    }

    public static func validatedReleaseURL(_ raw: String) -> URL? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let tagPath = "/fatoncn/nanoparrot/releases/tag/"
        guard clean.hasPrefix(allowedURLPrefix),
              let c = URLComponents(string: clean), c.scheme?.lowercased() == "https",
              c.host?.lowercased() == "github.com", c.user == nil, c.password == nil, c.port == nil,
              c.path.hasPrefix(tagPath), !c.path.contains("..") else { return nil }
        let tag = c.path.dropFirst(tagPath.count)
        return (!tag.isEmpty && !tag.contains("/")) ? c.url : nil
    }

    public static func validatedDownloadURL(_ raw: String) -> URL? {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty,
              let c = URLComponents(string: clean),
              c.scheme?.lowercased() == "https",
              let host = c.host?.lowercased(),
              allowedDownloadHosts.contains(host),
              c.user == nil, c.password == nil, c.port == nil,
              !c.path.contains("..") else {
            return nil
        }
        return c.url
    }

    public static func validatedDownloadURL(_ url: URL) -> URL? {
        validatedDownloadURL(url.absoluteString)
    }

    public static func parseUpdateOutcome(data: Data, current: SemVer) -> UpdateCheckOutcome {
        guard let p = try? JSONDecoder().decode(ReleasePayload.self, from: data) else { return .failed }
        if p.draft || p.prerelease { return .upToDate }
        guard let remote = SemVer(p.tag_name),
              let url = validatedReleaseURL(p.html_url) else { return .failed }
        guard remote > current else { return .upToDate }

        let tag = p.tag_name.trimmingCharacters(in: .whitespacesAndNewlines)
        let zipName = "NanoParrot-\(tag)-macos-universal.zip"
        let sigName = "NanoParrot-\(tag)-macos-universal.zip.sig"
        var archiveURL: URL?
        var signatureURL: URL?
        if let assets = p.assets,
           let rawZip = assets.first(where: { $0.name == zipName })?.browser_download_url,
           let rawSig = assets.first(where: { $0.name == sigName })?.browser_download_url,
           let validZip = validatedDownloadURL(rawZip),
           let validSig = validatedDownloadURL(rawSig) {
            archiveURL = validZip
            signatureURL = validSig
        }
        return .updateAvailable(AvailableUpdate(
            version: remote,
            url: url,
            archiveURL: archiveURL,
            signatureURL: signatureURL
        ))
    }

    public static func parseAvailableUpdate(data: Data, current: SemVer) -> AvailableUpdate? {
        if case .updateAvailable(let update) = parseUpdateOutcome(data: data, current: current) {
            return update
        }
        return nil
    }

    public static func makeRequest(current: SemVer) -> URLRequest {
        var req = URLRequest(url: latestReleaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("NanoParrot/\(current.description)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return req
    }

    public static func fetchUpdateOutcome(
        current: SemVer, transport: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) async -> UpdateCheckOutcome {
        let req = makeRequest(current: current)
        let data: Data
        if let transport {
            guard let (body, resp) = try? await transport(req),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else {
                return .failed
            }
            if let finalURL = resp.url, validatedDownloadURL(finalURL) == nil {
                return .failed
            }
            data = body
        } else {
            guard let body = try? await SelfUpdater.downloadData(
                request: req,
                maxBytes: 1024 * 1024,
                timeout: 10
            ) else {
                return .failed
            }
            data = body
        }
        return parseUpdateOutcome(data: data, current: current)
    }

    public static func fetchAvailableUpdate(
        current: SemVer, transport: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) async -> AvailableUpdate? {
        if case .updateAvailable(let update) = await fetchUpdateOutcome(current: current, transport: transport) {
            return update
        }
        return nil
    }
}
