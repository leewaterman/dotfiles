import Foundation
import XCTest
@testable import QwenSwitcher

final class SwitcherTests: XCTestCase {
    private var folder: URL!
    private var journal: Journal { Journal(folder: folder) }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func controller(_ system: ServiceFixture) -> Switcher {
        Switcher(journal: journal, stopLimit: .milliseconds(15), startLimit: .milliseconds(15),
                 poll: .milliseconds(1)) { system }
    }

    func testBothDirectionsLeaveOnlyVerifiedJobsEnabledWithoutOverlap() async throws {
        let system = ServiceFixture(.splash)
        let switcher = controller(system)
        let llama = await switcher.switchFrom(.splash)
        XCTAssertEqual(llama, .serving(.llama))
        XCTAssertEqual(system.exitsAndStarts, [.exit(.relay), .exit(.splash), .start(.llama)])
        XCTAssertEqual(system.enabled, [.llama])
        let splash = await switcher.switchFrom(.llama)
        XCTAssertEqual(splash, .serving(.splash))
        XCTAssertEqual(system.exitsAndStarts,
                       [.exit(.relay), .exit(.splash), .start(.llama), .exit(.llama), .start(.splash), .start(.relay)])
        XCTAssertEqual(system.enabled, [.splash, .relay])
        XCTAssertNil(try journal.read())
    }

    func testSeparateAppInstancesCannotRaceOrUseAStaleSwitchCommand() async throws {
        let system = ServiceFixture(.splash)
        let otherWindow = controller(system)
        let fenced = try await journal.locked { await otherWindow.switchFrom(.splash) }
        XCTAssertEqual(fenced, .switching)
        XCTAssertTrue(system.exitsAndStarts.isEmpty)
        let first = await controller(system).switchFrom(.splash)
        XCTAssertEqual(first, .serving(.llama))
        let second = await otherWindow.switchFrom(.splash)
        XCTAssertEqual(second, .serving(.llama, note: "The serving engine changed. Choose the switch again."))
        XCTAssertEqual(system.exitsAndStarts.filter { $0 == .start(.llama) }.count, 1)
    }

    func testNewJobCanExecAfterLaunchdPublishesItsPID() async throws {
        let system = ServiceFixture(.llama)
        system.bootstrapObservation = UnverifiedJob(job: .splash, label: "local.qwen4.splash", awaitingExec: true)
        let result = await controller(system).switchFrom(.llama)
        XCTAssertEqual(result, .serving(.splash))
        XCTAssertEqual(system.exitsAndStarts, [.exit(.llama), .start(.splash), .start(.relay)])
    }

    func testNewJobWithUnexpectedListenerDoesNotGetStartupGrace() async throws {
        let system = ServiceFixture(.llama)
        system.bootstrapObservation = UnverifiedJob(job: .splash, label: "local.qwen4.splash", awaitingExec: false)
        let result = await controller(system).switchFrom(.llama)
        guard case .serving(.llama, let note) = result else { return XCTFail("Expected rollback, got \(result)") }
        XCTAssertTrue(note?.contains("does not match its agent configuration") == true)
        XCTAssertEqual(system.exitsAndStarts, [.exit(.llama), .start(.splash), .exit(.splash), .start(.llama)])
    }

    func testBootoutErrorIsNotFinalWhileTheOutgoingJobDrains() async throws {
        let system = ServiceFixture(.splash)
        system.delayedBootout = .splash
        let result = await controller(system).switchFrom(.splash)
        XCTAssertEqual(result, .serving(.llama))
        XCTAssertEqual(system.exitsAndStarts, [.exit(.relay), .exit(.splash), .start(.llama)])
        XCTAssertEqual(system.enabled, [.llama])
    }

