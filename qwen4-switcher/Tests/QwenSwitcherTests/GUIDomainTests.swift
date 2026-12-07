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
        defer {
            for job in Job.allCases { _ = try? launchctl(["bootout", "\(domain)/\(layout.label(job))"]) }
            for job in Job.allCases { _ = try? launchctl(["enable", "\(domain)/\(layout.label(job))"]) }
            try? FileManager.default.removeItem(at: folder)
        }
        try prepare(layout)
        let system = try MacSystem(layout: layout, fixture: true)
        let journal = Journal(folder: folder.appendingPathComponent("journal"))
        let switcher = Switcher(journal: journal, stopLimit: .seconds(5), startLimit: .seconds(8), poll: .milliseconds(100)) {
            try MacSystem(layout: layout, fixture: true)
        }
        for job in Engine.splash.startOrder { try system.disable(job) }
        try system.enable(.llama)
        try system.bootstrap(.llama)
        let initial = await ready(switcher)
        XCTAssertEqual(initial, .serving(.llama))
        let splash = await switcher.switchFrom(.llama)
        XCTAssertEqual(splash, .serving(.splash))
        let llama = await switcher.switchFrom(.splash)
        XCTAssertEqual(llama, .serving(.llama))
        XCTAssertNil(try journal.read())
        let settings = try disabledJobs(prefix: prefix, domain: domain)
        XCTAssertEqual(settings, [layout.label(.splash), layout.label(.relay)])
        let events = try String(contentsOf: folder.appendingPathComponent("trace"), encoding: .utf8).split(separator: "\n")
        XCTAssertFalse(events.contains(where: { $0.hasPrefix("overlap") }))
        XCTAssertEqual(events.filter { $0.hasPrefix("ready") }, ["ready server", "ready splash", "ready relay", "ready server"])
        print("Disposable GUI-domain handoffs: \(events.joined(separator: ", ")); Splash and relay disabled for login after return.")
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
        let launcher = folder.appendingPathComponent("launch-engine.sh")
        try "#!/bin/sh\nexec /usr/bin/python3 -u \"$QWEN_SCRIPT\" \"$@\"\n".write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        for job in Job.allCases {
            let args: [String]
            switch job {
            case .llama:
                args = [launcher.path, "-m", model.path, "-c", "65536", "--host", layout.publicHost, "--port", String(layout.publicPort)]
            case .splash:
                args = [launcher.path, "serve", "--model", "qwen4", "--model-dir", model.path, "--draft-model", model.path,
                        "--max-context", "65536", "--host", "127.0.0.1", "--port", String(layout.privatePort)]
            case .relay:
                args = ["/usr/bin/python3", "-u", script.path]
            }
            let env = ["QWEN_ROLE": job.rawValue, "QWEN_PUBLIC_MODEL": model.path, "QWEN_SPLASH_MODEL": "qwen4",
                       "QWEN_PUBLIC_PORT": String(layout.publicPort), "QWEN_PRIVATE_PORT": String(layout.privatePort),
                       "QWEN_SCRIPT": script.path, "QWEN_TRACE": folder.appendingPathComponent("trace").path,
                       "QWEN_ENGINE_LOCK": folder.appendingPathComponent("engine.lock").path]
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

    private func launchctl(_ args: [String]) throws -> String {
        let command = Process()
        let pipe = Pipe()
        command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        command.arguments = args
        command.standardOutput = pipe
        command.standardError = FileHandle.nullDevice
        try command.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        guard command.terminationStatus == 0 else { throw Problem("Test launchctl command failed.") }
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
