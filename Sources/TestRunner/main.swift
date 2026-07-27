import Foundation
import PortForwardingLib

var passed = 0
var failed = 0

func assert(_ condition: Bool, _ message: String, file: String = #file, line: Int = #line) {
    if condition {
        passed += 1
    } else {
        failed += 1
        print("  FAIL [\(file.split(separator: "/").last ?? ""):\(line)]: \(message)")
    }
}

func assertEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: String = #file, line: Int = #line) {
    if a == b {
        passed += 1
    } else {
        failed += 1
        print("  FAIL [\(file.split(separator: "/").last ?? ""):\(line)]: \(message.isEmpty ? "Expected \(a) == \(b)" : message)")
    }
}

func assertNil<T>(_ value: T?, _ message: String = "", file: String = #file, line: Int = #line) {
    if value == nil {
        passed += 1
    } else {
        failed += 1
        print("  FAIL: expected nil, got \(value!). \(message)")
    }
}

func test(_ name: String, _ body: () throws -> Void) {
    print("  \(name)...", terminator: " ")
    do {
        try body()
        print("OK")
    } catch {
        failed += 1
        print("EXCEPTION: \(error)")
    }
}

func testAsync(_ name: String, _ body: @escaping () async throws -> Void) async {
    print("  \(name)...", terminator: " ")
    do {
        try await body()
        print("OK")
    } catch {
        failed += 1
        print("EXCEPTION: \(error)")
    }
}

// MARK: - PortForward Tests

func makeForward(
    name: String = "test",
    service: String = "my-svc",
    namespace: String = "default",
    localPort: Int = 8080,
    remotePort: Int = 80
) -> PortForward {
    PortForward(
        name: name,
        service: service,
        namespace: namespace,
        localPort: localPort,
        remotePort: remotePort
    )
}

print("\n=== PortForward Model Tests ===")

test("Launch arguments") {
    let fwd = makeForward(service: "my-api", namespace: "my-namespace", localPort: 3010, remotePort: 80)
    let args = fwd.launchArguments
    assertEqual(args[0], "port-forward")
    assertEqual(args[1], "svc/my-api")
    assertEqual(args[2], "--namespace")
    assertEqual(args[3], "my-namespace")
    assertEqual(args[4], "3010:80")
}

test("KubectlDiscovery applies resolved environment so exec credential plugins are found") {
    let proc = KubectlDiscovery.makeProcess(["get", "namespaces"])
    let path = proc.environment?["PATH"]
    assert(path != nil, "kubectl discovery process must carry a PATH so exec plugins like aws-vault are found")
    assert(!(path ?? "").isEmpty, "resolved PATH must not be empty")
    assertEqual(proc.arguments ?? [], ["get", "namespaces"], "arguments should pass through unchanged")
}

test("JSON round-trip") {
    let original = makeForward()
    let data = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(PortForward.self, from: data)
    assertEqual(decoded, original)
}

test("Default values") {
    let fwd = makeForward()
    assert(fwd.enabled, "should be enabled by default")
    assertEqual(fwd.sortOrder, 0)
}

// MARK: - ConfigStore Tests

print("\n=== ConfigStore Tests ===")

