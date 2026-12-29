import Foundation
import SQLite3

public enum HistoryWindow: Int, CaseIterable, Sendable {
    case quarter = 900, hour = 3600, day = 86400, week = 604800

    public var name: String {
        switch self {
        case .quarter: "15分"
        case .hour: "1小时"
        case .day: "24小时"
        case .week: "7天"
        }
    }

    var step: Int { self == .quarter ? 15 : rawValue / 96 }
}

public struct Bucket: Sendable, Equatable {
    public let date: Date
    public let average: Double?
    public let maximum: Double?
    public let loss: Double
    public let samples: Int
    public let responses: Int

    public init(date: Date, average: Double?, maximum: Double?, loss: Double, samples: Int, responses: Int) {
        self.date = date
        self.average = average
        self.maximum = maximum
        self.loss = loss
        self.samples = samples
        self.responses = responses
    }
}

/// 一个站点在时间窗内的分桶与统计。历史库每约 15 秒存一行区间均值，统计以行为单位，不是逐次探测明细。
public struct SlotSeries: Sendable, Equatable {
    public let slot: Int
    public let buckets: [Bucket]
    public let average: Double?
    public let p95: Double?
    public let loss: Double?

    public init(slot: Int, buckets: [Bucket], average: Double?, p95: Double?, loss: Double?) {
        self.slot = slot
        self.buckets = buckets
        self.average = average
        self.p95 = p95
        self.loss = loss
    }

    /// 升序第 `ceil(0.95 × N)` 项。
    static func p95(sorted values: [Double]) -> Double? {
        values.isEmpty ? nil : values[(95 * values.count + 99) / 100 - 1]
    }
}

