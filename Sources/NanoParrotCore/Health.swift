import Foundation
import Darwin

public enum ProbeRoutePolicy: String, Codable, CaseIterable, Sendable {
    case direct, proxy

    public var formLabel: String { self == .direct ? "直连" : "跟随代理" }
}

/// 弹窗与图表的三层分组。内网由 `GatewayProber` 自动识别，另外两层是用户可配置的 HTTP 站点。
public enum Layer: Int, CaseIterable, Sendable {
    case gateway, direct, proxy

    public var label: String {
        switch self {
        case .gateway: "内网"
        case .direct: "宽带"
        case .proxy: "代理"
        }
    }

    /// 该层新增站点时预设的通道；内网不接受自定义站点。
    public var routePolicy: ProbeRoutePolicy? {
        switch self {
        case .gateway: nil
        case .direct: .direct
        case .proxy: .proxy
        }
    }
}

extension ProbeRoutePolicy {
    public var layer: Layer { self == .direct ? .direct : .proxy }
}

public enum ProbeSiteValidationError: Error, Equatable, Sendable, LocalizedError {
    case invalidName, emptyURL, urlContainsWhitespace, invalidScheme, credentialsNotAllowed
    case invalidHost, invalidPort, tooManySites, tooManySitesInLayer, cannotDeleteLastSite, cannotDisableAllSites, siteNotFound

    public var errorDescription: String? {
        switch self {
        case .invalidName: "名称需为 1–12 个字符"
        case .emptyURL: "请输入探测地址"
        case .urlContainsWhitespace: "地址不能包含空白字符"
        case .invalidScheme: "地址需以 https:// 或 http:// 开头"
        case .credentialsNotAllowed: "地址不能包含账号或密码"
        case .invalidHost: "地址主机名无效"
        case .invalidPort: "端口需在 1–65535 之间"
        case .tooManySites: "最多配置 \(ProbeSiteStore.maxSites) 个探测站点"
        case .tooManySitesInLayer: "每层最多配置 \(ProbeSiteStore.maxSitesPerLayer) 个探测站点"
        case .cannotDeleteLastSite: "至少保留 1 个探测站点"
        case .cannotDisableAllSites: "至少保留 1 个启用站点"
        case .siteNotFound: "未找到对应探测站点"
        }
    }
}

