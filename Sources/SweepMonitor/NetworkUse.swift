import Foundation
import Network

/// Bytes a process has sent and received over the connections it has open right now, as `nettop` counts them.
/// (nettop adds up open flows only: when a connection closes, its bytes drop out of the process's total.)
public struct ProcessTraffic: Sendable, Equatable {
    /// One open connection or socket, named the way nettop lists it ("tcp4 10.0.0.2:52000<->17.1.2.3:443").
    public struct Flow: Sendable, Equatable {
        public let id: String
        public let bytesIn: UInt64
        public let bytesOut: UInt64

        public init(id: String, bytesIn: UInt64, bytesOut: UInt64) {
            self.id = id
            self.bytesIn = bytesIn
            self.bytesOut = bytesOut
        }
    }

    public let pid: pid_t
    public let name: String
    public let bytesIn: UInt64
    public let bytesOut: UInt64
    /// The flows the totals are made of; empty when the reading didn't list them.
    public let flows: [Flow]

    public init(pid: pid_t, name: String, bytesIn: UInt64, bytesOut: UInt64, flows: [Flow] = []) {
        self.pid = pid
        self.name = name
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
        self.flows = flows
    }
}

public enum NetworkReader {
    public typealias Run = @Sendable (String, [String]) -> String?

    /// One reading of every process's traffic, flow by flow, or `nil` if nettop failed. Read-only; needs no
    /// special permission.
    public static func read(run: Run = SensorLog.runCommand) -> [ProcessTraffic]? {
        run("/usr/bin/nettop", ["-L", "1", "-n", "-x", "-J", "bytes_in,bytes_out"]).map(parse)
    }

    /// `nettop -L 1 -x -J bytes_in,bytes_out` prints ",bytes_in,bytes_out," then "name.pid,in,out," per process,
    /// each followed by its flows, "tcp4 local<->remote,in,out," (empty numbers for sockets that moved nothing).
    static func parse(_ output: String) -> [ProcessTraffic] {
        var processes: [ProcessTraffic] = []
        var current: (pid: pid_t, name: String, bytesIn: UInt64, bytesOut: UInt64)?
        var flows: [ProcessTraffic.Flow] = []
        func finish() {
            if let current {
                processes.append(ProcessTraffic(pid: current.pid, name: current.name, bytesIn: current.bytesIn,
                                                bytesOut: current.bytesOut, flows: flows))
            }
            current = nil
            flows = []
        }
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 3 else { continue }
            // A flow line belongs to the process above it. (Checked first: an IPv6 flow such as
            // "tcp6 fe80::1.5000<->fe80::2.443" would otherwise read as a process with ID 443.)
            if fields[0].contains("<->") {
                if current != nil {
                    flows.append(ProcessTraffic.Flow(id: String(fields[0]), bytesIn: UInt64(fields[1]) ?? 0,
                                                     bytesOut: UInt64(fields[2]) ?? 0))
                }
                continue
            }
            finish()
            guard let dot = fields[0].lastIndex(of: "."), let pid = pid_t(fields[0][fields[0].index(after: dot)...]),
                  let bytesIn = UInt64(fields[1]), let bytesOut = UInt64(fields[2]) else { continue }
            current = (pid, String(fields[0][..<dot]), bytesIn, bytesOut)
        }
        finish()
        return processes
    }

    /// Whether the Mac is on a connection the system marks as expensive (an iPhone hotspot, a cellular modem).
    public static func isOnExpensiveNetwork(timeout: TimeInterval = 1) -> Bool {
        let monitor = NWPathMonitor()
        let found = DispatchSemaphore(value: 0)
        let result = LockedFlag()
        monitor.pathUpdateHandler = { path in
            result.set(path.status == .satisfied && path.isExpensive)
            found.signal()
        }
        monitor.start(queue: DispatchQueue(label: "sweep.network-path"))
        _ = found.wait(timeout: .now() + timeout)
        monitor.cancel()
        return result.value
    }
}

final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set(_ new: Bool) { lock.withLock { flag = new } }
}

/// Turns nettop readings into bytes per app between readings.
///
/// nettop's numbers are what each open flow has moved so far, and a process's total is the sum of its open
/// flows, so a total that went down only means a connection closed. The ledger therefore compares flow by flow:
/// a flow seen last time counts what it grew by, and a new one counts in full, since it opened after the last
/// reading. A process seen for the first time counts in full for the same reason.
public struct TrafficLedger: Sendable {
    private var previous: [pid_t: ProcessTraffic] = [:]
    private var hasBaseline = false

    public init() {}

    /// Bytes received and sent per app since the last call; the first call is the baseline.
    public mutating func add(_ readings: [ProcessTraffic], app: (pid_t) -> EnergyApp) -> [EnergyApp: (received: UInt64, sent: UInt64)] {
        defer {
            previous = Dictionary(readings.map { ($0.pid, $0) }, uniquingKeysWith: { _, last in last })
            hasBaseline = true
        }
        guard hasBaseline else { return [:] }
        var used: [EnergyApp: (received: UInt64, sent: UInt64)] = [:]
        for reading in readings {
            // The same process ID with another name is a new process.
            let before = previous[reading.pid].flatMap { $0.name == reading.name ? $0 : nil }
            let (received, sent) = Self.moved(from: before, to: reading)
            guard received + sent > 0 else { continue }
            let owner = app(reading.pid)
            let total = used[owner] ?? (0, 0)
            used[owner] = (total.received + received, total.sent + sent)
        }
        return used
    }