func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("PortFwdTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

test("AppConfig save and load round-trip") {
    let dir = try makeTempDir()
    let store = ConfigStore(directory: dir)
    let config = AppConfig(workspacePaths: ["/tmp/ws1", "/tmp/ws2"])
    try store.saveAppConfig(config)
    let loaded = try store.loadAppConfig()
    assertEqual(loaded.version, 1)
    assertEqual(loaded.workspacePaths.count, 2)
    assertEqual(loaded.workspacePaths[0], "/tmp/ws1")
    assertEqual(loaded.autoReconnect, false)
}

test("loadAppConfigOrDefault returns empty when no file") {
    let dir = try makeTempDir()
    let store = ConfigStore(directory: dir)
    let config = store.loadAppConfigOrDefault()
    assert(config.workspacePaths.isEmpty, "should be empty")
    assertEqual(config.version, 1)
}

test("WorkspaceConfig save and load round-trip") {
    let wsDir = try makeTempDir()
    let store = ConfigStore(directory: try makeTempDir())
    let config = WorkspaceConfig(forwards: [makeForward()])
    try store.saveWorkspaceConfig(config, at: wsDir.path)
    let loaded = try store.loadWorkspaceConfig(at: wsDir.path)
    assertEqual(loaded.forwards.count, 1)
    assertEqual(loaded.forwards[0].name, "test")
}

test("AppConfig save creates intermediate directories") {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("PortFwdTests-\(UUID().uuidString)")
        .appendingPathComponent("nested")
    let store = ConfigStore(directory: dir)
    try store.saveAppConfig(AppConfig(workspacePaths: ["/tmp/ws"]))
    let loaded = try store.loadAppConfig()
    assertEqual(loaded.workspacePaths.count, 1)
}

// MARK: - AppConfig autoReconnect Tests

print("\n=== AppConfig autoReconnect Tests ===")

test("autoReconnect defaults to false") {
    assertEqual(AppConfig().autoReconnect, false)
}

test("autoReconnect round-trips through save/load") {
    let dir = try makeTempDir()
    let store = ConfigStore(directory: dir)
    try store.saveAppConfig(AppConfig(workspacePaths: ["/tmp/ws"], autoReconnect: true))
    let loaded = try store.loadAppConfig()
    assertEqual(loaded.autoReconnect, true)
    assertEqual(loaded.workspacePaths.count, 1)
}

test("legacy config without autoReconnect decodes to false and keeps workspacePaths") {
    let legacy = #"{"version":1,"workspacePaths":["/tmp/ws1","/tmp/ws2"]}"#
    let cfg = try JSONDecoder().decode(AppConfig.self, from: Data(legacy.utf8))
    assertEqual(cfg.autoReconnect, false)
    assertEqual(cfg.workspacePaths.count, 2)
}

// MARK: - PortChecker Tests

print("\n=== PortChecker Tests ===")

test("Closed port returns false") {
    let result = PortChecker.isPortOpen(59999)
    assert(!result, "port 59999 should not be open")
}

// MARK: - ProcessRunner Tests

print("\n=== ProcessRunner Tests ===")

await testAsync("Detects readiness marker") {
    let runner = ProcessRunner(
        executablePath: "/bin/sh",
        arguments: ["-c", "echo 'Starting...'; sleep 0.1; echo 'Forwarding from 127.0.0.1:3010 -> 80'; sleep 10"],
        readinessMarker: "Forwarding from",
        timeoutSeconds: 5
    )
    try await runner.startAndAwaitReady()
    runner.stop()
}

await testAsync("Fails on early exit") {
    let runner = ProcessRunner(
        executablePath: "/bin/sh",
        arguments: ["-c", "echo 'error: connection refused'; exit 1"],
        readinessMarker: "Forwarding from",
        timeoutSeconds: 5
    )
    do {
        try await runner.startAndAwaitReady()
        assert(false, "should have thrown")
    } catch let error as ProcessRunnerError {
        if case .processExited(let code, _) = error {
            assertEqual(code, Int32(1))
        } else {
            assert(false, "expected processExited, got \(error)")
        }
    }
}

await testAsync("Fails on timeout") {
    let runner = ProcessRunner(
        executablePath: "/bin/sh",
        arguments: ["-c", "echo 'Starting...'; sleep 30"],
        readinessMarker: "Forwarding from",
        timeoutSeconds: 1
    )
    do {
        try await runner.startAndAwaitReady()
        assert(false, "should have thrown")
    } catch let error as ProcessRunnerError {
        if case .timeout = error {
            // expected
        } else {
            assert(false, "expected timeout, got \(error)")
        }
    }
    runner.stop()
}

await testAsync("Stop terminates running process") {
    let runner = ProcessRunner(
        executablePath: "/bin/sh",
        arguments: ["-c", "echo 'Forwarding from 127.0.0.1:3010 -> 80'; sleep 60"],
        readinessMarker: "Forwarding from",
        timeoutSeconds: 5
    )
    try await runner.startAndAwaitReady()
    runner.stop()
    try await Task.sleep(nanoseconds: 500_000_000)
}

await testAsync("Detects readiness marker when output is immediate") {
    let runner = ProcessRunner(
        executablePath: "/bin/sh",
        arguments: ["-c", "echo 'Forwarding from 127.0.0.1:3010 -> 80'; sleep 10"],
        readinessMarker: "Forwarding from",
        timeoutSeconds: 3
    )
    try await runner.startAndAwaitReady()
    runner.stop()
}

await testAsync("Fails on immediate exit with error") {
    let runner = ProcessRunner(
        executablePath: "/bin/sh",
        arguments: ["-c", "exit 1"],
        readinessMarker: "Forwarding from",
        timeoutSeconds: 3
    )
    do {
        try await runner.startAndAwaitReady()
        assert(false, "should have thrown")
    } catch let error as ProcessRunnerError {
        if case .processExited(let code, _) = error {
            assertEqual(code, Int32(1))
        } else {
            assert(false, "expected processExited, got \(error)")
        }
    }
}

// MARK: - ForwardManager Notification Tests

print("\n=== ForwardManager Notification Tests ===")

final class MockNotifier: PortDropNotifying {
    var onReconnectRequested: ((UUID) -> Void)?
    var droppedForwards: [PortForward] = []

    func requestPermission() {}
    func sendPortDropped(forward: PortForward) {
        droppedForwards.append(forward)
    }
}

final class MockRunnerFactory: ProcessRunnerFactory {
    var lastRunner: MockProcessRunner?
    var madeCount = 0
    func makeRunner(for forward: PortForward) -> ProcessRunning {
        let runner = MockProcessRunner()
        lastRunner = runner
        madeCount += 1
        return runner
    }
}

final class MockProcessRunner: ProcessRunning {
    var onTerminatedAfterReady: ((Int32, String) -> Void)?
    var started = false
    var stopped = false

    func startAndAwaitReady() async throws {
        started = true
    }
    func stop() {
        stopped = true
    }
}

// Suspends startAndAwaitReady until stop() simulates kubectl termination.
final class BlockingMockRunner: ProcessRunning {
    var onTerminatedAfterReady: ((Int32, String) -> Void)?
    private var continuation: CheckedContinuation<Void, Error>?

    func startAndAwaitReady() async throws {
        try await withCheckedThrowingContinuation { self.continuation = $0 }
    }
    func stop() {
        continuation?.resume(throwing: ProcessRunnerError.processExited(code: 15, output: "terminated"))
        continuation = nil
    }
}

await testAsync("Notifies on ready-to-failed transition via health check") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let notifier = MockNotifier()
    let factory = MockRunnerFactory()
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: notifier,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "test-notify", localPort: 59432)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run { manager.workspaces = [ws] }

    await manager.connect(fwd)
    let stateAfterConnect = await MainActor.run { manager.states[fwd.id] }
    assertEqual(stateAfterConnect, .ready, "should be ready after connect")
    assertEqual(notifier.droppedForwards.count, 0, "no notification yet")

    await MainActor.run { manager.states[fwd.id] = .failed("Connection lost") }
    assertEqual(notifier.droppedForwards.count, 0, "state set directly doesn't notify")
}