public struct ProbeSite: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let storageSlot: Int
    public var name: String
    public var url: String
    public var routePolicy: ProbeRoutePolicy
    public var isEnabled: Bool
    public let isBuiltIn: Bool

    public init(
        id: String, storageSlot: Int, name: String, url: String,
        routePolicy: ProbeRoutePolicy, isEnabled: Bool = true, isBuiltIn: Bool = false
    ) {
        self.id = id
        self.storageSlot = storageSlot
        self.name = name
        self.url = url
        self.routePolicy = routePolicy
        self.isEnabled = isEnabled
        self.isBuiltIn = isBuiltIn
    }

    /// v0.2.4 的默认配置；仅用于识别从未改动过的存量配置。
    static let legacyDefaultSites: [ProbeSite] = [
        ProbeSite(id: "cn-direct", storageSlot: 1, name: "大陆",
                  url: "https://connect.rom.miui.com/generate_204", routePolicy: .direct, isBuiltIn: true),
        ProbeSite(id: "global-direct", storageSlot: 3, name: "海外",
                  url: "https://detectportal.firefox.com/success.txt", routePolicy: .direct, isBuiltIn: true),
        ProbeSite(id: "proxy-exit", storageSlot: 2, name: "代理",
                  url: "https://www.gstatic.com/generate_204", routePolicy: .proxy, isBuiltIn: true)
    ]

    /// 全新安装时的默认配置。GitHub 的槽位由 `ProbeSiteStore` 按高水位分配，存量用户可能不是 4。
    public static let defaultSites = defaultSites(githubSlot: 4)

    static func defaultSites(githubSlot: Int) -> [ProbeSite] {
        [
            legacyDefaultSites[0],
            legacyDefaultSites[1],
            ProbeSite(id: "proxy-exit", storageSlot: 2, name: "Google",
                      url: "https://www.gstatic.com/generate_204", routePolicy: .proxy, isBuiltIn: true),
            ProbeSite(id: githubID, storageSlot: githubSlot, name: "GitHub",
                      url: "https://github.githubassets.com/favicons/favicon.svg", routePolicy: .proxy, isBuiltIn: true)
        ]
    }

    /// v0.2.5 的默认配置，比现在多一个 Cloudflare；仅用于识别从未改动过的存量配置，槽位按用户实际分配的填入。
    static func v025DefaultSites(cloudflareSlot: Int, githubSlot: Int) -> [ProbeSite] {
        var sites = defaultSites(githubSlot: githubSlot)
        sites.insert(ProbeSite(id: cloudflareID, storageSlot: cloudflareSlot, name: "Cloudflare",
                               url: "https://cp.cloudflare.com/generate_204", routePolicy: .proxy, isBuiltIn: true), at: 3)
        return sites
    }

    static let cloudflareID = "proxy-cloudflare"
    static let githubID = "proxy-github"

    public var layer: Layer { routePolicy.layer }

    /// 国内基础直连站点 300ms，海外直连、代理出口及自定义站点统一 500ms。
    public var latencyLimitMs: Double {
        id == "cn-direct" ? 300.0 : 500.0
    }

    public var compactName: String {
        Self.makeCompactName(name)
    }

    /// 紧凑名：≤4 汉字或 ≤6 ASCII 字符，中英混排按等比例预算裁剪。
    public static func makeCompactName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "站点" }
        var budget = 12
        var result = ""
        for ch in trimmed {
            let cost = ch.isASCII ? 2 : 3
            if budget < cost { break }
            budget -= cost
            result.append(ch)
        }
        return result.isEmpty ? String(trimmed.prefix(1)) : result
    }

    public static func validateName(_ raw: String) -> Result<String, ProbeSiteValidationError> {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 12 else {
            return .failure(.invalidName)
        }
        return .success(clean)
    }

    public static func validateURL(_ raw: String) -> Result<String, ProbeSiteValidationError> {
        guard !raw.isEmpty else { return .failure(.emptyURL) }
        if raw.unicodeScalars.contains(where: {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }) {
            return .failure(.urlContainsWhitespace)
        }
        guard let schemeRange = raw.range(of: "://") else {
            return .failure(.invalidScheme)
        }
        let scheme = raw[..<schemeRange.lowerBound].lowercased()
        guard scheme == "http" || scheme == "https" else {
            return .failure(.invalidScheme)
        }
        let afterScheme = raw[schemeRange.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { "/?#".contains($0) }) ?? afterScheme.endIndex
        let authority = String(afterScheme[..<authorityEnd])
        guard !authority.isEmpty else {
            return .failure(.invalidHost)
        }
        if authority.contains("@") {
            return .failure(.credentialsNotAllowed)
        }

        let hostPart: String
        let portPart: String?
        if authority.hasPrefix("[") {
            guard let closeBracket = authority.firstIndex(of: "]") else {
                return .failure(.invalidHost)
            }
            let ipv6Literal = String(authority[authority.index(after: authority.startIndex)..<closeBracket])
            var addr6 = in6_addr()
            guard !ipv6Literal.isEmpty, !ipv6Literal.contains("%"),
                  inet_pton(AF_INET6, ipv6Literal, &addr6) == 1 else {
                return .failure(.invalidHost)
            }
            hostPart = ipv6Literal
            let remainder = authority[authority.index(after: closeBracket)...]
            if remainder.isEmpty {
                portPart = nil
            } else if remainder.hasPrefix(":") {
                portPart = String(remainder.dropFirst())
            } else {
                return .failure(.invalidHost)
            }
        } else {
            if authority.contains("[") || authority.contains("]") {
                return .failure(.invalidHost)
            }
            let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
            if pieces.count > 2 {
                return .failure(.invalidHost)
            }
            hostPart = String(pieces[0])
            portPart = pieces.count == 2 ? String(pieces[1]) : nil
            guard isValidASCIIOrIPv4Host(hostPart) else {
                return .failure(.invalidHost)
            }
        }

        if let portPart {
            guard !portPart.isEmpty, portPart.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let port = Int(portPart), (1...65535).contains(port) else {
                return .failure(.invalidPort)
            }
        }

        guard let components = URLComponents(string: raw),
              components.user == nil,
              components.password == nil,
              let parsedScheme = components.scheme?.lowercased(),
              parsedScheme == "http" || parsedScheme == "https",
              let parsedHost = components.host, !parsedHost.isEmpty,
              components.url != nil else {
            return .failure(.invalidHost)
        }
        if let port = components.port, !(1...65535).contains(port) {
            return .failure(.invalidPort)
        }
        _ = hostPart
        return .success(raw)
    }

    private static func isValidASCIIOrIPv4Host(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 253, host.allSatisfy(\.isASCII) else { return false }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            var addr4 = in_addr()
            return inet_pton(AF_INET, host, &addr4) == 1
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
                return false
            }
        }
        if let last = labels.last, last.allSatisfy(\.isNumber) {
            return false
        }
        return true
    }
}

public enum ProbeSiteStore {
    public static let sitesKey = "probeSitesJSON"
    public static let nextSlotKey = "nextProbeSiteSlot"
    static let migrationKey = "probeSitesThreeLayerMigrated"
    static let proxyDefaultsTrimmedKey = "probeSitesProxyDefaultsTrimmed"
    static let defaultSlotsKey = "probeDefaultSiteSlots"
    public static let maxSites = 8
    public static let maxSitesPerLayer = 4
    /// 槽位 0 固定属于内网网关，1 / 2 / 3 属于原有默认站点。
    public static let initialCustomSlot = 4

    public static func loadSites(defaults: UserDefaults = .standard) -> [ProbeSite] {
        storedSites(defaults: defaults) ?? resolvedDefaultSites(defaults: defaults)
    }

