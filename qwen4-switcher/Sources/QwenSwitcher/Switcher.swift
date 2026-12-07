import Darwin
import Foundation

enum Engine: String, Codable {
    case llama, splash

    var title: String { self == .llama ? "llama.cpp" : "Splash" }
    var other: Self { self == .llama ? .splash : .llama }
    var startOrder: [Job] { self == .llama ? [.llama] : [.splash, .relay] }
}

enum Job: String, CaseIterable {
    case llama = "server"
    case splash, relay
}

enum Status: Equatable {
    case checking, switching, serving(Engine, note: String? = nil), conflict(String), unavailable(String)
}

struct Problem: LocalizedError {
    let message: String
    let conflict: Bool

    init(_ message: String, conflict: Bool = false) {
        self.message = message
        self.conflict = conflict
    }

    var errorDescription: String? { message }
}

struct Transition: LocalizedError {
    var errorDescription: String? { "Launchd ownership is changing. Check again." }
}

struct Listener: Hashable {
    let pid: pid_t
    let address: String
    let port: Int
    let ipv4: Bool
}

struct Snapshot: Equatable {
    var loaded: Set<Job>
    var running: [Job: pid_t]
    var processes: [Job: Set<pid_t>]
    var listeners: Set<Listener>
}

protocol SwitchSystem {
    var fingerprint: String { get }
    func snapshot() throws -> Snapshot
    func checkOwnership(_ snapshot: Snapshot) throws
    func ownsEndpoint(_ job: Job, in snapshot: Snapshot) -> Bool
    func verify(_ job: Job) async throws
    func hasExited(_ pid: pid_t) -> Bool
    func enable(_ job: Job) throws
    func disable(_ job: Job) throws
    func bootstrap(_ job: Job) throws
    func bootout(_ job: Job) throws
}

struct Transaction: Codable {
    enum Phase: String, Codable { case preparing, stoppingSource, startingTarget }
    let previous: Engine
    let fingerprint: String
    var phase: Phase
    var failure: String? = nil
}

struct Journal {
    let folder: URL
    private var file: URL { folder.appendingPathComponent("transaction.json") }

    func locked<T>(_ operation: () async throws -> T) async throws -> T? {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let lock = open(folder.appendingPathComponent("switch.lock").path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0o600)
        guard lock >= 0 else { throw Problem("Cannot open the switch lock.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { return nil }
            throw Problem("Cannot acquire the switch lock.")
        }
        return try await operation()
    }

    func read() throws -> Transaction? {
        do { return try JSONDecoder().decode(Transaction.self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch { throw Problem("Cannot read the saved switch. No jobs were changed.") }
    }

    func save(_ transaction: Transaction) throws {
        try JSONEncoder().encode(transaction).write(to: file, options: .atomic)
    }

    func clear() throws { try FileManager.default.removeItem(at: file) }
}

actor Switcher {
    private let journal: Journal
    private let system: () throws -> any SwitchSystem
    private let stopLimit: Duration
    private let startLimit: Duration
    private let poll: Duration

    init(journal: Journal, stopLimit: Duration = .seconds(30), startLimit: Duration = .seconds(180),
         poll: Duration = .milliseconds(350), system: @escaping () throws -> any SwitchSystem) {
        self.journal = journal
        self.system = system
        self.stopLimit = stopLimit
        self.startLimit = startLimit
        self.poll = poll
    }

    func status(recover: Bool = false) async -> Status {
        await locked {
            let pending = try self.journal.read()
            if let pending, !recover {
                return .unavailable(pending.failure ?? "An interrupted switch is saved. Reopen the app to recover.")
            }
            let system = try self.system()
            if let pending {
                return try await self.restore(pending, using: system, note: "Recovered the interrupted switch.")
            }
            return .serving(try await self.serving(using: system))
        }
    }

    func switchFrom(_ source: Engine) async -> Status {
        await locked {
            guard try self.journal.read() == nil else {
                return .unavailable("An interrupted switch is saved. Reopen the app to recover.")
            }
            let system = try self.system()
            let current = try await self.serving(using: system)
            guard current == source else {
                return .serving(current, note: "The serving engine changed. Choose the switch again.")
            }
            var transaction = Transaction(previous: current, fingerprint: system.fingerprint, phase: .preparing)
            try self.journal.save(transaction)
            do {
                // Fence off the destination's login jobs before touching the source.
                for job in current.other.startOrder { try system.disable(job) }
                transaction.phase = .stoppingSource
                try self.journal.save(transaction)
                try await self.stop(current, using: system)
                transaction.phase = .startingTarget
                try self.journal.save(transaction)
                try await self.start(current.other, using: system)
                try self.journal.clear()
                return .serving(current.other)
            } catch {
                let failure = error.localizedDescription
                do { return try await self.restore(transaction, using: system, note: "Switch failed: \(failure)") }
                catch {
                    let detail = "\(failure) Recovery failed: \(error.localizedDescription)"
                    transaction.failure = detail
                    do { try self.journal.save(transaction) }
                    catch { return .unavailable("\(detail) The failure reason could not be saved.") }
                    return .unavailable(detail)
                }
            }
        }
    }

    private func locked(_ body: () async throws -> Status) async -> Status {
        do { return try await journal.locked(body) ?? .switching }
        catch let error as Problem where error.conflict { return .conflict(error.message) }
        catch { return .unavailable(error.localizedDescription) }
    }

    private func inspect(_ system: any SwitchSystem) throws -> Snapshot {
        let snapshot = try system.snapshot()
        try system.checkOwnership(snapshot)
        return snapshot
    }

    private func stableInspection(_ system: any SwitchSystem) async throws -> Snapshot {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(2)
        while true {
            do { return try inspect(system) }
            catch is Transition where clock.now < deadline {
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: poll)))
            }
        }
    }

