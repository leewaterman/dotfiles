import CryptoKit
import Darwin
import Foundation

struct AgentLayout {
    let folder: URL
    let prefix: String
    let publicPort: Int
    let privatePort: Int
    let publicHost: String
    let allowTailscale: Bool

    static func production(home: URL) -> Self {
        .init(folder: home.appendingPathComponent("Library/LaunchAgents"), prefix: "local.qwen4",
              publicPort: 8080, privatePort: 18080, publicHost: "0.0.0.0", allowTailscale: true)
    }

    func label(_ job: Job) -> String { "\(prefix).\(job.rawValue)" }
    func plist(_ job: Job) -> URL { folder.appendingPathComponent("\(label(job)).plist") }
}

private struct Agent: Decodable {
    let label: String
    let arguments: [String]
    let runAtLoad: Bool?
    let program: String?
    let disabled: Bool?

    enum CodingKeys: String, CodingKey {
        case label = "Label", arguments = "ProgramArguments", runAtLoad = "RunAtLoad"
        case program = "Program", disabled = "Disabled"
    }
    var binary: String { arguments[0] }

    func value(_ long: String, _ short: String? = nil) -> String? {
        let matches = arguments.indices.filter { arguments[$0] == long || arguments[$0] == short }
        guard matches.count == 1, let index = matches.first, index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}

struct APICheck {
    static let llamaContext = 65_536
    static let splashContext = 131_072
    let model: String
    let splashModel: String
    let publicPort: Int
    let privatePort: Int

    private struct Health: Decodable { let status: String }
    private struct Models: Decodable {
        struct Model: Decodable { let id: String; let context_length: Int?; let max_model_len: Int? }
        let data: [Model]
    }
    private struct Props: Decodable {
        struct Settings: Decodable { let n_ctx: Int }
        let default_generation_settings: Settings
    }