    private static func storedSites(defaults: UserDefaults) -> [ProbeSite]? {
        let jsonData: Data? = if let str = defaults.string(forKey: sitesKey) {
            Data(str.utf8)
        } else {
            defaults.data(forKey: sitesKey)
        }
        guard let jsonData,
              let decoded = try? JSONDecoder().decode([ProbeSite].self, from: jsonData),
              isValidSiteList(decoded) else {
            return nil
        }
        return decoded
    }

    /// 存有站点配置但解析或校验失败：运行时改用默认站点，原值保留到用户主动修改站点或恢复默认。
    public static func hasUnreadableSites(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: sitesKey) != nil && storedSites(defaults: defaults) == nil
    }

    /// GitHub 沿用已分配的槽位；从未分配时取高水位之上的新槽位，不占用已有历史。
    private static func resolvedDefaultSites(defaults: UserDefaults) -> [ProbeSite] {
        ProbeSite.defaultSites(githubSlot: reservedGitHubSlot(defaults: defaults)
            ?? max(initialCustomSlot, defaults.integer(forKey: nextSlotKey)))
    }

    private static func reservedGitHubSlot(defaults: UserDefaults) -> Int? {
        let assigned = defaults.dictionary(forKey: defaultSlotsKey) as? [String: Int]
        return assigned?[ProbeSite.githubID].flatMap { $0 >= initialCustomSlot ? $0 : nil }
    }

    /// 每次打开历史库都把下一个可用槽位抬到库内最大槽位之上，之后新增站点或恢复默认都不会接到别的站点历史上。
    /// 两步站点迁移各只做一次，只处理从未改动过的默认配置，其余原样保留：
    /// v0.2.4 的 3 站换成当前默认站点；v0.2.5 的 5 站去掉 Cloudflare。
    /// 完成后写入标记，用户之后删除的站点不会被加回，重新添加的 Cloudflare 也不会再被移除。
    @discardableResult
    public static func migrateIfNeeded(defaults: UserDefaults = .standard, highestHistorySlot: Int) -> Bool {
        let slotFloor = max(initialCustomSlot, highestHistorySlot + 1)
        if defaults.integer(forKey: nextSlotKey) < slotFloor { defaults.set(slotFloor, forKey: nextSlotKey) }

        // 配置可能在迁移之后才损坏，要在标记早退之前处理：只固定一次默认站点的槽位，避免每次启动换槽；不改写原配置。
        if reservedGitHubSlot(defaults: defaults) == nil, hasUnreadableSites(defaults: defaults) {
            NSLog("module=NanoParrot component=probe_sites operation=migrate status=fallback reason=unreadable_config")
            reserveSlots(for: resolvedDefaultSites(defaults: defaults), defaults: defaults)
        }

        guard !defaults.bool(forKey: proxyDefaultsTrimmedKey) else { return false }
        let hasThreeLayers = defaults.bool(forKey: migrationKey)
        defer {
            defaults.set(true, forKey: migrationKey)
            defaults.set(true, forKey: proxyDefaultsTrimmedKey)
        }
        if hasUnreadableSites(defaults: defaults) { return false }
        let stored = storedSites(defaults: defaults)
        if let stored, isUntouchedV025(stored) {
            // 先按 5 站抬高水位再移除，Cloudflare 的槽位不会分给别的站点。
            defaults.set(nextSlot(defaults: defaults, existingSites: stored), forKey: nextSlotKey)
            persistDefaults(stored.filter { $0.id != ProbeSite.cloudflareID }, defaults: defaults)
            return true
        }
        guard !hasThreeLayers, stored == nil || stored == ProbeSite.legacyDefaultSites else { return false }
        persistDefaults(resolvedDefaultSites(defaults: defaults), defaults: defaults)
        return true
    }

    private static func isUntouchedV025(_ sites: [ProbeSite]) -> Bool {
        sites.count == 5 && sites == ProbeSite.v025DefaultSites(
            cloudflareSlot: sites[3].storageSlot, githubSlot: sites[4].storageSlot
        )
    }

    private static func persistDefaults(_ sites: [ProbeSite], defaults: UserDefaults) {
        reserveSlots(for: sites, defaults: defaults)
        saveSites(sites, defaults: defaults)
    }

    private static func reserveSlots(for sites: [ProbeSite], defaults: UserDefaults) {
        let slots = sites.filter { $0.id == ProbeSite.githubID }
        defaults.set(Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0.storageSlot) }), forKey: defaultSlotsKey)
        defaults.set(nextSlot(defaults: defaults, existingSites: sites), forKey: nextSlotKey)
    }

    public static func canAddSite(to policy: ProbeRoutePolicy, in sites: [ProbeSite]) -> Bool {
        sites.count < maxSites && sites.filter { $0.routePolicy == policy }.count < maxSitesPerLayer
    }

    public static func nextSlot(defaults: UserDefaults = .standard, existingSites: [ProbeSite]? = nil) -> Int {
        let sites = existingSites ?? loadSites(defaults: defaults)
        let stored = defaults.integer(forKey: nextSlotKey)
        let highestUsed = sites.map(\.storageSlot).max() ?? 3
        return max(initialCustomSlot, stored, highestUsed + 1)
    }

    public static func addSite(
        name: String, url: String, routePolicy: ProbeRoutePolicy,
        isEnabled: Bool = true, defaults: UserDefaults = .standard
    ) -> Result<[ProbeSite], ProbeSiteValidationError> {
        var sites = loadSites(defaults: defaults)
        guard sites.count < maxSites else { return .failure(.tooManySites) }
        guard canAddSite(to: routePolicy, in: sites) else { return .failure(.tooManySitesInLayer) }
        switch (ProbeSite.validateName(name), ProbeSite.validateURL(url)) {
        case (.failure(let err), _), (_, .failure(let err)):
            return .failure(err)
        case (.success(let cleanName), .success(let cleanURL)):
            let slot = nextSlot(defaults: defaults, existingSites: sites)
            let site = ProbeSite(
                id: "custom-\(slot)-\(UUID().uuidString.prefix(8).lowercased())",
                storageSlot: slot, name: cleanName, url: cleanURL,
                routePolicy: routePolicy, isEnabled: isEnabled, isBuiltIn: false
            )
            sites.append(site)
            guard sites.contains(where: \.isEnabled) else { return .failure(.cannotDisableAllSites) }
            defaults.set(slot + 1, forKey: nextSlotKey)
            saveSites(sites, defaults: defaults)
            return .success(sites)
        }
    }

    public static func updateSite(
        id: String, name: String, url: String, routePolicy: ProbeRoutePolicy,
        defaults: UserDefaults = .standard
    ) -> Result<[ProbeSite], ProbeSiteValidationError> {
        var sites = loadSites(defaults: defaults)
        guard let index = sites.firstIndex(where: { $0.id == id }) else { return .failure(.siteNotFound) }
        // 换层等于往目标层新增；存量配置里已超出单层上限的站点仍可原地编辑。
        if sites[index].routePolicy != routePolicy,
           sites.filter({ $0.routePolicy == routePolicy }).count >= maxSitesPerLayer {
            return .failure(.tooManySitesInLayer)
        }
        switch (ProbeSite.validateName(name), ProbeSite.validateURL(url)) {
        case (.failure(let err), _), (_, .failure(let err)):
            return .failure(err)
        case (.success(let cleanName), .success(let cleanURL)):
            sites[index].name = cleanName
            sites[index].url = cleanURL
            sites[index].routePolicy = routePolicy
            saveSites(sites, defaults: defaults)
            return .success(sites)
        }
    }

    public static func setSiteEnabled(
        id: String, isEnabled: Bool, defaults: UserDefaults = .standard
    ) -> Result<[ProbeSite], ProbeSiteValidationError> {
        var sites = loadSites(defaults: defaults)
        guard let index = sites.firstIndex(where: { $0.id == id }) else { return .failure(.siteNotFound) }
        if !isEnabled && sites.filter(\.isEnabled).count <= 1 && sites[index].isEnabled {
            return .failure(.cannotDisableAllSites)
        }
        sites[index].isEnabled = isEnabled
        saveSites(sites, defaults: defaults)
        return .success(sites)
    }

    public static func deleteSite(id: String, defaults: UserDefaults = .standard) -> Result<[ProbeSite], ProbeSiteValidationError> {
        var sites = loadSites(defaults: defaults)
        guard let index = sites.firstIndex(where: { $0.id == id }) else { return .failure(.siteNotFound) }
        guard sites.count > 1 else { return .failure(.cannotDeleteLastSite) }
        let highWaterNext = nextSlot(defaults: defaults, existingSites: sites)
        sites.remove(at: index)
        guard sites.contains(where: \.isEnabled) else { return .failure(.cannotDisableAllSites) }
        defaults.set(highWaterNext, forKey: nextSlotKey)
        saveSites(sites, defaults: defaults)
        return .success(sites)
    }

    @discardableResult
    public static func resetToDefaults(defaults: UserDefaults = .standard) -> [ProbeSite] {
        defaults.set(nextSlot(defaults: defaults), forKey: nextSlotKey)
        let restored = resolvedDefaultSites(defaults: defaults)
        persistDefaults(restored, defaults: defaults)
        return restored
    }

    private static func saveSites(_ sites: [ProbeSite], defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(sites),
              let json = String(data: data, encoding: .utf8) else { return }
        defaults.set(json, forKey: sitesKey)
    }

    private static func isValidSiteList(_ sites: [ProbeSite]) -> Bool {
        guard !sites.isEmpty, sites.count <= maxSites, sites.contains(where: \.isEnabled) else {
            return false
        }
        var ids = Set<String>()
        var slots = Set<Int>()
        for site in sites {
            guard !site.id.isEmpty, site.storageSlot > 0,
                  ids.insert(site.id).inserted,
                  slots.insert(site.storageSlot).inserted,
                  case .success = ProbeSite.validateName(site.name),
                  case .success = ProbeSite.validateURL(site.url) else {
                return false
            }
        }
        return true
    }
}