    private func serving(using system: any SwitchSystem) async throws -> Engine {
        let before = try await stableInspection(system)
        guard let engine = [Engine.llama, .splash].first(where: { engine in
            self.stopped(engine.other, in: before) && before.loaded == Set(engine.startOrder) && engine.startOrder.allSatisfy {
                system.ownsEndpoint($0, in: before)
            }
        }) else { throw Problem("No verified engine owns the required listeners.") }
        for job in engine.startOrder { try await system.verify(job) }
        guard before == (try await stableInspection(system)) else { throw Problem("Job or listener ownership changed during verification.") }
        return engine
    }

    private func restore(_ transaction: Transaction, using system: any SwitchSystem, note: String) async throws -> Status {
        guard transaction.fingerprint == system.fingerprint else {
            throw Problem("Agent settings changed after the switch began. No jobs were changed.")
        }
        let source = transaction.previous
        _ = try await stableInspection(system)
        if transaction.phase == .startingTarget {
            try await stop(source.other, using: system)
        } else {
            try requireStopped(source.other, in: await stableInspection(system))
            for job in source.other.startOrder { try system.disable(job) }
        }
        if (try? await serving(using: system)) != source {
            try await stop(source, using: system)
            try await start(source, using: system)
        } else {
            for job in source.startOrder { try system.enable(job) }
            guard try await serving(using: system) == source else { throw Problem("The restored engine did not verify.") }
        }
        try journal.clear()
        return .serving(source, note: note)
    }

    private func stopped(_ engine: Engine, in snapshot: Snapshot) -> Bool {
        engine.startOrder.allSatisfy { !snapshot.loaded.contains($0) && snapshot.processes[$0, default: []].isEmpty }
    }

    private func requireStopped(_ engine: Engine, in snapshot: Snapshot) throws {
        guard stopped(engine, in: snapshot) else { throw Problem("\(engine.title) has not exited.", conflict: true) }
    }

    private func stop(_ engine: Engine, using system: any SwitchSystem) async throws {
        let initial = try await stableInspection(system)
        var outgoing = Set(engine.startOrder.flatMap { initial.processes[$0, default: []] })
        for job in engine.startOrder.reversed() { try system.disable(job) }
        for job in engine.startOrder.reversed() {
            let before = try await stableInspection(system)
            outgoing.formUnion(before.processes[job, default: []])
            if before.loaded.contains(job) {
                do { try system.bootout(job) }
                catch {
                    if try await stableInspection(system).loaded.contains(job) { throw error }
                }
            }
        }
        try await wait(limit: stopLimit, fallback: "\(engine.title) did not exit in time.") {
            try self.stopped(engine, in: self.inspect(system)) && outgoing.allSatisfy { system.hasExited($0) }
        }
    }

    private func start(_ engine: Engine, using system: any SwitchSystem) async throws {
        try requireStopped(engine, in: await stableInspection(system))
        for job in engine.startOrder {
            try requireStopped(engine.other, in: await stableInspection(system))
            try system.enable(job)
            try system.bootstrap(job)
            var lastFailure: String?
            do {
                try await wait(limit: startLimit, fallback: "\(engine.title) did not become ready in time.") {
                    let before = try self.inspect(system)
                    try self.requireStopped(engine.other, in: before)
                    guard system.ownsEndpoint(job, in: before) else { return false }
                    do { try await system.verify(job) }
                    catch { lastFailure = error.localizedDescription; return false }
                    return before == (try self.inspect(system))
                }
            } catch let failure as Problem where !failure.conflict {
                if let lastFailure { throw Problem("\(failure.message) \(lastFailure)") }
                throw failure
            }
        }
        guard try await serving(using: system) == engine else { throw Problem("The started engine did not verify.") }
    }

    private func wait(limit: Duration, fallback: String, until satisfied: () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: limit)
        repeat {
            do { if try await satisfied() { return } }
            catch is Transition { }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: poll)))
        } while clock.now < deadline
        throw Problem(fallback)
    }
}