    func verify(_ job: Job, get: (Int, String) async throws -> Data) async throws {
        let port = job == .splash ? privatePort : publicPort
        let health = try await get(port, "/health")
        guard try JSONDecoder().decode(Health.self, from: health).status == "ok" else {
            throw Problem("The service has not reported healthy.")
        }
        let listing = try await get(port, "/v1/models")
        let expected = job == .splash ? splashModel : model
        let entries = try JSONDecoder().decode(Models.self, from: listing).data.filter { $0.id == expected }
        guard entries.count == 1 else { throw Problem("The exact expected model ID is missing or duplicated.") }
        if job == .llama {
            let props = try await get(port, "/props")
            guard try JSONDecoder().decode(Props.self, from: props).default_generation_settings.n_ctx == Self.llamaContext else {
                throw Problem("llama.cpp did not report a 65,536-token context.")
            }
        } else {
            let values = [entries[0].context_length, entries[0].max_model_len].compactMap { $0 }
            guard !values.isEmpty, values.allSatisfy({ $0 == Self.splashContext }) else {
                throw Problem("Splash did not report a 131,072-token context.")
            }
        }
    }
}

final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class MacSystem: SwitchSystem {
    private let layout: AgentLayout
    private let agents: [Job: Agent]
    private let agentBytes: [Job: Data]
    private let relayDigest: SHA256.Digest
    private let api: APICheck
    private let session: URLSession
    private let llamaExecutable: String
    private let splashExecutable: String
    private let splashEngine: String
    let fingerprint: String

    init(layout: AgentLayout) throws {
        self.layout = layout
        guard (try Self.command("/bin/launchctl", ["manageruid"])).text.trimmingCharacters(in: .whitespacesAndNewlines) == String(getuid()),
              (try Self.command("/bin/launchctl", ["managername"])).text.trimmingCharacters(in: .whitespacesAndNewlines) == "Aqua" else {
            throw Problem("The app is not in the user’s GUI launchd session.")
        }
        var loaded: [Job: Agent] = [:]
        var agentBytes: [Job: Data] = [:]
        var hash = SHA256()
        for job in Job.allCases {
            let data = try Data(contentsOf: layout.plist(job))
            let agent = try PropertyListDecoder().decode(Agent.self, from: data)
            guard agent.label == layout.label(job), agent.runAtLoad == true,
                  agent.program == nil, agent.disabled != true, let binary = agent.arguments.first,
                  binary.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: binary) else {
                throw Problem("The \(job.rawValue) launch agent does not match the expected layout.")
            }
            hash.update(data: Data(SHA256.hash(data: data)))
            agentBytes[job] = data
            loaded[job] = agent
        }
        guard let llama = loaded[.llama], let splash = loaded[.splash], let relay = loaded[.relay],
              let model = llama.value("--model", "-m"), let splashModel = splash.value("--model"),
              let weights = splash.value("--model-dir"), let draft = splash.value("--draft-model"),
              !llama.arguments.contains(where: { ["--alias", "-a", "--api-key", "--api-key-file"].contains($0.split(separator: "=", maxSplits: 1).first.map(String.init) ?? "") }),
              llama.value("--ctx-size", "-c") == String(APICheck.llamaContext),
              llama.value("--host") == layout.publicHost, llama.value("--port") == String(layout.publicPort),
              splash.arguments.dropFirst().first == "serve", splash.value("--host") == "127.0.0.1",
              splash.value("--port") == String(layout.privatePort), splash.value("--max-context") == String(APICheck.splashContext),
              relay.arguments.count == 3, relay.arguments[1] == "-u", relay.arguments[2].hasSuffix(".py"),
              [model, weights, draft, relay.arguments[2]].allSatisfy({ $0.hasPrefix("/") && FileManager.default.isReadableFile(atPath: $0) }) else {
            throw Problem("Agent settings or model files do not match the required ports, model and context.")
        }
        self.llamaExecutable = URL(fileURLWithPath: llama.binary).resolvingSymlinksInPath().path
        let splashFormula = URL(fileURLWithPath: splash.binary).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent()
        self.splashExecutable = splashFormula.appendingPathComponent("libexec/python/bin/python3").resolvingSymlinksInPath().path
        self.splashEngine = splashFormula.appendingPathComponent("libexec/engine/splash").resolvingSymlinksInPath().path
        guard [splashExecutable, splashEngine].allSatisfy({
            $0.hasPrefix(splashFormula.path + "/libexec/") && FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw Problem("The Splash formula is missing its server or native engine.") }
        let relayFile = try Data(contentsOf: URL(fileURLWithPath: relay.arguments[2]))
        self.relayDigest = SHA256.hash(data: relayFile)
        hash.update(data: Data(relayDigest))
        for path in [llamaExecutable, splashExecutable, splashEngine] {
            hash.update(data: Data(SHA256.hash(data: Data(path.utf8))))
        }
        self.fingerprint = hash.finalize().map { String(format: "%02x", $0) }.joined()
        self.agents = loaded
        self.agentBytes = agentBytes
        self.api = APICheck(model: model, splashModel: splashModel, publicPort: layout.publicPort, privatePort: layout.privatePort)
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        self.session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func verify(_ job: Job) async throws {
        try await api.verify(job) { port, path in
            guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { throw Problem("Invalid probe address.") }
            let (body, response) = try await session.data(from: url)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Problem("The local API is not ready.") }
            return body
        }
    }

    func snapshot() throws -> Snapshot {
        let jobs = try jobList()
        let sockets = try listeners()
        let running = jobs.compactMapValues { $0 > 0 ? $0 : nil }
        let (processes, groups, leaders, owners) = try jobProcesses(running: running, sockets: sockets)
        guard jobs == (try jobList()) else { throw Transition() }
        let snapshot = Snapshot(loaded: Set(jobs.keys), running: running, processes: processes, listeners: sockets, groups: groups, endpointOwners: owners)
        if let job = Job.allCases.first(where: { running[$0] != leaders[$0] }) {
            let awaitingExec = !sockets.contains { $0.pid == running[job] } && (try? checkOwnership(snapshot)) != nil
            let replaced = running[job].map(Self.programDeleted) ?? false
            throw UnverifiedJob(job: job, label: layout.label(job), awaitingExec: awaitingExec, replacedProgram: replaced)
        }
        return snapshot
    }

    func checkOwnership(_ snapshot: Snapshot) throws {
        for listener in snapshot.listeners {
            let matches = Job.allCases.filter { job in
                snapshot.endpointOwners[job, default: []].contains(listener.pid) && matchesEndpoint(listener, job: job)
            }
            guard matches.count == 1 || isTailscale(listener) else {
                throw Problem("An unexpected process is listening on port \(listener.port).", conflict: true)
            }
        }
    }

    func ownsEndpoint(_ job: Job, in snapshot: Snapshot) -> Bool {
        guard let pid = snapshot.running[job], snapshot.groups[job] == [pid] else { return false }
        return snapshot.listeners.contains { $0.pid == pid && matchesEndpoint($0, job: job) }
    }

    private func matchesEndpoint(_ listener: Listener, job: Job) -> Bool {
        guard listener.ipv4 else { return false }
        if job == .splash { return listener.port == layout.privatePort && listener.address == "127.0.0.1" }
        let publicAddress = layout.publicHost == "0.0.0.0" ? "*" : layout.publicHost
        return listener.port == layout.publicPort && listener.address == publicAddress
    }

    private func isTailscale(_ listener: Listener) -> Bool {
        layout.allowTailscale && Self.tailscaleOwns(listener, publicPort: layout.publicPort) { Self.executable(listener.pid) }
    }

    static func tailscaleOwns(_ listener: Listener, publicPort: Int, executable: () -> String?) -> Bool {
        guard listener.port == publicPort else { return false }
        let address = listener.address.lowercased()
        if listener.ipv4 {
            let parts = address.split(separator: ".").compactMap { UInt8($0) }
            guard parts.count == 4, parts[0] == 100, (64...127).contains(parts[1]) else { return false }
        } else if !address.hasPrefix("[fd7a:115c:a1e0:") { return false }
        return executable() == "/Applications/Tailscale.app/Contents/PlugIns/IPNExtension.appex/Contents/MacOS/IPNExtension"
    }

    func hasExited(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }

    func enable(_ job: Job) throws { try lifecycle("enable", job) }
    func disable(_ job: Job) throws { try lifecycle("disable", job) }
    func groupHasExited(_ pgid: pid_t) -> Bool { pgid > 1 && kill(-pgid, 0) == -1 && errno == ESRCH }

    func bootout(_ job: Job, timeout: Duration) throws { try lifecycle("bootout", job, timeout: timeout) }
    func bootstrap(_ job: Job) throws {
        guard try Data(contentsOf: layout.plist(job)) == agentBytes[job], let agent = agents[job],
              FileManager.default.isExecutableFile(atPath: agent.binary) else {
            throw Problem("The \(job.rawValue) agent changed during the switch.")
        }
        if job == .relay {
            let data = try Data(contentsOf: URL(fileURLWithPath: agent.arguments[2]))
            guard SHA256.hash(data: data) == relayDigest else { throw Problem("The relay changed during the switch.") }
        }
        try Self.require("/bin/launchctl", ["bootstrap", "gui/\(getuid())", layout.plist(job).path],
                         failure: "Could not bootstrap the \(job.rawValue) agent.")
    }

    private func lifecycle(_ subcommand: String, _ job: Job, timeout: Duration = .seconds(8)) throws {
        try Self.require("/bin/launchctl", [subcommand, "gui/\(getuid())/\(layout.label(job))"],
                         failure: "Could not \(subcommand) the \(job.rawValue) agent.", timeout: timeout)
    }

    private func jobList() throws -> [Job: pid_t] {
        let result = try Self.command("/bin/launchctl", ["list"])
        let lines = result.text.split(separator: "\n")
        guard result.status == 0, lines.first == "PID\tStatus\tLabel" else { throw Problem("Cannot read launchd’s job list.") }
        var jobs: [Job: pid_t] = [:]
        for line in lines.dropFirst() {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 3 else { throw Problem("Invalid launchd job list.") }
            guard let job = Job.allCases.first(where: { layout.label($0) == fields[2] }) else { continue }
            let pid = fields[0] == "-" ? 0 : pid_t(fields[0])
            guard let pid, pid >= 0, jobs.updateValue(pid, forKey: job) == nil else { throw Problem("Invalid launchd job PID.") }
        }
        return jobs
    }

    private func listeners() throws -> Set<Listener> {
        // Separate port selectors return exit 1 when just one listener is absent, even with valid results.
        let result = try Self.command("/usr/sbin/lsof", ["-nP", "-iTCP:\(layout.publicPort),\(layout.privatePort)", "-sTCP:LISTEN", "-Fptn"])
        if result.status == 1 && result.text.isEmpty { return [] }
        guard result.status == 0 else { throw Problem("Cannot check TCP listener ownership.") }
        var listeners = Set<Listener>()
        var pid: pid_t?
        var family: Substring?
        for line in result.text.split(separator: "\n") {
            let value = line.dropFirst()
            switch line.first {
            case "p": pid = pid_t(value); family = nil
            case "f": family = nil
            case "t": family = value
            case "n":
                guard let pid, pid > 0, let family, ["IPv4", "IPv6"].contains(family),
                      let colon = value.lastIndex(of: ":"), let port = Int(value[value.index(after: colon)...]),
                      [layout.publicPort, layout.privatePort].contains(port) else { throw Problem("Invalid TCP listener inventory.") }
                listeners.insert(Listener(pid: pid, address: String(value[..<colon]), port: port, ipv4: family == "IPv4"))
            default: throw Problem("Invalid TCP listener inventory.")
            }
        }
        guard !listeners.isEmpty else { throw Problem("TCP listener inventory is incomplete.") }
        return listeners
    }

    private func jobProcesses(running: [Job: pid_t], sockets: Set<Listener>) throws -> (
        members: [Job: Set<pid_t>], groups: [Job: Set<pid_t>], leaders: [Job: pid_t], owners: [Job: Set<pid_t>]
    ) {
        guard let llama = agents[.llama], let splash = agents[.splash], let relay = agents[.relay] else {
            throw Problem("Agent configuration is incomplete.")
        }
        let observed = Set(running.values).union(sockets.map(\.pid))
        var groups: [Job: Set<pid_t>] = [:]
        var membersByGroup: [pid_t: Set<pid_t>] = [:]
        var leaders: [Job: pid_t] = [:]
        var owners: [Job: Set<pid_t>] = [:]
        var pids = [pid_t](repeating: 0, count: max(256, Int(proc_listallpids(nil, 0)) * 2))
        let bufferBytes = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, bufferBytes) }
        guard count > 0, count < pids.count else { throw Problem("Cannot enumerate local processes.") }
        for pid in pids.prefix(Int(count)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid(),
                  info.pbi_pgid > 1 else { continue }
            let group = pid_t(info.pbi_pgid)
            membersByGroup[group, default: []].insert(pid)
            guard let path = Self.executable(pid) else { continue }

            func record(_ job: Job, canListen: Bool, matchesLeader: Bool) {
                groups[job, default: []].insert(group)
                if canListen { owners[job, default: []].insert(pid) }
                if matchesLeader && group == pid && running[job] == pid { leaders[job] = pid }
            }

            if path == llamaExecutable {
                let matches = observed.contains(pid) && Self.ends(Self.arguments(pid), with: llama.arguments.dropFirst())
                record(.llama, canListen: matches, matchesLeader: matches)
            } else if path == splashExecutable {
                // Splash execs into the formula's Python with rewritten arguments, retaining the launchd PID.
                record(.splash, canListen: true, matchesLeader: true)
            } else if path == splashEngine {
                // The engine can outlive the HTTP parent and does not listen on the private HTTP port.
                record(.splash, canListen: false, matchesLeader: false)
            } else if observed.contains(pid) {
                let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
                if name.hasPrefix("python") && Self.ends(Self.arguments(pid), with: relay.arguments.dropFirst()) {
                    record(.relay, canListen: true, matchesLeader: true)
                } else if running[.splash] == pid && ["sh", "bash", "zsh"].contains(name) &&
                            Self.ends(Self.arguments(pid), with: splash.arguments[...]) {
                    record(.splash, canListen: false, matchesLeader: true)
                }
            }
        }
        let members = groups.mapValues { ids in Set(ids.flatMap { membersByGroup[$0, default: []] }) }
        return (members, groups, leaders, owners)
    }

    private static func ends(_ args: [String], with expected: ArraySlice<String>) -> Bool {
        args.count > expected.count && args.suffix(expected.count).elementsEqual(expected)
    }

    private static func executable(_ pid: pid_t) -> String? {
        var bytes = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &bytes, UInt32(bytes.count)) > 0 else { return nil }
        return String(cString: bytes)
    }

    /// ENOENT from proc_pidpath on a live process means its executable was unlinked after launch.
    private static func programDeleted(_ pid: pid_t) -> Bool {
        var bytes = [CChar](repeating: 0, count: 4096)
        return proc_pidpath(pid, &bytes, UInt32(bytes.count)) <= 0 && errno == ENOENT
    }

    private static func arguments(_ pid: pid_t) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size, size <= 1_048_576 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        guard argc > 0, argc < size else { return [] }
        // KERN_PROCARGS2 has the executable path and padding before argv, then the environment after argv.
        let bytes = buffer.prefix(size).dropFirst(MemoryLayout<Int32>.size)
        guard let endOfPath = bytes.firstIndex(of: 0) else { return [] }
        let start = bytes[endOfPath...].drop(while: { $0 == 0 })
        return start.split(separator: 0, maxSplits: argc, omittingEmptySubsequences: false)
            .prefix(argc).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func require(_ binary: String, _ args: [String], failure: String, timeout: Duration = .seconds(8)) throws {
        guard try command(binary, args, limit: timeout).status == 0 else { throw Problem(failure) }
    }

    private static func command(_ binary: String, _ args: [String], limit: Duration = .seconds(8)) throws -> (status: Int32, text: String) {
        let command = Process()
        let pipe = Pipe()
        command.executableURL = URL(fileURLWithPath: binary)
        command.arguments = args
        command.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        command.standardOutput = pipe
        command.standardError = pipe
        try command.run()
        let timeout = DispatchWorkItem {
            if command.isRunning { kill(command.processIdentifier, SIGKILL) }
        }
        let parts = limit.components
        let seconds = max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeout)
        defer { timeout.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        return (command.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