public enum Severity: Sendable { case healthy, warning, critical }

public struct Measurement: Sendable, Equatable {
    public let avgLatencyMs: Double?
    public let maxLatencyMs: Double?
    public let jitterMs: Double?
    public let loss: Double
    public let disconnected: Bool
    public let severity: Severity

    public init(
        avg: Double? = nil, max: Double? = nil, jitter: Double? = nil,
        loss: Double = 100, disconnected: Bool? = nil, severity: Severity? = nil
    ) {
        let down = disconnected ?? (loss == 100 || avg == nil)
        avgLatencyMs = avg
        maxLatencyMs = max ?? avg
        jitterMs = jitter
        self.loss = loss
        self.disconnected = down
        self.severity = severity ?? (down ? .critical : (loss >= 6.5 ? .warning : .healthy))
    }
}

public struct SiteReading: Sendable, Equatable, Identifiable {
    public let site: ProbeSite
    public let target: String
    public let measurement: Measurement?
    /// 站点返回 429 后暂停探测到该时刻；期间不计入丢包或断开。
    public let rateLimitedUntil: Date?

    public var id: String { site.id }

    public init(site: ProbeSite, target: String, measurement: Measurement?, rateLimitedUntil: Date? = nil) {
        self.site = site
        self.target = target
        self.measurement = measurement
        self.rateLimitedUntil = rateLimitedUntil
    }

