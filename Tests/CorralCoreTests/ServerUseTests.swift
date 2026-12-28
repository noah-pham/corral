@testable import CorralCore
import Darwin
import Foundation
import Testing

/// A server whose starter has closed is leaked, unless something may still be using it.
struct ServerUseTests {
    let mb: UInt64 = 1 << 20
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let node = "/opt/homebrew/bin/node"
    let claude = "/Users/me/.local/share/claude/versions/2.1.300"

    func proc(_ pid: Int32, _ ppid: Int32, _ path: String, _ args: [String], cwd: String? = nil, uid: UInt32 = 501) -> ProcessRecord {
        ProcessRecord(pid: pid, ppid: ppid, uid: uid, startedAt: now.addingTimeInterval(-3600), path: path, args: args, cwd: cwd, footprint: 100 * mb)
    }

    func server(_ pid: Int32, in folder: String) -> ProcessRecord {
        proc(pid, 1, node, ["node", folder + "/node_modules/vite/bin/vite.js"], cwd: folder)
    }

    func build(_ records: [ProcessRecord], _ context: FakeContext, at time: Date? = nil) -> Snapshot {
        let launchd = proc(1, 0, "/sbin/launchd", ["launchd"], uid: 0)
        let system = SystemMemory(physical: 48 << 30, used: 30 << 30, swapUsed: 0, swapTotal: 0, pressure: .normal)
        return SnapshotBuilder(records: [launchd] + records, system: system, now: time ?? now, ownUID: 501, context: context).build()
    }

    func group(_ pid: Int32, in snapshot: Snapshot) throws -> ProcessGroup {
        try #require(snapshot.checkouts.flatMap(\.groups).first { $0.rootPID == pid })
    }

    @Test func anAgentInTheSameWorktreeMayUseIt() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.repo("meadow", worktrees: [("meadow/.claude/worktrees/barn", "barn")])
        let worktree = repo + "/.claude/worktrees/barn"
        let context = FakeContext()
        context.sessions[310] = SessionInfo(id: "s", title: "Fix login", cwd: worktree, state: .idle, lastActive: now.addingTimeInterval(-3000))
        let shell = proc(309, 1, "/bin/zsh", ["-zsh"], cwd: worktree)
        let agent = proc(310, 309, claude, ["claude"], cwd: worktree)

        let beside = try group(300, in: build([server(300, in: worktree), shell, agent], context))
        #expect(beside.bucket == .leaked)
        #expect(!beside.isLeaked)
        #expect(beside.inUse == InUse("“Fix login” was active in the same worktree in the last hour.", isCertain: false))
        #expect(StopPolicy.of(beside) == .stop, "it can still be stopped by hand")