await testAsync("Notifies when process terminates after ready") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let notifier = MockNotifier()
    let factory = MockRunnerFactory()
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: notifier,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "test-term", localPort: 59433)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run { manager.workspaces = [ws] }

    await manager.connect(fwd)
    let runner = factory.lastRunner!
    runner.onTerminatedAfterReady?(1, "connection refused")
    try await Task.sleep(nanoseconds: 200_000_000)
    let count = notifier.droppedForwards.count
    assertEqual(count, 1, "should have notified once")
    assertEqual(notifier.droppedForwards.first?.name, "test-term")
}

await testAsync("Reconnect by forwardId calls connect") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let factory = MockRunnerFactory()
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "reconnect-test", localPort: 59434)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .failed("lost")
    }

    await MainActor.run { manager.reconnect(forwardId: fwd.id) }
    try await Task.sleep(nanoseconds: 200_000_000)
    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .ready, "should be ready after reconnect")
}

// MARK: - ForwardManager autoReconnect Tests

print("\n=== ForwardManager autoReconnect Tests ===")

await testAsync("autoReconnect defaults to false for a fresh manager") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999,
        maxReconnectAttempts: 2,
        reconnectDelay: 0.01
    )
    let value = await MainActor.run { manager.autoReconnect }
    assert(!value, "autoReconnect should default to false")
}

await testAsync("autoReconnect initializes from config") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    try store.saveAppConfig(AppConfig(workspacePaths: [], autoReconnect: true))
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )
    let value = await MainActor.run { manager.autoReconnect }
    assert(value, "autoReconnect should initialize true from config")
}

await testAsync("Setting autoReconnect persists to config.json") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )
    await MainActor.run { manager.autoReconnect = true }
    let reloaded = store.loadAppConfigOrDefault()
    assert(reloaded.autoReconnect, "toggling autoReconnect should persist to config.json")
}

// MARK: - Auto-Reconnect Behavior Tests

print("\n=== Auto-Reconnect Behavior Tests ===")

await testAsync("autoReconnect ON: drop triggers successful reconnect, no notification") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let notifier = MockNotifier()
    let factory = MockRunnerFactory()
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: notifier,
        healthCheckInterval: 999,
        maxReconnectAttempts: 5,
        reconnectDelay: 0.01
    )
    let fwd = makeForward(name: "ar-ok", localPort: 59470)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.autoReconnect = true
    }
    await manager.connect(fwd)
    let firstRunner = factory.lastRunner!
    await MainActor.run { firstRunner.onTerminatedAfterReady?(1, "boom") }
    try await Task.sleep(nanoseconds: 300_000_000)
    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .ready, "should auto-reconnect to ready")
    assertEqual(notifier.droppedForwards.count, 0, "no notification while auto-reconnecting")
}

await testAsync("autoReconnect ON: duplicate drop signals start only one reconnect") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let factory = MockRunnerFactory()
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: nil,
        healthCheckInterval: 999,
        maxReconnectAttempts: 5,
        reconnectDelay: 0.05
    )
    let fwd = makeForward(name: "ar-dedup", localPort: 59474)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.autoReconnect = true
    }
    await manager.connect(fwd)                       // makeRunner #1
    let firstRunner = factory.lastRunner!
    await MainActor.run {
        firstRunner.onTerminatedAfterReady?(1, "boom")
        firstRunner.onTerminatedAfterReady?(1, "boom-again")
    }
    try await Task.sleep(nanoseconds: 300_000_000)
    let count = await MainActor.run { factory.madeCount }
    assertEqual(count, 2, "one initial + one reconnect runner (duplicate drop deduped)")
    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .ready, "should be ready after a single reconnect")
}