    public func updating(site: ProbeSite) -> SiteReading {
        SiteReading(site: site, target: target, measurement: measurement, rateLimitedUntil: rateLimitedUntil)
    }

    public var isRateLimited: Bool { rateLimitedUntil != nil }

    public var isDown: Bool {
        guard site.isEnabled, !isRateLimited, let measurement else { return false }
        return measurement.disconnected || measurement.severity == .critical
    }

    public var severity: Severity {
        guard site.isEnabled, !isRateLimited, let measurement else { return .healthy }
        return measurement.severity
    }

    /// 摘要表「当前」列与层分段共用的状态文案。
    public var status: LayerStatus {
        if isRateLimited { return LayerStatus(text: "限流", severity: .warning) }
        guard let measurement else { return .pending }
        if isDown { return LayerStatus(text: "断", severity: .critical) }
        return LayerStatus(text: LayerStatus.latency(measurement.avgLatencyMs), severity: measurement.severity)
    }
}

/// 自动识别的默认 IPv4 网关读数。只描述内网，不参与公网判定。
public struct GatewayReading: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case pending, noRoute
        case active(address: String)
    }

    public static let storageSlot = 0
    public static let latencyLimitMs = 80.0
    public static let pending = GatewayReading(state: .pending)
    public static let noRoute = GatewayReading(state: .noRoute)

    public let state: State
    public let measurement: Measurement?

    public init(state: State, measurement: Measurement? = nil) {
        self.state = state
        self.measurement = measurement
    }

    public var address: String? {
        if case .active(let address) = state { return address }
        return nil
    }

    public var isUnresponsive: Bool {
        address != nil && (measurement.map { $0.disconnected || $0.severity == .critical } ?? false)
    }

    public var status: LayerStatus {
        switch state {
        case .pending: return .pending
        case .noRoute: return LayerStatus(text: "未检出", severity: .healthy)
        case .active:
            guard let measurement else { return .pending }
            if isUnresponsive { return LayerStatus(text: "无响应", severity: .warning) }
            return LayerStatus(text: LayerStatus.latency(measurement.avgLatencyMs), severity: measurement.severity)
        }
    }

    /// 需要在详情里单独说明的内网状态；正常或待测时为空。
    public var note: String? {
        if state == .noRoute { return "未检出网关" }
        return isUnresponsive ? "内网无响应" : nil
    }
}

public struct LayerStatus: Sendable, Equatable {
    public static let pending = LayerStatus(text: "…", severity: .healthy)

    public let text: String
    public let severity: Severity

    public init(text: String, severity: Severity) {
        self.text = text
        self.severity = severity
    }

    static func latency(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded()))ms" } ?? "—"
    }

    /// 合并一层内全部启用站点的状态。
    public init(_ readings: [SiteReading]) {
        let enabled = readings.filter(\.site.isEnabled)
        let down = enabled.filter(\.isDown)
        let warning = enabled.first { !$0.isRateLimited && !$0.isDown && $0.measurement?.severity == .warning }
        if enabled.isEmpty {
            self.init(text: "未启用", severity: .healthy)
        } else if down.count == enabled.count {
            self.init(text: "断", severity: .critical)
        } else if !down.isEmpty {
            self.init(text: "部分断", severity: .warning)
        } else if let warning {
            self = warning.status
        } else if let measured = enabled.first(where: { $0.measurement?.avgLatencyMs != nil }) {
            self = measured.status
        } else if let limited = enabled.first(where: \.isRateLimited) {
            self = limited.status
        } else {
            self = .pending
        }
    }
}

public enum SystemAlert: Sendable, Equatable {
    case memoryCritical
    case cpuSustained(Double, thermallyThrottled: Bool = false)
}

public struct SystemAlertTracker: Sendable, Equatable {
    /// 按每秒一次采样，约 5 分钟。
    private static let longWindow = 300
    /// 掉下阈值后约 20 秒内不重新告警，防止来回闪烁。
    private static let recentWindow = 20
    private static let threshold = 95.0