        let elsewhere = try group(300, in: build([server(300, in: repo), shell, agent], context))
        #expect(elsewhere.isLeaked, "an agent in another worktree says nothing about it")
        context.sessions[310]?.lastActive = now.addingTimeInterval(-3700)
        let idle = try group(300, in: build([server(300, in: worktree), shell, agent], context))
        #expect(idle.isLeaked, "nor does one nobody has used for an hour")
        let alone = try group(300, in: build([server(300, in: worktree)], context))
        #expect(alone.isLeaked, "nor does one that has closed")
    }

    @Test func whateverIsConnectedUsesIt() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.repo("meadow")
        let other = try sandbox.repo("api")
        let context = FakeContext()
        context.listening = [300: [5173]]
        context.open = [300: [Connection(local: 5173, remote: 60001)]]
        let leaked = server(300, in: repo)
        #expect(try group(300, in: build([leaked], context)).inUse?.reason == "Something is connected to it.", "another device, say")

        let safari = proc(400, 1, "/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.Networking", [])
        context.open[400] = [Connection(local: 60001, remote: 5173)]
        #expect(try group(300, in: build([leaked, safari], context)).inUse?.reason == "A browser is connected to it.")

        // A command an agent in another worktree runs.
        context.sessions[410] = SessionInfo(id: "s", title: "Fix login", cwd: other, state: .working, lastActive: now)
        let records = [leaked, proc(409, 1, "/bin/zsh", ["-zsh"], cwd: other), proc(410, 409, claude, ["claude"], cwd: other), proc(400, 410, "/usr/bin/curl", ["curl"], cwd: other)]
        #expect(try group(300, in: build(records, context)).inUse?.reason == "“Fix login” is connected to it.")
    }

    @Test func itsOwnConnectionsDoNotCount() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.repo("meadow")
        let context = FakeContext()
        context.listening = [300: [5173]]
        // Its helper talks to it, and it talks to a database and the web.
        context.open = [
            300: [Connection(local: 5173, remote: 60001), Connection(local: 60002, remote: 5432), Connection(local: 60003, remote: 443)],
            301: [Connection(local: 60001, remote: 5173)],
        ]
        let helper = proc(301, 300, repo + "/node_modules/esbuild/bin/esbuild", ["esbuild"], cwd: repo)
        #expect(try group(300, in: build([server(300, in: repo), helper], context)).isLeaked)
    }

    @Test func leakedServersDoNotKeepEachOther() throws {
        let sandbox = try Sandbox()
        let web = try sandbox.repo("web")
        let api = try sandbox.repo("api")
        let context = FakeContext()
        context.listening = [300: [5173], 310: [8787]]
        context.open = [300: [Connection(local: 60001, remote: 8787)], 310: [Connection(local: 8787, remote: 60001)]]
        let records = [server(300, in: web), server(310, in: api)]
        let unused = build(records, context)
        #expect(try group(300, in: unused).isLeaked)
        #expect(try group(310, in: unused).isLeaked)

        context.open[300]?.append(Connection(local: 5173, remote: 60009))
        let used = build(records, context)
        #expect(try !group(300, in: used).isLeaked)
        #expect(try group(310, in: used).inUse?.reason == "vite :5173 is connected to it.", "what the one in use needs is in use too")
    }

    /// A page's server asks its own server for data now and then, not all the time.
    @Test func whatAServerInUseNeedsStaysInUseBetweenRequests() throws {
        let sandbox = try Sandbox()
        let web = try sandbox.repo("web")
        let api = try sandbox.repo("api")
        let context = FakeContext()
        context.listening = [300: [5173], 310: [8787]]
        let tab = Connection(local: 5173, remote: 60009)
        context.open = [300: [tab, Connection(local: 60001, remote: 8787)], 310: [Connection(local: 8787, remote: 60001)]]
        let records = [server(300, in: web), server(310, in: api)]
        _ = build(records, context)
        #expect(try group(310, in: build(records, context, at: now.addingTimeInterval(120))).inUse?.isCertain == true, "still connected, so still in use")
        context.open = [300: [tab]]
        #expect(try group(310, in: build(records, context, at: now.addingTimeInterval(130))).inUse?.isCertain == true)
        #expect(try group(310, in: build(records, context, at: now.addingTimeInterval(240))).inUse?.isCertain == false)
        #expect(try group(310, in: build(records, context, at: now.addingTimeInterval(421))).isLeaked)
    }

    @Test func leakedServersThatTalkToEachOtherAreForgottenTogether() throws {
        let sandbox = try Sandbox()
        let web = try sandbox.repo("web")
        let api = try sandbox.repo("api")
        let context = FakeContext()
        context.listening = [300: [5173], 310: [8787]]
        let both = [
            Connection(local: 60001, remote: 8787), Connection(local: 5173, remote: 60002),
        ]
        let back = [Connection(local: 8787, remote: 60001), Connection(local: 60002, remote: 5173)]
        context.open = [300: both + [Connection(local: 5173, remote: 60009)], 310: back]
        let records = [server(300, in: web), server(310, in: api)]
        #expect(try !group(310, in: build(records, context)).isLeaked)
        // The tab closes. They stay connected to each other, and nobody uses either.
        context.open = [300: both, 310: back]
        for seconds in stride(from: 10.0, through: 290, by: 10) {
            #expect(try !group(310, in: build(records, context, at: now.addingTimeInterval(seconds))).isLeaked)
        }
        let later = build(records, context, at: now.addingTimeInterval(301))
        #expect(try group(300, in: later).isLeaked)
        #expect(try group(310, in: later).isLeaked)
    }

    /// The row shows a few ports. A connection to any other counts just as much.
    @Test func everyPortCounts() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.repo("meadow")
        let context = FakeContext()
        context.listening = [300: [5173, 51234]]
        context.open = [300: [Connection(local: 51234, remote: 60001)]]
        let used = try group(300, in: build([server(300, in: repo)], context))
        #expect(used.ports == [5173])
        #expect(!used.isLeaked)
    }

    @Test func aConnectionIsRememberedForAFewMinutes() throws {
        let sandbox = try Sandbox()
        let repo = try sandbox.repo("meadow")
        let context = FakeContext()
        context.listening = [300: [5173]]
        context.open = [300: [Connection(local: 5173, remote: 60001)]]
        let records = [server(300, in: repo)]
        _ = build(records, context)
        context.open = [:]
        #expect(try group(300, in: build(records, context, at: now.addingTimeInterval(10))).inUse?.isCertain == true, "a short gap doesn't count")
        #expect(try group(300, in: build(records, context, at: now.addingTimeInterval(60))).inUse?.isCertain == false)
        #expect(try group(300, in: build(records, context, at: now.addingTimeInterval(60))).inUse?.reason == "Something was connected to it a few minutes ago.")
        #expect(try group(300, in: build(records, context, at: now.addingTimeInterval(301))).isLeaked)
    }

    /// Both ends of a real connection, read from the kernel.
    @Test func readsOpenConnections() throws {
        func address(_ port: UInt16) -> sockaddr_in {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            return address
        }
        func with(_ address: inout sockaddr_in, _ call: (UnsafeMutablePointer<sockaddr>) -> Int32) -> Int32 {
            withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1, call) }
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        let client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener); close(client) }
        var end = address(0)
        try #require(with(&end) { bind(listener, $0, length) } == 0)
        try #require(listen(listener, 1) == 0)
        try #require(with(&end) { getsockname(listener, $0, &length) } == 0)
        let port = Int(UInt16(bigEndian: end.sin_port))
        #expect(ProcessIdentity.listeningPorts(of: getpid()).contains(port))
        #expect(!ProcessIdentity.connections(of: getpid()).contains { $0.local == port }, "nobody is connected yet")

        try #require(with(&end) { connect(client, $0, length) } == 0)
        let accepted = accept(listener, nil, nil)
        defer { close(accepted) }
        let open = ProcessIdentity.connections(of: getpid())
        let served = try #require(open.first { $0.local == port })
        #expect(open.contains(served.reversed))
    }
}