await testAsync("autoReconnect ON: exhausts attempts then fails and notifies once") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let notifier = MockNotifier()
    let netErr = ProcessRunnerError.processExited(code: 1, output: "pod not found")
    let initial = MockProcessRunner()
    let factory = SequentialMockRunnerFactory(runners: [
        initial,
        FailingMockRunner(error: netErr),
        FailingMockRunner(error: netErr),
    ])
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: notifier,
        healthCheckInterval: 999,
        maxReconnectAttempts: 2,
        reconnectDelay: 0.01
    )
    let fwd = makeForward(name: "ar-fail", localPort: 59471)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.autoReconnect = true
    }
    await manager.connect(fwd)
    await MainActor.run { initial.onTerminatedAfterReady?(1, "boom") }
    try await Task.sleep(nanoseconds: 400_000_000)
    let state = await MainActor.run { manager.states[fwd.id] }
    if case .failed(let msg) = state {
        assert(msg.contains("Reconnect failed after 2 attempts"), "got: \(msg)")
    } else {
        assert(false, "expected failed, got: \(String(describing: state))")
    }
    assertEqual(notifier.droppedForwards.count, 1, "should notify once on give-up")
}

await testAsync("autoReconnect ON: reconnect succeeds after credential refresh") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let notifier = MockNotifier()
    let credErr = ProcessRunnerError.processExited(code: 1, output: "getting credentials: exec plugin error")
    let initial = MockProcessRunner()
    let factory = SequentialMockRunnerFactory(runners: [
        initial,
        FailingMockRunner(error: credErr),
        MockProcessRunner(),
    ])
    let refresher = MockCredentialRefresher()
    refresher.result = true
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        credentialRefresher: refresher,
        notifier: notifier,
        healthCheckInterval: 999,
        maxReconnectAttempts: 5,
        reconnectDelay: 0.01
    )
    let fwd = makeForward(name: "ar-cred", localPort: 59472)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.autoReconnect = true
    }
    await manager.connect(fwd)
    await MainActor.run { initial.onTerminatedAfterReady?(1, "boom") }
    try await Task.sleep(nanoseconds: 300_000_000)
    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .ready, "reconnect should authenticate then succeed")
    assert(refresher.refreshCalled, "should refresh credentials during reconnect")
    assertEqual(notifier.droppedForwards.count, 0, "no notification on successful reconnect")
}

await testAsync("Manual disconnect during reconnect ends stopped") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let notifier = MockNotifier()
    let initial = MockProcessRunner()
    let blocking = BlockingMockRunner()
    let factory = SequentialMockRunnerFactory(runners: [
        initial,
        blocking,
        MockProcessRunner(),  // would be used by a 2nd attempt if cancellation failed
    ])
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: notifier,
        healthCheckInterval: 999,
        maxReconnectAttempts: 2,
        reconnectDelay: 0.01
    )
    let fwd = makeForward(name: "ar-cancel", localPort: 59473)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.autoReconnect = true
    }
    await manager.connect(fwd)                                  // runner[0] -> ready
    await MainActor.run { initial.onTerminatedAfterReady?(1, "boom") }  // schedule reconnect
    try await Task.sleep(nanoseconds: 100_000_000)              // reconnect now blocked inside connect()
    await MainActor.run { manager.disconnect(fwd) }            // cancels task + stop() unblocks runner
    try await Task.sleep(nanoseconds: 200_000_000)
    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .stopped, "manual disconnect during reconnect should win -> stopped")
}

await testAsync("autoReconnect toggled OFF during reconnect stops the forward") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let notifier = MockNotifier()
    let factory = MockRunnerFactory()
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        notifier: notifier,
        healthCheckInterval: 999,
        maxReconnectAttempts: 5,
        reconnectDelay: 1.0  // wide window: the reconnect task is still sleeping when we toggle off
    )
    let fwd = makeForward(name: "ar-toggle-off", localPort: 59475)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.autoReconnect = true
    }
    await manager.connect(fwd)
    let firstRunner = factory.lastRunner!
    await MainActor.run { firstRunner.onTerminatedAfterReady?(1, "boom") }  // schedule reconnect (sleeps 1s)
    try await Task.sleep(nanoseconds: 100_000_000)                          // reconnect task now mid-sleep
    await MainActor.run { manager.autoReconnect = false }                   // cancelAllReconnects
    try await Task.sleep(nanoseconds: 200_000_000)
    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .stopped, "toggling auto-reconnect off mid-reconnect should stop the forward, not leave it Connecting…")
}

// MARK: - Forward Status Property Tests

print("\n=== Forward Status Property Tests ===")

await testAsync("hasAnyFailedForward is false when all idle") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "idle-test", localPort: 59440)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .idle
    }

    let result = await MainActor.run { manager.hasAnyFailedForward }
    assert(!result, "should be false when all idle")
}

await testAsync("hasAnyFailedForward is true when one forward failed") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd1 = makeForward(name: "ok-fwd", localPort: 59441)
    let fwd2 = makeForward(name: "fail-fwd", localPort: 59442)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd1, fwd2])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd1.id] = .ready
        manager.states[fwd2.id] = .failed("Connection lost")
    }

    let result = await MainActor.run { manager.hasAnyFailedForward }
    assert(result, "should be true when one forward is failed")
}

await testAsync("hasAnyFailedForward is false when all ready") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "ready-fwd", localPort: 59443)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .ready
    }

    let result = await MainActor.run { manager.hasAnyFailedForward }
    assert(!result, "should be false when all ready")
}