    private var memoryCriticalStreak = 0
    /// 环形缓冲：未满时追加，写满后从 `nextCPUIndex` 起覆盖最旧样本。
    private var cpuSamples: [Double] = []
    private var nextCPUIndex = 0
    private var consecutiveAtOrAbove95 = 0

    public init() {}

    public mutating func reset() {
        memoryCriticalStreak = 0
        clearCPU()
    }

    @discardableResult
    public mutating func record(
        cpu: Double?,
        memoryPressureLevel: Int,
        thermalState: ProcessInfo.ThermalState = .nominal
    ) -> SystemAlert? {
        memoryCriticalStreak = memoryPressureLevel >= 4 ? memoryCriticalStreak + 1 : 0
        // CPU 窗口在内存告警期间也要照常推进。
        let sustained = recordCPU(cpu)
        if memoryCriticalStreak >= 5 {
            return .memoryCritical
        }
        guard let sustained else { return nil }
        let throttled = thermalState == .serious || thermalState == .critical
        return .cpuSustained(sustained, thermallyThrottled: throttled)
    }

    /// 返回应展示的长窗均值；触发与保持用同一组未取整条件，任一不满足即为 nil。
    private mutating func recordCPU(_ cpu: Double?) -> Double? {
        guard let cpu, cpu.isFinite else {
            clearCPU()
            return nil
        }
        let clamped = min(100, max(0, cpu))
        if cpuSamples.count < Self.longWindow {
            cpuSamples.append(clamped)
        } else {
            cpuSamples[nextCPUIndex] = clamped
        }
        nextCPUIndex = (nextCPUIndex + 1) % Self.longWindow
        consecutiveAtOrAbove95 = clamped >= Self.threshold ? min(Self.longWindow, consecutiveAtOrAbove95 + 1) : 0

        guard cpuSamples.count == Self.longWindow,
              consecutiveAtOrAbove95 >= Self.recentWindow else { return nil }
        let average = cpuSamples.reduce(0, +) / Double(Self.longWindow)
        return average >= Self.threshold ? average : nil
    }

    private mutating func clearCPU() {
        cpuSamples.removeAll(keepingCapacity: true)
        nextCPUIndex = 0
        consecutiveAtOrAbove95 = 0
    }
}

public struct NetworkVerdict: Sendable, Equatable {
    public let severity: Severity
    public let alert: String
    public let detail: String
    public let culpritSiteID: String?
    private var shortDetail: String?

    /// 弹窗徽章文案：默认与 `detail` 相同，`detail` 放不下时用短句。
    public var badgeText: String { shortDetail ?? detail }

    public init(_ readingsByID: [String: SiteReading], system: SystemAlert? = nil) {
        self.init(readingsByID.keys.sorted().compactMap { readingsByID[$0] }, system: system)
    }

    public init(_ readings: [SiteReading], system: SystemAlert? = nil) {
        let allEnabled = readings.filter(\.site.isEnabled)
        let downSites = allEnabled.filter(\.isDown)
        let warningSites = allEnabled.filter { !$0.isDown && $0.severity == .warning }
        // 429 也是站点的有效应答，说明该通道可达。
        let healthySites = allEnabled.filter {
            $0.isRateLimited || (!$0.isDown && $0.measurement?.severity == .healthy)
        }

        // 仅当全部已启用站点均显式断开（无待测、无正常/警告站点）时判整网断开
        if !allEnabled.isEmpty && downSites.count == allEnabled.count {
            severity = .critical
            alert = "断网"
            detail = allEnabled.count == 1 ? "\(allEnabled[0].site.name)断开" : "所有探测站点均断开"
            culpritSiteID = downSites.first?.site.id
            return
        }

        // 基础国内直连（只要启用了 cn-direct 就固定以 cn-direct 为准，绝不因 cn-direct 待测而把海外直连冒充为基础站；
        // 仅当用户删/停了 cn-direct 时回退为全部已启用 .direct 站点）全部显式断开时判 Critical「断网」
        let configuredCNDirect = allEnabled.filter { $0.site.id == "cn-direct" }
        let configuredDirect = allEnabled.filter { $0.site.routePolicy == .direct }
        let baseDirectSites = configuredCNDirect.isEmpty ? configuredDirect : configuredCNDirect
        if !baseDirectSites.isEmpty && baseDirectSites.allSatisfy(\.isDown) {
            severity = .critical
            alert = "断网"
            detail = baseDirectSites.count == 1 ? "\(baseDirectSites[0].site.name)断开" : "直连站点均断开"
            culpritSiteID = baseDirectSites.first?.site.id
            return
        }

        if downSites.count >= 2 {
            let allProxyDown = downSites.allSatisfy { $0.site.routePolicy == .proxy }
            let hasHealthyDirect = healthySites.contains { $0.site.routePolicy == .direct }
            severity = .critical
            if allProxyDown && hasHealthyDirect {
                alert = "代理断"
                detail = "代理站点断开（\(downSites.map(\.site.name).joined(separator: "/"))）"
            } else {
                alert = "多路断"
                detail = "多路站点断开（\(downSites.map(\.site.name).joined(separator: "/"))）"
            }
            culpritSiteID = downSites.first?.site.id
            return
        }

        if case .memoryCritical = system {
            severity = .critical
            alert = "内存"
            detail = "内存压力严重"
            culpritSiteID = nil
            return
        }

        // 热降频为严重级，须先于单站断开等警告级；普通满载仍排在单站断开之后。
        if case .cpuSustained(let avg, thermallyThrottled: true) = system {
            let percent = Int(avg.rounded())
            severity = .critical
            alert = "CPU"
            detail = "CPU 持续满载 \(percent)%，并已触发系统热降频"
            shortDetail = "CPU 满载降频 \(percent)%"
            culpritSiteID = nil
            return
        }

        if downSites.count == 1, let singleDown = downSites.first {
            severity = .warning
            alert = "\(singleDown.site.compactName)断"
            detail = "\(singleDown.site.name)断开"
            culpritSiteID = singleDown.site.id
            return
        }

        if case .cpuSustained(let avg, thermallyThrottled: false) = system {
            severity = .warning
            alert = "CPU"
            detail = "CPU 持续满载 \(Int(avg.rounded()))%"
            culpritSiteID = nil
            return
        }

        if let worst = Self.mostSevereWarning(in: warningSites) {
            severity = .warning
            alert = worst.site.compactName
            detail = Self.warningDetail(for: worst)
            culpritSiteID = worst.site.id
            return
        }

        severity = .healthy
        alert = ""
        detail = ""
        culpritSiteID = nil
    }

