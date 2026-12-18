import Darwin
import Foundation
import XCTest
@testable import QwenSwitcher

final class GUIDomainTests: XCTestCase {
    func testTailscaleExemptionIsSpecificToItsBinaryAddressAndPublicPort() {
        let signedAppPath = "/Applications/Tailscale.app/Contents/PlugIns/IPNExtension.appex/Contents/MacOS/IPNExtension"
        func allowed(_ address: String, _ port: Int = 8080, ipv4: Bool = true, binary: String? = nil) -> Bool {
            MacSystem.tailscaleOwns(Listener(pid: 42, address: address, port: port, ipv4: ipv4), publicPort: 8080) {
                binary ?? signedAppPath
            }
        }
        XCTAssertTrue(allowed("100.101.102.103"))
        XCTAssertTrue(allowed("[fd7a:115c:a1e0::abcd]", ipv4: false))
        XCTAssertFalse(allowed("*"))
        XCTAssertFalse(allowed("127.0.0.1"))
        XCTAssertFalse(allowed("100.101.102.103", 18080))
        XCTAssertFalse(allowed("100.101.102.103", binary: "/tmp/IPNExtension"))
    }

    func testDisposableAgentsAndHTTPCompleteRoundTripWithoutEngineOverlap() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["QWEN_FIXTURE_ROOT"], let prefix = env["QWEN_FIXTURE_PREFIX"],
              prefix.hasPrefix("local.qwen4.fixture."), UUID(uuidString: String(prefix.dropFirst("local.qwen4.fixture.".count))) != nil else {
            throw XCTSkip("Set the disposable GUI-domain fixture root and unique label prefix.")
        }
        let folder = URL(fileURLWithPath: root).appendingPathComponent(prefix, isDirectory: true)
        let domain = "gui/\(getuid())"
        let ports = try unusedPorts()
        let layout = AgentLayout(folder: folder, prefix: prefix, publicPort: ports.0, privatePort: ports.1,
                                 publicHost: "127.0.0.1", allowTailscale: false)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let release = folder.appendingPathComponent("release-native")
        defer {
            try? Data().write(to: release)
            for job in Job.allCases { _ = try? launchctl(["bootout", "\(domain)/\(layout.label(job))"]) }
            for job in Job.allCases { _ = try? launchctl(["enable", "\(domain)/\(layout.label(job))"]) }
            try? FileManager.default.removeItem(at: folder)
        }
        try prepare(layout)
        let system = try MacSystem(layout: layout)
        let journal = Journal(folder: folder.appendingPathComponent("journal"))
        let switcher = Switcher(journal: journal, stopLimit: .seconds(5), startLimit: .seconds(8), poll: .milliseconds(100)) {
            try MacSystem(layout: layout)
        }
        for job in Engine.splash.startOrder { try system.disable(job) }
        try system.enable(.llama)
        try system.bootstrap(.llama)
        let initial = await ready(switcher)
        XCTAssertEqual(initial, .serving(.llama))
        let splash = await switcher.switchFrom(.llama)
        XCTAssertEqual(splash, .serving(.splash))
        try await awaitEvent("ready native", in: folder)
        async let result = switcher.switchFrom(.splash)
        try await awaitEvent("exit splash", in: folder)
        let drain = try system.snapshot()
        XCTAssertFalse(drain.loaded.contains(.llama))
        XCTAssertFalse(drain.listeners.contains { $0.port == layout.privatePort })
        XCTAssertFalse(drain.groups[.splash, default: []].isEmpty)
        try Data().write(to: release)
        let llama = await result
        XCTAssertEqual(llama, .serving(.llama))
        XCTAssertNil(try journal.read())
        let settings = try disabledJobs(prefix: prefix, domain: domain)
        XCTAssertEqual(settings, [layout.label(.splash), layout.label(.relay)])
        let events = try trace(in: folder)
        XCTAssertFalse(events.contains(where: { $0.hasPrefix("overlap") }))
        XCTAssertEqual(events.filter { $0.hasPrefix("ready") && $0 != "ready native" },
                       ["ready server", "ready splash", "ready relay", "ready server"])
        let nativeExit = try XCTUnwrap(events.firstIndex(of: "exit native"))
        let llamaReturn = try XCTUnwrap(events.lastIndex(of: "ready server"))
        XCTAssertLessThan(nativeExit, llamaReturn)
        print("Disposable GUI-domain handoffs: \(events.joined(separator: ", ")); Splash and relay disabled for login after return.")
    }

    /// Bug: after an Xcode update deleted the relay's Python, the menu showed a generic conflict. It must still fail closed but name the cause.
    func testRelayRunningADeletedProgramFailsClosedNamingTheReplacedProgram() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let root = env["QWEN_FIXTURE_ROOT"], let prefix = env["QWEN_FIXTURE_PREFIX"],
              prefix.hasPrefix("local.qwen4.fixture."), UUID(uuidString: String(prefix.dropFirst("local.qwen4.fixture.".count))) != nil else {
            throw XCTSkip("Set the disposable GUI-domain fixture root and unique label prefix.")
        }
        let folder = URL(fileURLWithPath: root).appendingPathComponent(prefix + "-replaced", isDirectory: true)
        let domain = "gui/\(getuid())"
        let ports = try unusedPorts()
        let layout = AgentLayout(folder: folder, prefix: prefix, publicPort: ports.0, privatePort: ports.1,
                                 publicHost: "127.0.0.1", allowTailscale: false)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? Data().write(to: folder.appendingPathComponent("release-native"))
            for job in Job.allCases { _ = try? launchctl(["bootout", "\(domain)/\(layout.label(job))"]) }
            for job in Job.allCases { _ = try? launchctl(["enable", "\(domain)/\(layout.label(job))"]) }
            try? FileManager.default.removeItem(at: folder)
        }
        try prepare(layout)
        let home = try command("/usr/bin/python3", ["-c", "import sys; print(sys.base_prefix)"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = folder.appendingPathComponent("Xcode.app/Resources/Python.app", isDirectory: true)
        let runtime = bundle.appendingPathComponent("Contents/MacOS/Python")
        try FileManager.default.createDirectory(at: runtime.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: home).appendingPathComponent("Resources/Python.app/Contents/MacOS/Python"), to: runtime)
        let link = folder.appendingPathComponent("Xcode.app/Python3")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: home).appendingPathComponent("Python3"))
        var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: layout.plist(.relay)), format: nil) as? [String: Any])
        var args = try XCTUnwrap(plist["ProgramArguments"] as? [String])
        args[0] = runtime.path
        plist["ProgramArguments"] = args
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: layout.plist(.relay))
        let system = try MacSystem(layout: layout)
        for job in Engine.splash.startOrder { try system.disable(job) }
        try system.enable(.llama)
        try system.bootstrap(.llama)
        let switcher = Switcher(journal: Journal(folder: folder.appendingPathComponent("journal")), stopLimit: .seconds(5),
                                startLimit: .seconds(8), poll: .milliseconds(100)) { try MacSystem(layout: layout) }
        let initial = await ready(switcher)
        XCTAssertEqual(initial, .serving(.llama))
        let before = await switcher.switchFrom(.llama)
        XCTAssertEqual(before, .serving(.splash))

        // An installer moves the old bundle aside and deletes it; the running process keeps its mapping.
        let trash = folder.appendingPathComponent("installer-trash", isDirectory: true)
        try FileManager.default.moveItem(at: folder.appendingPathComponent("Xcode.app"), to: trash)
        try FileManager.default.removeItem(at: trash)
        try FileManager.default.createDirectory(at: runtime.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: home).appendingPathComponent("Resources/Python.app/Contents/MacOS/Python"), to: runtime)
        let after = await switcher.status()
        guard case .conflict(let message) = after else { return XCTFail("Expected a conflict, got \(after)") }
        XCTAssertTrue(message.contains("replaced or deleted"), message)
        XCTAssertTrue(message.contains("Restart that job"), message)
    }

    private func trace(in folder: URL) throws -> [String] {
        try String(contentsOf: folder.appendingPathComponent("trace"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }

    private func awaitEvent(_ event: String, in folder: URL) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if try trace(in: folder).contains(event) { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        throw Problem("Fixture did not record \(event).")
    }

    private func ready(_ switcher: Switcher) async -> Status {
        let deadline = ContinuousClock.now + .seconds(8)
        var latest = await switcher.status()
        while ContinuousClock.now < deadline && latest != .serving(.llama) {
            try? await Task.sleep(for: .milliseconds(100))
            latest = await switcher.status()
        }
        return latest
    }

    private func prepare(_ layout: AgentLayout) throws {
        let folder = layout.folder
        let script = folder.appendingPathComponent("qwen_api.py")
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/qwen_api.py")
        try FileManager.default.copyItem(at: fixture, to: script)
        let model = folder.appendingPathComponent("Qwen4-35B-A3B-Q4_K_M-00001-of-00003.gguf")
        try Data().write(to: model)
        let home = try command("/usr/bin/python3", ["-c", "import sys; print(sys.base_prefix)"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let runtime = URL(fileURLWithPath: home).appendingPathComponent("Resources/Python.app/Contents/MacOS/Python")
        let llama = folder.appendingPathComponent("Cellar/llama.cpp/current/libexec/python/bin/llama-server")
        let formula = folder.appendingPathComponent("Cellar/splash/current")
        let launcher = formula.appendingPathComponent("bin/splash")
        let python = formula.appendingPathComponent("libexec/python/bin/python3")
        let native = formula.appendingPathComponent("libexec/engine/splash")
        for binary in [llama, python, native] {
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: runtime, to: binary)
            // The relocated Python executable loads its framework four directories above its executable folder.
            let link = (0..<5).reduce(binary) { path, _ in path.deletingLastPathComponent() }.appendingPathComponent("Python3")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: home).appendingPathComponent("Python3"))
        }
        let module = folder.appendingPathComponent("server/server.py")
        try FileManager.default.createDirectory(at: module.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: module)
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexec \"$QWEN_SPLASH_EXEC\" -u -m server.server \"$QWEN_PUBLIC_MODEL\" --model qwen4 --port \"$QWEN_PRIVATE_PORT\"\n"
            .write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        for job in Job.allCases {
            let args: [String]
            switch job {
            case .llama:
                args = [llama.path, "-u", script.path, "-m", model.path, "-c", "65536", "--host", layout.publicHost, "--port", String(layout.publicPort)]
            case .splash:
                args = [launcher.path, "serve", "--model", "qwen4", "--model-dir", model.path, "--draft-model", model.path,
                        "--max-context", "131072", "--host", "127.0.0.1", "--port", String(layout.privatePort)]
            case .relay:
                args = ["/usr/bin/python3", "-u", script.path]
            }
            let env = ["QWEN_ROLE": job.rawValue, "QWEN_PUBLIC_MODEL": model.path, "QWEN_SPLASH_MODEL": "qwen4",
                       "QWEN_PUBLIC_PORT": String(layout.publicPort), "QWEN_PRIVATE_PORT": String(layout.privatePort),
                       "QWEN_SCRIPT": script.path, "QWEN_TRACE": folder.appendingPathComponent("trace").path,
                       "QWEN_ENGINE_LOCK": folder.appendingPathComponent("engine.lock").path,
                       "PYTHONHOME": home, "PYTHONPATH": folder.path, "PYTHONDONTWRITEBYTECODE": "1",
                       "QWEN_SPLASH_EXEC": python.path, "QWEN_NATIVE": native.path,
                       "QWEN_RELEASE": folder.appendingPathComponent("release-native").path]
            let data = try PropertyListSerialization.data(fromPropertyList: ["Label": layout.label(job), "RunAtLoad": true,
                                                                              "ProgramArguments": args, "EnvironmentVariables": env],
                                                          format: .xml, options: 0)
            try data.write(to: layout.plist(job))
        }
    }

    private func unusedPorts() throws -> (Int, Int) {
        let a = try reservePort()
        defer { close(a.0) }
        let b = try reservePort()
        defer { close(b.0) }
        return (a.1, b.1)
    }

    private func reservePort() throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Problem("Cannot open a disposable test socket.") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound else { close(fd); throw Problem("Could not reserve a loopback port.") }
        return (fd, Int(UInt16(bigEndian: address.sin_port)))
    }

    private func launchctl(_ args: [String]) throws -> String { try command("/bin/launchctl", args) }

    private func command(_ path: String, _ args: [String]) throws -> String {
        let command = Process()
        let pipe = Pipe()
        command.executableURL = URL(fileURLWithPath: path)
        command.arguments = args
        command.standardOutput = pipe
        command.standardError = FileHandle.nullDevice
        try command.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        guard command.terminationStatus == 0 else { throw Problem("Fixture command failed: \(path)") }
        return String(decoding: data, as: UTF8.self)
    }

    private func disabledJobs(prefix: String, domain: String) throws -> Set<String> {
        let output = try launchctl(["print-disabled", domain])
        return Set(output.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\"")
            guard parts.count == 3, parts[1].hasPrefix(prefix), parts[2].hasSuffix("disabled") else { return nil }
            return String(parts[1])
        })
    }
}