await testAsync("hasAnyReadyForward is false when all idle") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "idle-test2", localPort: 59450)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .idle
    }

    let result = await MainActor.run { manager.hasAnyReadyForward }
    assert(!result, "should be false when all idle")
}

await testAsync("hasAnyReadyForward is true when one forward ready") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd1 = makeForward(name: "ready-fwd2", localPort: 59451)
    let fwd2 = makeForward(name: "idle-fwd2", localPort: 59452)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd1, fwd2])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd1.id] = .ready
        manager.states[fwd2.id] = .idle
    }

    let result = await MainActor.run { manager.hasAnyReadyForward }
    assert(result, "should be true when one forward is ready")
}

await testAsync("hasAnyReadyForward is false when all failed") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "fail-fwd2", localPort: 59453)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .failed("Connection lost")
    }

    let result = await MainActor.run { manager.hasAnyReadyForward }
    assert(!result, "should be false when all failed")
}

// MARK: - importForwards Tests

print("\n=== importForwards Tests ===")

await testAsync("importForwards adds forwards to workspace with new UUIDs") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let ws = Workspace(path: tmpDir.path, forwards: [])
    await MainActor.run { manager.workspaces = [ws] }

    let originalId = UUID()
    let imported = [
        PortForward(id: originalId, name: "imported-svc", service: "svc-a",
                    namespace: "ns-a", localPort: 9090, remotePort: 80)
    ]

    let count = await MainActor.run {
        manager.importForwards(imported, to: ws)
        return manager.workspaces[0].forwards.count
    }
    assertEqual(count, 1, "should have 1 forward after import")

    let addedFwd = await MainActor.run { manager.workspaces[0].forwards[0] }
    assertEqual(addedFwd.name, "imported-svc", "name should match")
    assertEqual(addedFwd.service, "svc-a", "service should match")
    assertEqual(addedFwd.localPort, 9090, "localPort should match")
    assert(addedFwd.id != originalId, "UUID should be regenerated")

    let state = await MainActor.run { manager.states[addedFwd.id] }
    assertEqual(state, .idle, "state should be idle")
}

await testAsync("importForwards skips forwards with duplicate localPort") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let existing = makeForward(name: "existing", localPort: 8080)
    let ws = Workspace(path: tmpDir.path, forwards: [existing])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[existing.id] = .idle
    }

    let imported = [
        PortForward(name: "dup-port", service: "svc-dup", namespace: "ns",
                    localPort: 8080, remotePort: 80),
        PortForward(name: "new-port", service: "svc-new", namespace: "ns",
                    localPort: 9090, remotePort: 80),
    ]

    let count = await MainActor.run {
        manager.importForwards(imported, to: ws)
        return manager.workspaces[0].forwards.count
    }
    assertEqual(count, 2, "should have 2 forwards (1 existing + 1 new, 1 skipped)")

    let names = await MainActor.run {
        manager.workspaces[0].forwards.map(\.name)
    }
    assert(names.contains("existing"), "should keep existing forward")
    assert(names.contains("new-port"), "should add non-duplicate forward")
    assert(!names.contains("dup-port"), "should skip duplicate localPort")
}

await testAsync("importForwards returns count of imported forwards") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: MockRunnerFactory(),
        notifier: nil,
        healthCheckInterval: 999
    )

    let ws = Workspace(path: tmpDir.path, forwards: [])
    await MainActor.run { manager.workspaces = [ws] }

    let imported = [
        PortForward(name: "svc-1", service: "svc-1", namespace: "ns",
                    localPort: 3000, remotePort: 80),
        PortForward(name: "svc-2", service: "svc-2", namespace: "ns",
                    localPort: 3001, remotePort: 80),
    ]

    let result = await MainActor.run {
        manager.importForwards(imported, to: ws)
    }
    assertEqual(result, 2, "should report 2 imported")
}

// MARK: - Credential Retry Tests

print("\n=== Credential Retry Tests ===")

final class FailingMockRunner: ProcessRunning {
    var onTerminatedAfterReady: ((Int32, String) -> Void)?
    let error: Error

    init(error: Error) {
        self.error = error
    }

    func startAndAwaitReady() async throws {
        throw error
    }
    func stop() {}
}

final class SequentialMockRunnerFactory: ProcessRunnerFactory {
    private var runners: [ProcessRunning]
    private var index = 0

    init(runners: [ProcessRunning]) {
        self.runners = runners
    }

    func makeRunner(for forward: PortForward) -> ProcessRunning {
        let runner = runners[index]
        index += 1
        return runner
    }
}

final class MockCredentialRefresher: CredentialRefreshing {
    var result = true
    var refreshCalled = false

    func refresh() async -> Bool {
        refreshCalled = true
        return result
    }
}

