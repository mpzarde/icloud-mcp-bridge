import Foundation

public struct ActivityEntry: Codable, Sendable, Identifiable {
    public var id: UUID = UUID()
    public var time: Date
    public var client: String
    public var remote: String
    public var method: String
    public var tool: String?
    public var ok: Bool
    public var durationMs: Int
    public var error: String?
}

public struct ClientSummary: Codable, Sendable, Identifiable {
    public var id: String { "\(name)|\(remote)" }
    public var name: String
    public var version: String
    public var userAgent: String
    public var remote: String
    public var firstSeen: Date
    public var lastSeen: Date
    public var requests: Int
}

public struct ActivityTotals: Codable, Sendable {
    public var requests = 0
    public var toolCalls = 0
    public var errors = 0
    public var lastRequestAt: Date?

    public init() {}
}

public struct ActivitySnapshot: Codable, Sendable {
    public var entries: [ActivityEntry]
    public var clients: [ClientSummary]
    public var totals: ActivityTotals

    public init(entries: [ActivityEntry] = [], clients: [ClientSummary] = [], totals: ActivityTotals = .init()) {
        self.entries = entries
        self.clients = clients
        self.totals = totals
    }
}

/// Recent MCP requests and the clients that made them, in memory. The server is
/// stateless, so a "client" is identified by where it comes from and its
/// User-Agent; its name comes from the clientInfo it sent at initialize.
public final class ActivityLog: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var entries: [ActivityEntry] = []
    private var clients: [String: ClientSummary] = [:]
    private var totals = ActivityTotals()

    public init(capacity: Int = 500) { self.capacity = capacity }

    private static func key(remote: String, userAgent: String) -> String { "\(remote)|\(userAgent)" }

    public func noteInitialize(remote: String, userAgent: String, name: String, version: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = Self.key(remote: remote, userAgent: userAgent)
        let now = Date()
        var client = clients[key] ?? ClientSummary(name: name, version: version, userAgent: userAgent, remote: remote,
                                                   firstSeen: now, lastSeen: now, requests: 0)
        client.name = name
        client.version = version
        clients[key] = client
    }

    public func record(remote: String, userAgent: String, method: String, tool: String?, ok: Bool,
                       started: Date, error: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let key = Self.key(remote: remote, userAgent: userAgent)
        var client = clients[key] ?? ClientSummary(name: userAgent.isEmpty ? "unknown" : userAgent, version: "",
                                                   userAgent: userAgent, remote: remote,
                                                   firstSeen: now, lastSeen: now, requests: 0)
        client.lastSeen = now
        client.requests += 1
        clients[key] = client

        totals.requests += 1
        if tool != nil { totals.toolCalls += 1 }
        if !ok { totals.errors += 1 }
        totals.lastRequestAt = now

        entries.append(ActivityEntry(time: now, client: client.name, remote: remote, method: method, tool: tool, ok: ok,
                                     durationMs: Int(now.timeIntervalSince(started) * 1000), error: error))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }

    public func snapshot(limit: Int = 200) -> ActivitySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return ActivitySnapshot(entries: Array(entries.suffix(limit).reversed()),
                                clients: clients.values.sorted { $0.lastSeen > $1.lastSeen },
                                totals: totals)
    }

    public var currentTotals: ActivityTotals {
        lock.lock()
        defer { lock.unlock() }
        return totals
    }
}
