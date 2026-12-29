import Foundation
import Darwin

public enum ProbeRoutePolicy: String, Codable, CaseIterable, Sendable {
    case direct, proxy

    public var shortLabel: String { self == .direct ? "直连" : "代理" }
    public var formLabel: String { self == .direct ? "直连" : "跟随代理" }
}

public enum ProbeSiteValidationError: Error, Equatable, Sendable, LocalizedError {
    case invalidName, emptyURL, urlContainsWhitespace, invalidScheme, credentialsNotAllowed
    case invalidHost, invalidPort, tooManySites, cannotDeleteLastSite, cannotDisableAllSites, siteNotFound

    public var errorDescription: String? {
        switch self {
        case .invalidName: "名称需为 1–12 个字符"
        case .emptyURL: "请输入探测地址"
        case .urlContainsWhitespace: "地址不能包含空白字符"
        case .invalidScheme: "地址需以 https:// 或 http:// 开头"
        case .credentialsNotAllowed: "地址不能包含账号或密码"
        case .invalidHost: "地址主机名无效"
        case .invalidPort: "端口需在 1–65535 之间"
        case .tooManySites: "最多配置 6 个探测站点"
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

    public static let defaultSites: [ProbeSite] = [
        ProbeSite(id: "cn-direct", storageSlot: 1, name: "大陆",
                  url: "https://connect.rom.miui.com/generate_204", routePolicy: .direct, isBuiltIn: true),
        ProbeSite(id: "global-direct", storageSlot: 3, name: "海外",
                  url: "https://detectportal.firefox.com/success.txt", routePolicy: .direct, isBuiltIn: true),
        ProbeSite(id: "proxy-exit", storageSlot: 2, name: "代理",
                  url: "https://www.gstatic.com/generate_204", routePolicy: .proxy, isBuiltIn: true)
    ]

    /// 国内基础直连站点 300ms，海外直连、代理出口及自定义站点统一 500ms。
    public var latencyLimitMs: Double {
        id == "cn-direct" ? 300.0 : 500.0
    }

    public var chartMinScale: Double {
        id == "cn-direct" ? 100.0 : 400.0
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
    public static let maxSites = 6
    public static let initialCustomSlot = 4

    public static func loadSites(defaults: UserDefaults = .standard) -> [ProbeSite] {
        let jsonData: Data? = if let str = defaults.string(forKey: sitesKey) {
            Data(str.utf8)
        } else {
            defaults.data(forKey: sitesKey)
        }
        guard let jsonData,
              let decoded = try? JSONDecoder().decode([ProbeSite].self, from: jsonData),
              isValidSiteList(decoded) else {
            return ProbeSite.defaultSites
        }
        return decoded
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
        let highWaterNext = nextSlot(defaults: defaults)
        let restored = ProbeSite.defaultSites
        defaults.set(highWaterNext, forKey: nextSlotKey)
        saveSites(restored, defaults: defaults)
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

    public var id: String { site.id }

    public init(site: ProbeSite, target: String, measurement: Measurement?) {
        self.site = site
        self.target = target
        self.measurement = measurement
    }

    public var severity: Severity {
        guard site.isEnabled, let measurement else { return .healthy }
        return measurement.severity
    }

    public func tabStatus() -> (text: String, severity: Severity) {
        guard site.isEnabled else { return ("关", .healthy) }
        guard let measurement else { return ("…", .healthy) }
        if measurement.disconnected || measurement.severity == .critical {
            return ("断", .critical)
        }
        let text = measurement.avgLatencyMs.map { "\(Int($0.rounded()))ms" } ?? "—"
        return (text, measurement.severity)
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
              consecutiveAtOrAbove95 >= Self.recentWindow,
              recentAverage(Self.recentWindow) >= Self.threshold else { return nil }
        let average = recentAverage(Self.longWindow)
        return average >= Self.threshold ? average : nil
    }

    /// 最近 `count` 个样本的均值，仅在缓冲写满后调用。
    private func recentAverage(_ count: Int) -> Double {
        var sum = 0.0
        for offset in 1...count {
            sum += cpuSamples[(nextCPUIndex - offset + Self.longWindow) % Self.longWindow]
        }
        return sum / Double(count)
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
        let isExplicitlyDown: (SiteReading) -> Bool = { reading in
            guard let m = reading.measurement else { return false }
            return m.disconnected || m.severity == .critical
        }
        let downSites = allEnabled.filter(isExplicitlyDown)
        let warningSites = allEnabled.filter { !isExplicitlyDown($0) && $0.measurement?.severity == .warning }
        let healthySites = allEnabled.filter { !isExplicitlyDown($0) && $0.measurement?.severity == .healthy }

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
        if !baseDirectSites.isEmpty && baseDirectSites.allSatisfy(isExplicitlyDown) {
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

        if downSites.count == 1, let singleDown = downSites.first {
            severity = .warning
            alert = "\(singleDown.site.compactName)断"
            detail = "\(singleDown.site.name)断开"
            culpritSiteID = singleDown.site.id
            return
        }

        if case .cpuSustained(let avg, let thermallyThrottled) = system {
            let percent = Int(avg.rounded())
            severity = thermallyThrottled ? .critical : .warning
            alert = "CPU"
            if thermallyThrottled {
                detail = "CPU 持续满载 \(percent)%，并已触发系统热降频"
                shortDetail = "CPU 满载降频 \(percent)%"
            } else {
                detail = "CPU 持续满载 \(percent)%"
            }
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
        return !readings.contains { $0.site.isEnabled && $0.measurement?.avgLatencyMs != nil }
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
        let times = readings.filter(\.site.isEnabled)
            .compactMap { $0.measurement?.avgLatencyMs }
            .prefix(3)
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
        50, 100, 150, 200, 300, 400, 500, 600, 800,
        1000, 1200, 1500, 2000, 2500, 3000, 4000, 5000
    ]

    public static func niceUpperBound(peak: Double, minScale: Double) -> Double {
        let safePeak = peak.isFinite ? max(0, peak) : 0
        let safeMin = minScale.isFinite ? max(50, minScale) : 100
        let target = max(safeMin, safePeak * 1.10)
        if let matched = steps.first(where: { $0 >= target }) {
            return matched
        }
        return (target / 1000.0).rounded(.up) * 1000.0
    }

    public static func yAxisValues(scale: Double) -> [Double] {
        [0, scale / 2, scale]
    }
}
