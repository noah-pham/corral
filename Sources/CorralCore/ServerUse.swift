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
    /// Gaps shorter than this don't count: an agent that keeps asking for pages stays connected.
    static let gap: TimeInterval = 30

    private var last: [String: (name: String, isCertain: Bool, at: Date)] = [:]

    /// Who's connected to this server, or was in the last few minutes.
    func update(id: String, current: String?, now: Date) -> ServerUse.Client? {
        if let current { remember(id: id, name: current, isCertain: true, at: now) }
        guard let seen = last[id], now.timeIntervalSince(seen.at) < Self.memory else { return nil }
        let isConnected = now.timeIntervalSince(seen.at) < Self.gap
        return ServerUse.Client(name: seen.name, isConnected: isConnected, isCertain: isConnected && seen.isCertain, at: seen.at)
    }

    /// Something was using this server then, as far as anyone knows.
    func remember(id: String, name: String, isCertain: Bool, at: Date) {
        if let seen = last[id], seen.at > at { return }
        last[id] = (name, isCertain, at)
    }

    /// Forgets connections from too long ago to count.
    func expire(now: Date) {
        last = last.filter { now.timeIntervalSince($0.value.at) < Self.memory }
    }
}

/// Whether something may still be using a leaked server. Whatever started it has closed, but
/// another agent can have picked it up since, or a browser can have it open. A connection is
/// proof; an agent at work in the same worktree is a good guess.
struct ServerUse {
    struct Client {
        var name: String
        var isConnected: Bool
        /// Not so when it's another leaked server that may only be in use itself.
        var isCertain: Bool
        /// When it was last connected.
        var at: Date
    }

    /// How lately an agent has to have been active to count.
    static let recently: TimeInterval = 60 * 60
    private static let unknown = "Something"

    let records: [ProcessRecord]
    let ownUID: UInt32
    let now: Date
    let context: SnapshotContext

    /// Says why on each leaked group that may be in use.
    func mark(_ checkouts: [[ProcessGroup]]) -> [[ProcessGroup]] {
        var marked = checkouts
        // When each server in use was last seen to be, by id.
        var usedAt: [String: Date] = [:]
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
            // One left alone for longer isn't using anything.
            let recent = marked[index].filter { $0.agent.map { now.timeIntervalSince($0.lastActive) < Self.recently } ?? false }
            let agent = recent.max { ($0.agent!.lastActive, $1.id) < ($1.agent!.lastActive, $0.id) }
            for place in marked[index].indices where marked[index][place].bucket == .leaked {
                let id = marked[index][place].id
                // Asked every time, so it's remembered for when the agent closes.
                let client = context.client(id: id, current: clients[id], now: now)
                if let client, client.isConnected {
                    marked[index][place].inUse = InUse("\(client.name) is connected to it.", isCertain: client.isCertain)
                    usedAt[id] = client.at
                } else if let agent {
                    marked[index][place].inUse = InUse("“\(agent.displayTitle)” was active in the same worktree in the last hour.", isCertain: false)
                    usedAt[id] = now
                } else if let client {
                    marked[index][place].inUse = InUse("\(client.name) was connected to it a few minutes ago.", isCertain: false)
                    usedAt[id] = client.at
                }
            }
        }

        // A leaked server that another leaked one talks to is as much in use as that one is, and
        // since the same time, so two of them can't keep each other.
        var places: [String: (index: Int, place: Int)] = [:]
        for index in marked.indices {
            for place in marked[index].indices { places[marked[index][place].id] = (index, place) }
        }
        let sign = { (id: String) -> (Int, Date) in
            guard let at = usedAt[id], let spot = places[id], let inUse = marked[spot.index][spot.place].inUse else { return (0, .distantPast) }
            return (inUse.isCertain ? 2 : 1, at)
        }
        var isSettled = false
        while !isSettled {
            isSettled = true
            for (id, peers) in leakedPeers.sorted(by: { $0.key < $1.key }) {
                for peerID in peers.sorted() where sign(peerID) > sign(id) {
                    guard let spot = places[id], let other = places[peerID], let at = usedAt[peerID] else { continue }
                    let peer = marked[other.index][other.place]
                    let isCertain = peer.inUse?.isCertain == true
                    marked[spot.index][spot.place].inUse = InUse("\(peer.title) is connected to it.", isCertain: isCertain)
                    usedAt[id] = at
                    context.remember(id: id, name: peer.title, isCertain: isCertain, at: at)
                    isSettled = false
                }
            }
        }
        return marked
    }

    /// Open connections to the ports a group listens on, but not those between its own processes.
    private func connections(to group: ProcessGroup) -> [Connection] {
        // All of them: the group's own list is only what's worth showing.
        let ports = Set(group.processes.flatMap { context.listeningPorts($0.pid) })
        guard !ports.isEmpty else { return [] }
        let all = Set(group.processes.flatMap { context.connections($0.pid) })
        return all.filter { ports.contains($0.local) && !all.contains($0.reversed) }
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
