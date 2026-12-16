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

struct UnverifiedJob: LocalizedError {
    let job: Job
    let label: String
    let awaitingExec: Bool
    /// The job's process is alive but its executable file is gone, as after an update deleted the program it was started from.
    var replacedProgram = false

    var errorDescription: String? {
        if replacedProgram {
            return "The \(label) job is still running a program that an update replaced or deleted, so it cannot be verified. Restart that job, then check again. See the README."
        }
        return "The \(label) job does not match its agent configuration. If you upgraded its engine or edited its agent, restart the job or log out and back in. See the README."
    }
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
    var groups: [Job: Set<pid_t>] = [:]
    var endpointOwners: [Job: Set<pid_t>] = [:]
}

protocol SwitchSystem {
    var fingerprint: String { get }
    func snapshot() throws -> Snapshot
    func checkOwnership(_ snapshot: Snapshot) throws
    func ownsEndpoint(_ job: Job, in snapshot: Snapshot) -> Bool
    func verify(_ job: Job) async throws
    func hasExited(_ pid: pid_t) -> Bool
    func groupHasExited(_ pgid: pid_t) -> Bool
    func enable(_ job: Job) throws
    func disable(_ job: Job) throws
    func bootstrap(_ job: Job) throws
    func bootout(_ job: Job, timeout: Duration) throws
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
        catch { throw Problem("Cannot read the saved switch. No jobs were changed. See manual recovery in the README.") }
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

    // Splash may spend 15 seconds each on graceful and forced engine shutdown.
    init(journal: Journal, stopLimit: Duration = .seconds(35), startLimit: Duration = .seconds(180),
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
            if let pending {
                guard recover else { return self.pendingStatus(pending.failure) }
                do { return try await self.restore(pending, using: self.system(), note: "Recovered the interrupted switch.") }
                catch { return self.recordRecoveryFailure(pending, "Recovery failed: \(error.localizedDescription)") }
            }
            return .serving(try await self.serving(using: self.system()))
        }
    }

    func switchFrom(_ source: Engine) async -> Status {
        await locked {
            if let pending = try self.journal.read() { return self.pendingStatus(pending.failure) }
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
                catch { return self.recordRecoveryFailure(transaction, "\(failure) Recovery failed: \(error.localizedDescription)") }
            }
        }
    }

    private func pendingStatus(_ reason: String?) -> Status {
        .unavailable("\(reason ?? "An interrupted switch is saved.") Reopen the app to recover. If recovery still fails, see manual recovery in the README.")
    }

    private func recordRecoveryFailure(_ transaction: Transaction, _ reason: String) -> Status {
        var pending = transaction
        pending.failure = reason
        do { try journal.save(pending) }
        catch { return pendingStatus("\(reason) The failure reason could not be saved.") }
        return pendingStatus(reason)
    }

    private func locked(_ body: () async throws -> Status) async -> Status {
        do { return try await journal.locked(body) ?? .switching }
        catch let error as Problem where error.conflict { return .conflict(error.message) }
        catch let error as UnverifiedJob { return .conflict(error.localizedDescription) }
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
        var groups = Set(engine.startOrder.flatMap { initial.groups[$0, default: []] })
        for job in engine.startOrder.reversed() { try system.disable(job) }
        let deadline = ContinuousClock.now + stopLimit
        var bootoutError: String?
        for job in engine.startOrder.reversed() {
            let before = try await stableInspection(system)
            outgoing.formUnion(before.processes[job, default: []])
            groups.formUnion(before.groups[job, default: []])
            if before.loaded.contains(job), ContinuousClock.now < deadline {
                do { try system.bootout(job, timeout: ContinuousClock.now.duration(to: deadline)) }
                catch { bootoutError = error.localizedDescription }
            }
        }
        // bootout can return before launchd and the engine have finished stopping the group.
        let failure = "\(engine.title) did not exit in time." + (bootoutError.map { " \($0)" } ?? "")
        try await wait(limit: ContinuousClock.now.duration(to: deadline), fallback: failure) {
            try self.stopped(engine, in: self.inspect(system)) && outgoing.allSatisfy { system.hasExited($0) } &&
                groups.allSatisfy { system.groupHasExited($0) }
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
                    do {
                        let before = try self.inspect(system)
                        try self.requireStopped(engine.other, in: before)
                        guard system.ownsEndpoint(job, in: before) else { return false }
                        do { try await system.verify(job) }
                        catch { lastFailure = error.localizedDescription; return false }
                        return before == (try self.inspect(system))
                    } catch let pending as UnverifiedJob where pending.job == job && pending.awaitingExec {
                        // launchd can publish the new PID before it execs the expected binary.
                        lastFailure = pending.localizedDescription
                        return false
                    }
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