    /// 冷启动或唤醒后尚未收到任何站点有效 RTT 样本且当前未进入告警态时，保持「探测中」状态。
    public static func isPendingBootstrap(_ readings: [SiteReading], system: SystemAlert? = nil) -> Bool {
        let verdict = NetworkVerdict(readings, system: system)
        guard verdict.severity == .healthy else { return false }
        return !readings.contains { $0.site.isEnabled && ($0.isRateLimited || $0.measurement?.avgLatencyMs != nil) }
    }

    private static func mostSevereWarning(in candidates: [SiteReading]) -> SiteReading? {
        candidates.enumerated().max { lhs, rhs in
            let lScore = warningScore(for: lhs.element)
            let rScore = warningScore(for: rhs.element)
            if abs(lScore - rScore) > 0.0001 {
                return lScore < rScore
            }
            // 同分时保持站点列表靠前的优先
            return lhs.offset > rhs.offset
        }?.element
    }

    private static func warningScore(for reading: SiteReading) -> Double {
        guard let m = reading.measurement else { return 0 }
        let limit = reading.site.latencyLimitMs
        let lossRatio = m.loss >= 6.5 ? (1.0 + m.loss / 6.5) : 0
        let avgRatio = (m.avgLatencyMs ?? 0) / limit
        let peakRatio = (m.maxLatencyMs ?? 0) / (limit * 1.5)
        return max(lossRatio, avgRatio, peakRatio)
    }

    private static func warningDetail(for reading: SiteReading) -> String {
        guard let m = reading.measurement else { return "\(reading.site.name)波动" }
        let limit = reading.site.latencyLimitMs
        if m.loss >= 6.5 || (m.loss > 0 && (m.avgLatencyMs ?? 0) <= limit && (m.maxLatencyMs ?? 0) < limit * 1.5) {
            return "\(reading.site.name)丢包 \(Int(m.loss.rounded()))%"
        }
        if let avg = m.avgLatencyMs, avg > limit {
            return "\(reading.site.name)延迟 \(Int(avg.rounded()))ms"
        }
        if let peak = m.maxLatencyMs ?? m.avgLatencyMs {
            return "\(reading.site.name)尖峰 \(Int(peak.rounded()))ms"
        }
        return "\(reading.site.name)波动"
    }
}

/// 菜单栏与弹窗胶囊共用的状态文案。网关状态只作补充说明，不改变公网判定。
public struct NetworkStatus: Sendable, Equatable {
    public let verdict: NetworkVerdict
    public let isPending: Bool
    public let gatewayNote: String?

    public init(_ readings: [SiteReading], gateway: GatewayReading = .pending, system: SystemAlert? = nil) {
        verdict = NetworkVerdict(readings, system: system)
        isPending = NetworkVerdict.isPendingBootstrap(readings, system: system)
        gatewayNote = gateway.note
    }

    public var badgeText: String {
        if isPending { return "探测中" }
        return verdict.badgeText.isEmpty ? "网络正常" : verdict.badgeText
    }