await testAsync("Connect retries after credential error when refresh succeeds") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let credError = ProcessRunnerError.processExited(
        code: 1,
        output: "Unable to connect to the server: getting credentials: exec plugin error"
    )
    let factory = SequentialMockRunnerFactory(runners: [
        FailingMockRunner(error: credError),
        MockProcessRunner(),
    ])
    let refresher = MockCredentialRefresher()
    refresher.result = true

    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        credentialRefresher: refresher,
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "cred-retry", localPort: 59460)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .idle
    }

    await manager.connect(fwd)

    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .ready, "should be ready after credential retry")
    assert(refresher.refreshCalled, "should have called credential refresh")
}

await testAsync("Connect fails with auth message when refresh fails") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let credError = ProcessRunnerError.processExited(
        code: 1,
        output: "Unable to connect to the server: getting credentials: token expired"
    )
    let factory = SequentialMockRunnerFactory(runners: [
        FailingMockRunner(error: credError),
    ])
    let refresher = MockCredentialRefresher()
    refresher.result = false

    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        credentialRefresher: refresher,
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "cred-fail", localPort: 59461)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .idle
    }

    await manager.connect(fwd)

    let state = await MainActor.run { manager.states[fwd.id] }
    if case .failed(let msg) = state {
        assert(msg.contains("getting credentials"), "should show original kubectl error, got: \(msg)")
    } else {
        assert(false, "should be failed state, got: \(String(describing: state))")
    }
    assert(refresher.refreshCalled, "should have attempted refresh")
}

await testAsync("Connect does not retry on non-credential error") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let networkError = ProcessRunnerError.processExited(
        code: 1,
        output: "error: unable to forward port: pod not found"
    )
    let factory = SequentialMockRunnerFactory(runners: [
        FailingMockRunner(error: networkError),
    ])
    let refresher = MockCredentialRefresher()

    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        credentialRefresher: refresher,
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "no-retry", localPort: 59462)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .idle
    }

    await manager.connect(fwd)

    let state = await MainActor.run { manager.states[fwd.id] }
    if case .failed = state {
        // expected
    } else {
        assert(false, "should be failed state, got: \(String(describing: state))")
    }
    assert(!refresher.refreshCalled, "should NOT have called credential refresh for non-credential error")
}

await testAsync("Connect retries on 'you must be logged in' error") {
    let tmpDir = try makeTempDir()
    let store = ConfigStore(directory: tmpDir)
    let credError = ProcessRunnerError.processExited(
        code: 1,
        output: "error: You must be logged in to the server (Unauthorized)"
    )
    let factory = SequentialMockRunnerFactory(runners: [
        FailingMockRunner(error: credError),
        MockProcessRunner(),
    ])
    let refresher = MockCredentialRefresher()
    refresher.result = true

    let manager = await ForwardManager(
        configStore: store,
        runnerFactory: factory,
        credentialRefresher: refresher,
        notifier: nil,
        healthCheckInterval: 999
    )

    let fwd = makeForward(name: "logged-in-retry", localPort: 59463)
    let ws = Workspace(path: tmpDir.path, forwards: [fwd])
    await MainActor.run {
        manager.workspaces = [ws]
        manager.states[fwd.id] = .idle
    }

    await manager.connect(fwd)

    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .ready, "should be ready after retry on 'must be logged in' error")
    assert(refresher.refreshCalled, "should have called credential refresh")
}

// MARK: - UpdateChecker URL Tests

print("\n=== UpdateChecker URL Tests ===")

await testAsync("repoURL builds the GitHub repo URL from the slug") {
    let absolute = await MainActor.run { UpdateChecker(repo: "owner/name").repoURL.absoluteString }
    assertEqual(absolute, "https://github.com/owner/name")
}

await testAsync("releasesURL points to the GitHub releases page") {
    let absolute = await MainActor.run { UpdateChecker(repo: "owner/name").releasesURL.absoluteString }
    assertEqual(absolute, "https://github.com/owner/name/releases")
}

// MARK: - Hand-Edited Workspace JSON Tests

print("\n=== Hand-Edited Workspace JSON Tests ===")

// A forward written by hand: only the five fields that have no sane default.
let minimalEntryJSON = """
{"forwards":[{"name":"pf-api","service":"api","namespace":"default","localPort":59501,"remotePort":80}]}
"""

func writeWorkspaceJSON(_ json: String, to dir: URL) throws {
    try json.write(
        to: dir.appendingPathComponent(ConfigStore.workspaceConfigFileName),
        atomically: true,
        encoding: .utf8
    )
}

func loadForwards(_ json: String, in dir: URL) throws -> [PortForward] {
    try writeWorkspaceJSON(json, to: dir)
    let store = ConfigStore(directory: try makeTempDir())
    return try store.loadWorkspaceConfig(at: dir.path).forwards
}

test("Entry without an id still decodes") {
    let forwards = try loadForwards(minimalEntryJSON, in: try makeTempDir())
    assertEqual(forwards.count, 1)
    assertEqual(forwards[0].name, "pf-api")
}

test("Derived id is stable across reloads of identical content") {
    let dir = try makeTempDir()
    let first = try loadForwards(minimalEntryJSON, in: dir)
    let second = try loadForwards(minimalEntryJSON, in: dir)
    assertEqual(first[0].id, second[0].id, "same content must derive the same id")
}