    static func moved(from before: ProcessTraffic?, to now: ProcessTraffic) -> (received: UInt64, sent: UInt64) {
        guard let before else { return (now.bytesIn, now.bytesOut) }
        guard !now.flows.isEmpty || !before.flows.isEmpty else {
            // Without the flows, only growth is certain: a smaller total may just mean a connection closed.
            return (now.bytesIn - min(now.bytesIn, before.bytesIn), now.bytesOut - min(now.bytesOut, before.bytesOut))
        }
        func byID(_ flows: [ProcessTraffic.Flow]) -> [String: (bytesIn: UInt64, bytesOut: UInt64)] {
            var totals: [String: (bytesIn: UInt64, bytesOut: UInt64)] = [:]
            for flow in flows {
                let total = totals[flow.id] ?? (0, 0)
                totals[flow.id] = (total.bytesIn + flow.bytesIn, total.bytesOut + flow.bytesOut)
            }
            return totals
        }
        let earlier = byID(before.flows)
        var received: UInt64 = 0, sent: UInt64 = 0
        for (id, bytes) in byID(now.flows) {
            let was = earlier[id] ?? (0, 0)
            if bytes.bytesIn >= was.bytesIn && bytes.bytesOut >= was.bytesOut {
                received += bytes.bytesIn - was.bytesIn
                sent += bytes.bytesOut - was.bytesOut
            } else {
                // Fewer bytes under the same name: the old connection closed and a new one reused its addresses.
                received += bytes.bytesIn
                sent += bytes.bytesOut
            }
        }
        return (received, sent)
    }
}

/// Days of network use per app, by the hour, and what was used on expensive connections.
public struct NetworkHistory: Codable, Sendable, Equatable {
    public struct Hour: Codable, Sendable, Equatable {
        public let start: Date
        /// Bytes received and sent per app key.
        public var received: [String: UInt64] = [:]
        public var sent: [String: UInt64] = [:]
        /// Bytes used per app key while on an expensive connection (a hotspot).
        public var expensive: [String: UInt64] = [:]
    }

    public private(set) var hours: [Hour] = []
    public private(set) var apps: [String: EnergyApp] = [:]

    public init() {}

    public static let keepDays = 30.0

    public mutating func record(_ used: [EnergyApp: (received: UInt64, sent: UInt64)], expensive: Bool, at date: Date) {
        let start = Calendar.current.dateInterval(of: .hour, for: date)?.start ?? date
        if hours.last?.start != start { hours.append(Hour(start: start)) }
        var hour = hours.removeLast()
        for (app, bytes) in used {
            apps[app.key] = app
            hour.received[app.key, default: 0] += bytes.received
            hour.sent[app.key, default: 0] += bytes.sent
            if expensive { hour.expensive[app.key, default: 0] += bytes.received + bytes.sent }
        }
        hours.append(hour)
        let cutoff = date.addingTimeInterval(-Self.keepDays * 86_400)
        hours.removeAll { $0.start < cutoff }
        let seen = Set(hours.flatMap { Array($0.received.keys) + Array($0.sent.keys) })
        apps = apps.filter { seen.contains($0.key) }
    }

    public mutating func clear() { self = NetworkHistory() }

    public struct Usage: Identifiable, Sendable, Equatable {
        public let app: EnergyApp
        public let received: UInt64
        public let sent: UInt64
        public var total: UInt64 { received + sent }
        public var id: String { app.key }
    }

    /// Apps by bytes used since `date`; with `expensiveOnly`, only what was used on a hotspot.
    public func usage(since date: Date, expensiveOnly: Bool = false) -> [Usage] {
        var received: [String: UInt64] = [:], sent: [String: UInt64] = [:]
        for hour in hours where hour.start.addingTimeInterval(3_600) > date {
            if expensiveOnly {
                for (key, bytes) in hour.expensive { received[key, default: 0] += bytes }
            } else {
                for (key, bytes) in hour.received { received[key, default: 0] += bytes }
                for (key, bytes) in hour.sent { sent[key, default: 0] += bytes }
            }
        }
        return Set(received.keys).union(sent.keys).compactMap { key in
            apps[key].map { Usage(app: $0, received: received[key] ?? 0, sent: sent[key] ?? 0) }
        }
        .filter { $0.total > 0 }
        .sorted { $0.total > $1.total }
    }

    /// Bytes used per hour since `date`, oldest first, for the chart.
    public func perHour(since date: Date) -> [(start: Date, bytes: UInt64)] {
        hours.filter { $0.start.addingTimeInterval(3_600) > date }.map { hour in
            (hour.start, hour.received.values.reduce(0, +) + hour.sent.values.reduce(0, +))
        }
    }
}