public actor HistoryStore {
    public struct Failure: Error, Sendable, Equatable {
        public let code: Int32
        public let message: String

        init(_ db: OpaquePointer?, fallbackCode: Int32 = SQLITE_ERROR) {
            if let db {
                let err = sqlite3_errcode(db)
                code = err == SQLITE_OK ? fallbackCode : err
                message = sqlite3_errmsg(db).map { String(cString: $0) } ?? "sqlite error"
            } else {
                code = fallbackCode
                message = String(cString: sqlite3_errstr(fallbackCode))
            }
        }
    }

    private let db: OpaquePointer
    /// 打开时库内已用过的最大槽位，供配置迁移避开旧历史。
    public nonisolated let highestSlotAtOpen: Int

    public init(path: String? = nil, now: Date = Date()) throws {
        let location: String
        if let path {
            location = path
        } else {
            let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
                .appendingPathComponent("NanoParrot", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            location = directory.appendingPathComponent("history.sqlite3").path
        }
        var handle: OpaquePointer?
        let openCode = sqlite3_open(location, &handle)
        guard openCode == SQLITE_OK, let handle else {
            let failure = Failure(handle, fallbackCode: openCode)
            sqlite3_close(handle)
            throw failure
        }
        sqlite3_busy_timeout(handle, 1000)
        do {
            try Self.run(handle, """
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS history(
                  time REAL NOT NULL, layer INTEGER NOT NULL, latency REAL, jitter REAL, loss REAL, max_latency REAL,
                  PRIMARY KEY(time, layer)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS layer_time ON history(layer, time);
                """)
            try Self.ensureMaxLatencyColumn(handle)
            highestSlotAtOpen = try Self.highestSlot(handle)
            try Self.prune(handle, now)
        } catch {
            sqlite3_close(handle)
            throw error
        }
        db = handle
    }

    deinit { sqlite3_close(db) }

    private static func run(_ db: OpaquePointer, _ sql: String) throws {
        let rc = sqlite3_exec(db, sql, nil, nil, nil)
        guard rc == SQLITE_OK else { throw Failure(db, fallbackCode: rc) }
    }

    private static func ensureMaxLatencyColumn(_ db: OpaquePointer) throws {
        var statement: OpaquePointer?
        let prepCode = sqlite3_prepare_v2(db, "PRAGMA table_info(history)", -1, &statement, nil)
        guard prepCode == SQLITE_OK else { throw Failure(db, fallbackCode: prepCode) }
        defer { sqlite3_finalize(statement) }
        var hasMaxLatency = false
        while true {
            let stepCode = sqlite3_step(statement)
            if stepCode == SQLITE_DONE { break }
            guard stepCode == SQLITE_ROW else { throw Failure(db, fallbackCode: stepCode) }
            if let namePtr = sqlite3_column_text(statement, 1),
               String(cString: namePtr) == "max_latency" {
                hasMaxLatency = true
            }
        }
        if !hasMaxLatency {
            try run(db, "ALTER TABLE history ADD COLUMN max_latency REAL;")
        }
    }

    private static func highestSlot(_ db: OpaquePointer) throws -> Int {
        var statement: OpaquePointer?
        let prepCode = sqlite3_prepare_v2(db, "SELECT max(layer) FROM history", -1, &statement, nil)
        guard prepCode == SQLITE_OK else { throw Failure(db, fallbackCode: prepCode) }
        defer { sqlite3_finalize(statement) }
        let stepCode = sqlite3_step(statement)
        guard stepCode == SQLITE_ROW else { throw Failure(db, fallbackCode: stepCode) }
        return Int(sqlite3_column_int(statement, 0))
    }

    private static func prune(_ db: OpaquePointer, _ now: Date) throws {
        let cutoff = now.timeIntervalSince1970 - 30 * 86400
        try run(db, "DELETE FROM history WHERE time < \(cutoff)")
    }

    public func prune(now: Date = Date()) throws { try Self.prune(db, now) }

    public func record(_ readings: [SiteReading], at date: Date = Date()) throws {
        let enabled = readings.filter(\.site.isEnabled)
        guard !enabled.isEmpty else { return }
        let entries = enabled.map { (slot: $0.site.storageSlot, measurement: $0.measurement) }
        try record(slots: entries, at: date)
    }

    public func record(slots: [(slot: Int, measurement: Measurement?)], at date: Date = Date()) throws {
        guard !slots.isEmpty else { return }
        let placeholders = Array(repeating: "(?,?,?,?,?,?)", count: slots.count).joined(separator: ",")
        let sql = "INSERT OR REPLACE INTO history(time, layer, latency, jitter, loss, max_latency) VALUES \(placeholders)"
        var statement: OpaquePointer?
        let prepCode = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepCode == SQLITE_OK else { throw Failure(db, fallbackCode: prepCode) }
        defer { sqlite3_finalize(statement) }

        let ts = date.timeIntervalSince1970
        for (idx, item) in slots.enumerated() {
            let base = Int32(idx * 6 + 1)
            sqlite3_bind_double(statement, base, ts)
            sqlite3_bind_int(statement, base + 1, Int32(item.slot))
            guard let m = item.measurement else { continue }
            if let avg = m.avgLatencyMs { sqlite3_bind_double(statement, base + 2, avg) }
            if let jitter = m.jitterMs { sqlite3_bind_double(statement, base + 3, jitter) }
            sqlite3_bind_double(statement, base + 4, m.loss)
            if let peak = m.maxLatencyMs ?? m.avgLatencyMs {
                sqlite3_bind_double(statement, base + 5, peak)
            }
        }
        let stepCode = sqlite3_step(statement)
        guard stepCode == SQLITE_DONE else { throw Failure(db, fallbackCode: stepCode) }
    }

    public func buckets(slot: Int, window: HistoryWindow, now: Date = Date()) throws -> [Bucket] {
        let sql = """
            SELECT CAST((time - ?1) / ?2 AS INTEGER), avg(latency), max(COALESCE(max_latency, latency)),
                   avg(loss), count(*), count(latency)
            FROM history WHERE layer = ?3 AND time > ?1 AND time <= ?4 AND loss IS NOT NULL
            GROUP BY 1 ORDER BY 1
            """
        var statement: OpaquePointer?
        let prepCode = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepCode == SQLITE_OK else { throw Failure(db, fallbackCode: prepCode) }
        defer { sqlite3_finalize(statement) }
        let start = now.timeIntervalSince1970 - Double(window.rawValue)
        sqlite3_bind_double(statement, 1, start)
        sqlite3_bind_double(statement, 2, Double(window.step))
        sqlite3_bind_int(statement, 3, Int32(slot))
        sqlite3_bind_double(statement, 4, now.timeIntervalSince1970)
        var output: [Bucket] = []
        while true {
            let stepCode = sqlite3_step(statement)
            switch stepCode {
            case SQLITE_DONE: return output
            case SQLITE_ROW:
                let time = start + sqlite3_column_double(statement, 0) * Double(window.step)
                let count = Int(sqlite3_column_int(statement, 5))
                output.append(Bucket(date: Date(timeIntervalSince1970: time),
                                     average: count > 0 ? sqlite3_column_double(statement, 1) : nil,
                                     maximum: count > 0 ? sqlite3_column_double(statement, 2) : nil,
                                     loss: sqlite3_column_double(statement, 3),
                                     samples: Int(sqlite3_column_int(statement, 4)), responses: count))
            default: throw Failure(db, fallbackCode: stepCode)
            }
        }
    }

    /// 以同一个截止时间返回一层内全部站点的分桶与统计。
    public func series(slots: [Int], window: HistoryWindow, now: Date = Date()) throws -> [SlotSeries] {
        try slots.map { slot in
            let buckets = try buckets(slot: slot, window: window, now: now)
            let rows = try statistics(slot: slot, window: window, now: now)
            return SlotSeries(slot: slot, buckets: buckets, average: rows.average, p95: rows.p95, loss: rows.loss)
        }
    }

    private func statistics(
        slot: Int, window: HistoryWindow, now: Date
    ) throws -> (average: Double?, p95: Double?, loss: Double?) {
        let sql = "SELECT latency, loss FROM history WHERE layer = ?1 AND time > ?2 AND time <= ?3 AND loss IS NOT NULL"
        var statement: OpaquePointer?
        let prepCode = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard prepCode == SQLITE_OK else { throw Failure(db, fallbackCode: prepCode) }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, Int32(slot))
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970 - Double(window.rawValue))
        sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
        var latencies: [Double] = []
        var lossTotal = 0.0
        var rows = 0
        while true {
            let stepCode = sqlite3_step(statement)
            if stepCode == SQLITE_DONE { break }
            guard stepCode == SQLITE_ROW else { throw Failure(db, fallbackCode: stepCode) }
            if sqlite3_column_type(statement, 0) != SQLITE_NULL {
                latencies.append(sqlite3_column_double(statement, 0))
            }
            lossTotal += sqlite3_column_double(statement, 1)
            rows += 1
        }
        latencies.sort()
        return (
            latencies.isEmpty ? nil : latencies.reduce(0, +) / Double(latencies.count),
            SlotSeries.p95(sorted: latencies),
            rows == 0 ? nil : lossTotal / Double(rows)
        )
    }
}