    func testUnloadedButLingeringEngineBlocksTargetAndPersistsRecoveryReason() async throws {
        let system = ServiceFixture(.llama)
        system.lingering = .llama
        let switcher = controller(system)
        let result = await switcher.switchFrom(.llama)
        guard case .unavailable(let reason) = result else { return XCTFail("Expected unavailable, got \(result)") }
        XCTAssertTrue(reason.contains("llama.cpp did not exit"))
        XCTAssertTrue(reason.contains("Reopen the app to recover"))
        XCTAssertFalse(system.exitsAndStarts.contains(.start(.splash)))
        let nextStatus = await switcher.status()
        XCTAssertEqual(nextStatus, result)
        XCTAssertNotNil(try journal.read())
    }

    func testWrongPublicModelOrContextRollsBackEvenIfTargetHealthIsOK() async throws {
        for fault in [ServiceFixture.Fault.wrongID, .wrongContext] {
            let system = ServiceFixture(.llama)
            system.faults = [.relay: fault]
            let result = await controller(system).switchFrom(.llama)
            guard case .serving(.llama, let message) = result else { return XCTFail("Expected verified rollback, got \(result)") }
            XCTAssertTrue(message?.contains(fault == .wrongID ? "model ID" : "131,072-token") == true)
            XCTAssertEqual(system.exitsAndStarts,
                           [.exit(.llama), .start(.splash), .start(.relay), .exit(.relay), .exit(.splash), .start(.llama)])
            XCTAssertEqual(system.enabled, [.llama])
            XCTAssertNil(try journal.read())
        }
    }

    func testOccupiedPortLeavesExistingLoginJobsAndListenersAlone() async throws {
        let system = ServiceFixture(.splash)
        system.foreignPort = 18080
        let result = await controller(system).switchFrom(.splash)
        guard case .conflict = result else { return XCTFail("Expected conflict, got \(result)") }
        XCTAssertTrue(system.exitsAndStarts.isEmpty)
        XCTAssertEqual(system.enabled, [.splash, .relay])
        XCTAssertNil(try journal.read())
    }

    func testFailedRollbackIsNotReportedAsServing() async throws {
        let system = ServiceFixture(.llama)
        system.faults = [.relay: .wrongID]
        system.refuseRestart = .llama
        let result = await controller(system).switchFrom(.llama)
        guard case .unavailable(let reason) = result else { return XCTFail("Expected unavailable, got \(result)") }
        XCTAssertTrue(reason.contains("Recovery failed"))
        XCTAssertNotNil(try journal.read())
    }

    func testRelaunchRecoversInterruptedStartBeforeCheckingStatus() async throws {
        let system = ServiceFixture(.splash)
        try journal.save(Transaction(previous: .llama, fingerprint: system.fingerprint, phase: .startingTarget))
        let status = await controller(system).status(recover: true)
        XCTAssertEqual(status, .serving(.llama, note: "Recovered the interrupted switch."))
        XCTAssertEqual(system.exitsAndStarts, [.exit(.relay), .exit(.splash), .start(.llama)])
        XCTAssertNil(try journal.read())
    }
}

private final class ServiceFixture {
    enum Event: Equatable { case exit(Job), start(Job) }
    enum Fault { case wrongID, wrongContext }
    let fingerprint = "isolated-launch-agents"
    let api = APICheck(model: "/Models/Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf", splashModel: "qwen4", publicPort: 8080, privatePort: 18080)
    var enabled: Set<Job>
    var loaded: Set<Job>
    var processes: [Job: Set<pid_t>]
    var exitsAndStarts: [Event] = []
    var lingering: Job?
    var delayedBootout: Job?
    var pendingExit: (job: Job, observations: Int)?
    var bootstrapObservation: UnverifiedJob?
    var observedBootstrap: UnverifiedJob?
    var foreignPort: Int?
    var refuseRestart: Job?
    var faults: [Job: Fault] = [:]

    init(_ starting: Engine) {
        let jobs = starting.startOrder
        self.enabled = Set(jobs)
        self.loaded = Set(jobs)
        self.processes = Dictionary(uniqueKeysWithValues: jobs.map { ($0, [Self.pid($0)]) })
    }

    private static func pid(_ job: Job) -> pid_t {
        switch job { case .llama: return 10; case .splash: return 11; case .relay: return 12 }
    }
}