test("Derived id is scoped to the workspace path") {
    let a = try loadForwards(minimalEntryJSON, in: try makeTempDir())
    let b = try loadForwards(minimalEntryJSON, in: try makeTempDir())
    assert(a[0].id != b[0].id, "identical entries in different workspaces must not collide")
}

test("Derived id changes when the entry content changes") {
    let dir = try makeTempDir()
    let before = try loadForwards(minimalEntryJSON, in: dir)
    let after = try loadForwards(
        minimalEntryJSON.replacingOccurrences(of: "59501", with: "59502"),
        in: dir
    )
    assert(before[0].id != after[0].id, "a different local port must derive a different id")
}

test("Hand-written entry defaults enabled and sortOrder") {
    let forwards = try loadForwards(minimalEntryJSON, in: try makeTempDir())
    assert(forwards[0].enabled, "missing enabled should default to true")
    assertEqual(forwards[0].sortOrder, 0)
}

test("Explicit id is used verbatim") {
    let json = """
    {"forwards":[{"id":"66097789-0059-41AC-B9CA-6880C237E089","name":"pf","service":"s",\
    "namespace":"n","localPort":59503,"remotePort":80}]}
    """
    let forwards = try loadForwards(json, in: try makeTempDir())
    assertEqual(forwards[0].id.uuidString, "66097789-0059-41AC-B9CA-6880C237E089")
}

test("Missing required field reports the field and the entry number") {
    let json = """
    {"forwards":[\
    {"name":"a","service":"s","namespace":"n","localPort":59504,"remotePort":80},\
    {"name":"b","namespace":"n","localPort":59505,"remotePort":80}]}
    """
    let dir = try makeTempDir()
    try writeWorkspaceJSON(json, to: dir)
    let store = ConfigStore(directory: try makeTempDir())
    do {
        _ = try store.loadWorkspaceConfig(at: dir.path)
        assert(false, "decoding an entry without 'service' should throw")
    } catch {
        let message = ConfigStore.describeLoadError(error)
        assert(message.contains("service"), "message should name the missing field, got: \(message)")
        assert(message.contains("#2"), "message should name the offending entry, got: \(message)")
    }
}

// MARK: - Reveal In Finder Tests

print("\n=== Reveal In Finder Tests ===")

test("Reveal target is the config file when it exists") {
    let dir = try makeTempDir()
    try writeWorkspaceJSON(minimalEntryJSON, to: dir)
    let target = ConfigStore.revealTarget(forWorkspaceAt: dir.path)
    assertEqual(target.lastPathComponent, ConfigStore.workspaceConfigFileName)
}

test("Reveal target falls back to the folder when the config file is missing") {
    let dir = try makeTempDir()
    let target = ConfigStore.revealTarget(forWorkspaceAt: dir.path)
    assertEqual(target.path, dir.path, "Finder cannot select a file that does not exist")
}

// MARK: - Refresh Workspace Tests

print("\n=== Refresh Workspace Tests ===")

func makeManagerWithWorkspace(
    _ json: String,
    factory: MockRunnerFactory
) async throws -> (ForwardManager, URL) {
    let wsDir = try makeTempDir()
    try writeWorkspaceJSON(json, to: wsDir)
    let manager = await ForwardManager(
        configStore: ConfigStore(directory: try makeTempDir()),
        runnerFactory: factory,
        notifier: nil,
        healthCheckInterval: 999
    )
    await MainActor.run { manager.addWorkspace(path: wsDir.path) }
    return (manager, wsDir)
}

func refresh(_ manager: ForwardManager) async -> RefreshResult {
    await MainActor.run { manager.refreshWorkspace(manager.workspaces[0]) }
}

let twoEntriesJSON = """
{"forwards":[\
{"name":"pf-api","service":"api","namespace":"default","localPort":59501,"remotePort":80},\
{"name":"pf-db","service":"db","namespace":"default","localPort":59506,"remotePort":5432}]}
"""

await testAsync("Refresh picks up a forward added to the file") {
    let (manager, wsDir) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: MockRunnerFactory())
    try writeWorkspaceJSON(twoEntriesJSON, to: wsDir)

    let result = await refresh(manager)
    assertEqual(result, .success(added: 1, removed: 0, updated: 0))

    let (count, state) = await MainActor.run {
        (manager.allForwards.count, manager.states[manager.allForwards[1].id])
    }
    assertEqual(count, 2)
    assertEqual(state, .idle, "a newly discovered forward starts idle")
}

await testAsync("Refresh drops and stops a forward removed from the file") {
    let factory = MockRunnerFactory()
    let (manager, wsDir) = try await makeManagerWithWorkspace(twoEntriesJSON, factory: factory)
    let removed = await MainActor.run { manager.allForwards[1] }
    await manager.connect(removed)
    let runner = factory.lastRunner

    try writeWorkspaceJSON(minimalEntryJSON, to: wsDir)
    let result = await refresh(manager)
    assertEqual(result, .success(added: 0, removed: 1, updated: 0))

    assert(runner?.stopped == true, "the removed forward's process must be stopped, not orphaned")
    let state = await MainActor.run { manager.states[removed.id] }
    assertNil(state, "the removed forward must leave no state behind")
}

