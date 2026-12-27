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

public struct AvailableUpdate: Equatable, Sendable { public let version: SemVer, url: URL }

public enum UpdateChecker {
    public static let lastPromptAtKey = "NanoParrotLastUpdatePromptAt"
    public static let promptCooldown: TimeInterval = 30 * 24 * 3600
    public static let latestReleaseAPI = URL(string: "https://api.github.com/repos/fatoncn/nanoparrot/releases/latest")!
    public static let allowedURLPrefix = "https://github.com/fatoncn/nanoparrot/releases/tag/"

    private struct ReleasePayload: Decodable { let tag_name, html_url: String; let draft, prerelease: Bool }

    public static func currentVersion(bundle: Bundle = .main) -> SemVer {
        for key in ["NanoParrotDisplayVersion", "CFBundleShortVersionString"] {
            if let raw = bundle.object(forInfoDictionaryKey: key) as? String, let ver = SemVer(raw) { return ver }
        }
        return SemVer(major: 0, minor: 1, patch: 0)
    }

    public static func shouldCheck(now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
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
    public static func parseAvailableUpdate(data: Data, current: SemVer) -> AvailableUpdate? {
        guard let p = try? JSONDecoder().decode(ReleasePayload.self, from: data), !p.draft, !p.prerelease,
              let remote = SemVer(p.tag_name), remote > current,
              let url = validatedReleaseURL(p.html_url) else { return nil }
        return AvailableUpdate(version: remote, url: url)
    }

    public static func makeRequest(current: SemVer) -> URLRequest {
        var req = URLRequest(url: latestReleaseAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        req.setValue("NanoParrot/\(current.description)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        return req
    }

    public static func fetchAvailableUpdate(
        current: SemVer, transport: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) async -> AvailableUpdate? {
        let req = makeRequest(current: current)
        let pair: (Data, URLResponse)?
        if let transport { pair = try? await transport(req) }
        else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            cfg.urlCache = nil
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 10
            let session = URLSession(configuration: cfg)
            defer { session.finishTasksAndInvalidate() }
            pair = try? await session.data(for: req)
        }
        guard let (data, resp) = pair, (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parseAvailableUpdate(data: data, current: current)
    }
}