extension ServiceFixture: SwitchSystem {
    func snapshot() throws -> Snapshot {
        if let observed = observedBootstrap {
            observedBootstrap = nil
            throw observed
        }
        if let pending = pendingExit {
            if pending.observations == 0 {
                pendingExit = nil
                unload(pending.job)
            } else {
                pendingExit = (pending.job, pending.observations - 1)
            }
        }
        let listeners = processes.map { job, _ in
            Listener(pid: Self.pid(job), address: job == .splash ? "127.0.0.1" : "*",
                     port: job == .splash ? 18080 : 8080, ipv4: true)
        }
        var snapshot = Snapshot(loaded: loaded, running: Dictionary(uniqueKeysWithValues: loaded.map { ($0, Self.pid($0)) }),
                                processes: processes, listeners: Set(listeners))
        if let foreignPort { snapshot.listeners.insert(Listener(pid: 99, address: "127.0.0.1", port: foreignPort, ipv4: true)) }
        return snapshot
    }

    func checkOwnership(_ snapshot: Snapshot) throws {
        let known = Set(snapshot.processes.values.flatMap { $0 })
        guard snapshot.listeners.allSatisfy({ known.contains($0.pid) }) else { throw Problem("Port conflict", conflict: true) }
    }

    func ownsEndpoint(_ job: Job, in snapshot: Snapshot) -> Bool {
        snapshot.running[job] == Self.pid(job) && snapshot.listeners.contains { $0.pid == Self.pid(job) }
    }

    func verify(_ job: Job) async throws {
        // Shapes taken from the llama.cpp /props and the deployed Splash relay /v1/models contracts.
        try await api.verify(job) { _, path in
            let id = job == .splash ? self.api.splashModel : self.api.model
            let fault = self.faults[job]
            let context = fault == .wrongContext ? 32_768 : (job == .llama ? 65_536 : 131_072)
            switch path {
            case "/health": return Data(#"{"status":"ok"}"#.utf8)
            case "/v1/models":
                return Data(#"{"object":"list","data":[{"id":"\#(fault == .wrongID ? "other-model" : id)","context_length":\#(context),"max_model_len":\#(context)}]}"#.utf8)
            case "/props": return Data(#"{"default_generation_settings":{"n_ctx":\#(context)}}"#.utf8)
            default: throw Problem("Unexpected API path")
            }
        }
    }

    func hasExited(_ pid: pid_t) -> Bool { !processes.values.contains(where: { $0.contains(pid) }) }
    func groupHasExited(_ pgid: pid_t) -> Bool { hasExited(pgid) }

    func enable(_ job: Job) throws { enabled.insert(job) }
    func disable(_ job: Job) throws { enabled.remove(job) }
    func bootstrap(_ job: Job) throws {
        guard job != refuseRestart else { throw Problem("Agent could not start") }
        guard (job == .llama ? processes[.splash] : processes[.llama]) == nil else {
            XCTFail("Destination bootstrapped before the previous engine exited")
            throw Problem("Engine overlap")
        }
        XCTAssertTrue(enabled.contains(job))
        XCTAssertEqual(enabled.intersection(job == .llama ? [.splash, .relay] : [.llama]), [])
        loaded.insert(job)
        processes[job] = [Self.pid(job)]
        exitsAndStarts.append(.start(job))
        if bootstrapObservation?.job == job {
            observedBootstrap = bootstrapObservation
            bootstrapObservation = nil
        }
    }

    func bootout(_ job: Job, timeout: Duration) throws {
        XCTAssertFalse(enabled.contains(job))
        if delayedBootout == job {
            pendingExit = (job, 1)
            delayedBootout = nil
            throw Problem("bootout returned before the job exited")
        }
        unload(job)
    }

    private func unload(_ job: Job) {
        loaded.remove(job)
        if lingering != job {
            processes.removeValue(forKey: job)
            exitsAndStarts.append(.exit(job))
        }
    }
}