    public var tooltip: String {
        [verdict.detail.isEmpty ? "NanoParrot" : verdict.detail, gatewayNote]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

public enum DisplayMode: String, CaseIterable {
    case iconOnlyAlertOnIssue, iconAndLatency, iconLatencyAndSpeed

    public var name: String {
        switch self {
        case .iconOnlyAlertOnIssue: "仅异常"
        case .iconAndLatency: "延迟"
        case .iconLatencyAndSpeed: "延迟+网速"
        }
    }

    public func title(_ readings: [SiteReading], download: Double, system: SystemAlert? = nil) -> String {
        let verdict = NetworkVerdict(readings, system: system)
        guard verdict.severity == .healthy, self != .iconOnlyAlertOnIssue else { return verdict.alert }
        // 按实际通道各取一站：直连优先大陆，代理取首个启用的站点。站点再多标题也不变长，同一站不会占两个位置。
        let enabled = readings.filter(\.site.isEnabled)
        let directSites = enabled.filter { $0.site.layer == .direct }
        let direct = directSites.first { $0.site.id == "cn-direct" } ?? directSites.first
        let proxy = enabled.first { $0.site.layer == .proxy }
        let times = [direct, proxy].compactMap { $0?.measurement?.avgLatencyMs }
        guard !times.isEmpty else { return "" }
        let latency = times.map { String(Int($0.rounded())) }.joined(separator: "/") + "ms"
        return self == .iconAndLatency ? latency : latency + " ↓" + Self.speed(download)
    }

    public static func speed(_ bytes: Double) -> String {
        for (scale, suffix) in [(1e9, "G"), (1e6, "M"), (1e3, "K")] where bytes >= scale {
            return String(format: "%.1f", bytes / scale) + suffix
        }
        return "\(Int(bytes))B"
    }
}

public enum ChartScale {
    public static let steps: [Double] = [
        10, 20, 30, 50, 100, 150, 200, 300, 400, 500, 600, 800,
        1000, 1200, 1500, 2000, 2500, 3000, 4000, 5000
    ]

    /// `peak` 是可见折线分桶均值的最大值，不含单次尖峰。
    public static func niceUpperBound(peak: Double) -> Double {
        let target = peak.isFinite ? max(0, peak) * 1.10 : 0
        if let matched = steps.first(where: { $0 >= target }) {
            return matched
        }
        return (target / 1000.0).rounded(.up) * 1000.0
    }

    public static func yAxisValues(scale: Double) -> [Double] {
        [0, scale / 2, scale]
    }
}

/// 一个时间分桶的丢包背景柱，取同页各站点中最大的丢包率。
public struct LossBar: Sendable, Equatable {
    public let start: Date
    public let end: Date
    /// `0...100`，恒大于 0。
    public let loss: Double

    /// 保留一位小数，但不把极小的丢包写成 0，也不把未满的丢包写成 100%。
    public static func formattedPercent(_ loss: Double) -> String {
        if loss > 0, loss < 0.1 { return "<0.1%" }
        if loss >= 99.95, loss < 100 { return "99.9%" }
        return loss >= 100 ? "100.0%" : String(format: "%.1f%%", loss)
    }

    /// 没有采样或没有丢包的分桶不产生柱子；时间区间夹在窗口内且互不重叠。
    public static func bars(from series: [[Bucket]], window: HistoryWindow, end: Date) -> [LossBar] {
        let step = Double(window.step)
        let start = end.addingTimeInterval(-Double(window.rawValue))
        let last = Int((Double(window.rawValue) / step).rounded(.up)) - 1
        var peaks: [Int: Double] = [:]
        for bucket in series.joined() where bucket.samples > 0 && bucket.loss > 0 {
            let index = Int((bucket.date.timeIntervalSince(start) / step).rounded())
            // 恰好落在截止时刻的采样自成一桶，归入最后一格。
            guard index >= 0, index <= last + 1 else { continue }
            peaks[min(index, last), default: 0] = max(peaks[min(index, last)] ?? 0, min(bucket.loss, 100))
        }
        return peaks.sorted { $0.key < $1.key }.map { index, loss in
            let left = start.addingTimeInterval(Double(index) * step)
            return LossBar(start: left, end: min(left.addingTimeInterval(step), end), loss: loss)
        }
    }
}

public struct ChartPoint: Sendable, Equatable {
    public let date: Date
    public let value: Double
    /// 同一段内的点相连；段与段之间断开。
    public let segment: Int
    /// 前后都断开的单点画不出折线，需用小圆点表示。
    public let isIsolated: Bool

    /// 无均值的分桶与缺失的分桶都会断开折线。
    public static func points(from buckets: [Bucket], window: HistoryWindow) -> [ChartPoint] {
        // 每约 16 秒落库一次，15 秒分桶会周期性空出一格，不算中断。
        let maxGap = max(Double(window.step) * 1.5, 40)
        var segments: [[Bucket]] = []
        var previous: Bucket?
        for bucket in buckets {
            if bucket.average != nil {
                if let last = previous, last.average != nil,
                   bucket.date.timeIntervalSince(last.date) <= maxGap {
                    segments[segments.count - 1].append(bucket)
                } else {
                    segments.append([bucket])
                }
            }
            previous = bucket
        }
        return segments.enumerated().flatMap { index, items in
            items.compactMap { bucket in
                bucket.average.map {
                    ChartPoint(date: bucket.date, value: $0, segment: index, isIsolated: items.count == 1)
                }
            }
        }
    }
}
