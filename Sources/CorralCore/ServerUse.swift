import Foundation

/// One end of an open TCP connection, by the ports on both sides.
struct Connection: Hashable {
    let local: Int
    let remote: Int

    /// The same connection as the process at its other end sees it.
    var reversed: Connection { Connection(local: remote, remote: local) }
}

/// Remembers who was last connected to each leaked server. Connections come and go between
/// samples, and a server shouldn't go back to leaked in the gaps.
final class ClientTracker {
    static let memory: TimeInterval = 5 * 60

    private var last: [String: (name: String, at: Date)] = [:]

    /// Who's connected to this server, or was in the last few minutes.
    func update(id: String, current: String?, now: Date) -> ServerUse.Client? {
        if let current {
            last[id] = (current, now)
            return ServerUse.Client(name: current, isConnected: true)
        }
        guard let seen = last[id], now.timeIntervalSince(seen.at) < Self.memory else { return nil }
        return ServerUse.Client(name: seen.name, isConnected: false)
    }

    /// Forgets connections from too long ago to count.
    func expire(now: Date) {
        last = last.filter { now.timeIntervalSince($0.value.at) < Self.memory }
    }
}

/// Whether something may still be using a leaked server. Whatever started it has closed, but
/// another agent can have picked it up since, or a browser can have it open.
struct ServerUse {
    struct Client {
        var name: String
        var isConnected: Bool
    }

    private static let unknown = "Something"

    let records: [ProcessRecord]
    let ownUID: UInt32
    let now: Date
    let context: SnapshotContext

    /// Says why on each leaked group that may be in use.
    func mark(_ checkouts: [[ProcessGroup]]) -> [[ProcessGroup]] {
        var marked = checkouts
        var clients: [String: String] = [:]
        // Leaked servers that talk to other leaked servers, by the id of the one being talked to.
        var leakedPeers: [String: Set<String>] = [:]

        var owners: [Int32: ProcessGroup] = [:]
        for group in checkouts.joined() {
            for proc in group.processes { owners[proc.pid] = group }
        }
        var everyone: [Connection: ProcessRecord]?
        for group in checkouts.joined() where group.bucket == .leaked {
            let open = connections(to: group)
            guard !open.isEmpty else { continue }
            // Looking through every process is only worth it once something is connected.
            let table = everyone ?? connectionTable()
            everyone = table
            var names = Set<String>()
            for connection in open {
                let peer = table[connection.reversed]
                if let owner = peer.flatMap({ owners[$0.pid] }), owner.bucket == .leaked {
                    leakedPeers[group.id, default: []].insert(owner.id)
                } else {
                    names.insert(peer.map { name(of: $0, in: owners[$0.pid]) } ?? Self.unknown)
                }
            }
            // The same one every time, and one with a name if there is one.
            clients[group.id] = names.subtracting([Self.unknown]).min() ?? names.first
        }

        for index in marked.indices {
            let agents = marked[index].filter { $0.agent != nil }
            let agent = agents.first { $0.agent?.state == .working } ?? agents.first
            for place in marked[index].indices where marked[index][place].bucket == .leaked {
                let id = marked[index][place].id
                // Asked every time, so it's remembered for when the agent closes.
                let client = context.client(id: id, current: clients[id], now: now)
                if let client, client.isConnected {
                    marked[index][place].inUse = "\(client.name) is connected to it."
                } else if let agent {
                    marked[index][place].inUse = "“\(agent.displayTitle)” is open in the same worktree."
                } else if let client {
                    marked[index][place].inUse = "\(client.name) was connected to it a few minutes ago."
                }
            }
        }

        // A leaked server that only another leaked one talks to is as unused as that one is.
        var isSettled = false
        while !isSettled {
            isSettled = true
            let used = Dictionary(marked.joined().filter { $0.inUse != nil }.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            for index in marked.indices {
                for place in marked[index].indices where marked[index][place].inUse == nil {
                    guard let peer = leakedPeers[marked[index][place].id]?.sorted().compactMap({ used[$0] }).first else { continue }
                    marked[index][place].inUse = "\(peer) is connected to it."
                    isSettled = false
                }
            }
        }
        return marked
    }

    /// Open connections to the ports a group listens on, but not those between its own processes.
    private func connections(to group: ProcessGroup) -> [Connection] {
        guard !group.ports.isEmpty else { return [] }
        let all = Set(group.processes.flatMap { context.connections($0.pid) })
        return all.filter { group.ports.contains($0.local) && !all.contains($0.reversed) }
    }

    private func connectionTable() -> [Connection: ProcessRecord] {
        var table: [Connection: ProcessRecord] = [:]
        for record in records where record.uid == ownUID {
            for connection in context.connections(record.pid) { table[connection] = record }
        }
        return table
    }

    private func name(of peer: ProcessRecord, in group: ProcessGroup?) -> String {
        if let group { return group.agent == nil ? group.title : "“\(group.displayTitle)”" }
        // Safari's connections belong to WebKit, which other apps use too.
        if peer.executable.hasPrefix("com.apple.WebKit") { return "A browser" }
        return context.bundles.info(forExecutable: peer.path)?.name ?? (peer.executable.isEmpty ? Self.unknown : peer.executable)
    }
}