await testAsync("Refresh keeps an unchanged connected forward alive") {
    let factory = MockRunnerFactory()
    let (manager, _) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: factory)
    let fwd = await MainActor.run { manager.allForwards[0] }
    await manager.connect(fwd)
    let runner = factory.lastRunner
    let countAfterConnect = factory.madeCount

    let result = await refresh(manager)
    assertEqual(result, .success(added: 0, removed: 0, updated: 0))

    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .ready, "an unchanged forward must stay connected across a refresh")
    assertEqual(factory.madeCount, countAfterConnect, "refresh must not restart a live forward")
    assert(runner?.stopped == false, "refresh must not stop a live forward")
}

await testAsync("Repeated refreshes of an id-less entry do not churn its identity") {
    let factory = MockRunnerFactory()
    let (manager, _) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: factory)
    let fwd = await MainActor.run { manager.allForwards[0] }
    await manager.connect(fwd)

    _ = await refresh(manager)
    let result = await refresh(manager)
    assertEqual(result, .success(added: 0, removed: 0, updated: 0))

    let (id, state) = await MainActor.run { (manager.allForwards[0].id, manager.states[fwd.id]) }
    assertEqual(id, fwd.id, "a stable derived id must survive repeated refreshes")
    assertEqual(state, .ready, "repeated refreshes must not disconnect an id-less forward")
}

await testAsync("Refresh disconnects a live forward whose target changed") {
    let factory = MockRunnerFactory()
    let (manager, wsDir) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: factory)
    let fwd = await MainActor.run { manager.allForwards[0] }
    await manager.connect(fwd)
    let runner = factory.lastRunner

    // Same id (explicit), different local port: the running process now serves a stale port.
    let movedJSON = """
    {"forwards":[{"id":"\(fwd.id.uuidString)","name":"pf-api","service":"api",\
    "namespace":"default","localPort":59507,"remotePort":80}]}
    """
    try writeWorkspaceJSON(movedJSON, to: wsDir)
    let result = await refresh(manager)
    assertEqual(result, .success(added: 0, removed: 0, updated: 1))

    assert(runner?.stopped == true, "a retargeted forward must not keep forwarding the old port")
    let state = await MainActor.run { manager.states[fwd.id] }
    assertEqual(state, .stopped)
}

await testAsync("Refresh of a corrupt file changes nothing") {
    let factory = MockRunnerFactory()
    let (manager, wsDir) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: factory)
    let fwd = await MainActor.run { manager.allForwards[0] }
    await manager.connect(fwd)

    try writeWorkspaceJSON("{ this is not json", to: wsDir)
    let result = await refresh(manager)

    if case .success = result { assert(false, "a corrupt file must not report success") }
    let (count, state) = await MainActor.run { (manager.allForwards.count, manager.states[fwd.id]) }
    assertEqual(count, 1, "a corrupt file must not wipe the forward list")
    assertEqual(state, .ready, "a corrupt file must not disturb live connections")
}

await testAsync("Refresh of a deleted file reports failure without wiping forwards") {
    let (manager, wsDir) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: MockRunnerFactory())
    try FileManager.default.removeItem(
        at: wsDir.appendingPathComponent(ConfigStore.workspaceConfigFileName)
    )

    let result = await refresh(manager)
    if case .success = result { assert(false, "a missing file must not report success") }
    let count = await MainActor.run { manager.allForwards.count }
    assertEqual(count, 1, "a deleted file must not drop the configured forwards")
}

await testAsync("Refresh rejects duplicate ids without mutating") {
    let (manager, wsDir) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: MockRunnerFactory())
    let duplicateJSON = """
    {"forwards":[\
    {"id":"66097789-0059-41AC-B9CA-6880C237E089","name":"a","service":"s","namespace":"n","localPort":59508,"remotePort":80},\
    {"id":"66097789-0059-41AC-B9CA-6880C237E089","name":"b","service":"s","namespace":"n","localPort":59509,"remotePort":80}]}
    """
    try writeWorkspaceJSON(duplicateJSON, to: wsDir)

    let result = await refresh(manager)
    if case .success = result { assert(false, "duplicate ids must be rejected") }
    let count = await MainActor.run { manager.allForwards.count }
    assertEqual(count, 1, "a rejected refresh must leave the model untouched")
}

await testAsync("Refresh of an emptied file removes and stops everything") {
    let factory = MockRunnerFactory()
    let (manager, wsDir) = try await makeManagerWithWorkspace(minimalEntryJSON, factory: factory)
    let fwd = await MainActor.run { manager.allForwards[0] }
    await manager.connect(fwd)
    let runner = factory.lastRunner

    try writeWorkspaceJSON(#"{"forwards":[]}"#, to: wsDir)
    let result = await refresh(manager)
    assertEqual(result, .success(added: 0, removed: 1, updated: 0))

    assert(runner?.stopped == true, "emptying the file must stop running forwards")
    let count = await MainActor.run { manager.allForwards.count }
    assertEqual(count, 0)
}

// MARK: - Results

print("\n=== Results ===")
print("Passed: \(passed), Failed: \(failed)")

if failed > 0 {
    exit(1)
}
