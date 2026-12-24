import Foundation
import HangerClient
import HangerCore
import HangerGit
import HangerLauncher
import HangerMCP
import MCP
import Synchronization
import Testing

@testable import HangerDaemon

/// Runs a real daemon on a real socket, with `/bin/sh` standing in for the agent.
@Suite(.timeLimit(.minutes(1))) struct DaemonTests {
  private func withDaemon(
    gracePeriod: Duration = .seconds(5),
    simulators: FakeSimulators = FakeSimulators([]),
    jobs: JobQueue? = nil,
    _ body: (DaemonClient, HangerPaths) async throws -> Void
  ) async throws {
    // The usual temporary directory is too long for a socket path.
    let root = URL(filePath: "/tmp/hanger-test-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    // An empty ZDOTDIR and HOME keep the developer's own shell setup out of the tests.
    let home = root.appending(path: "home")
    try FileManager.default.createDirectory(
      at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: root.path(percentEncoded: false))
    let homePath = home.path(percentEncoded: false)
    let environment = [
      "SHELL": "/bin/zsh", "HOME": homePath, "ZDOTDIR": homePath, "PATH": "/usr/bin:/bin",
      "CLAUDECODE": "1", "HANGER_JOB": "1",
    ]
    let paths = HangerPaths(root: root)
    let server = DaemonServer(
      paths: paths,
      manager: SessionManager(environment: environment, stopGracePeriod: gracePeriod),
      simulators: SimulatorPool(control: simulators, pollInterval: .milliseconds(20)),
      peers: PeerService(
        paths: paths, name: root.lastPathComponent, port: 0, invitationLifetime: 60,
        usesBonjour: false),
      jobs: jobs,
      runner: CommandRunner(environment: environment, stopGracePeriod: gracePeriod))
    let (ready, continuation) = AsyncStream.makeStream(of: Void.self)
    let task = Task {
      defer { continuation.finish() }
      try await server.run { continuation.yield() }
    }
    for await _ in ready { break }
    do {
      try await body(DaemonClient(paths: paths), paths)
    } catch {
      task.cancel()
      _ = await task.result
      throw error
    }
    task.cancel()
    _ = await task.result
  }

  private func request(
    _ script: String,
    size: TerminalSize = .standard
  ) -> SessionRequest {
    SessionRequest(
      agent: .claude, workingDirectory: "/private/tmp", arguments: ["-c", script],
      executable: "/bin/sh", size: size)
  }

  private func read(
    _ attached: AttachedSession,
    until marker: String
  ) async throws -> String {
    var text = Data()
    while !String(decoding: text, as: UTF8.self).contains(marker) {
      guard case .output(let data) = try await attached.nextEvent() else {
        Issue.record("Ended before \(marker): \(String(decoding: text, as: UTF8.self))")
        break
      }
      text.append(data)
    }
    return String(decoding: text, as: UTF8.self)
  }

  private func readToEnd(_ attached: AttachedSession) async throws -> (text: String, code: Int32?) {
    var text = Data()
    while let event = try await attached.nextEvent() {
      switch event {
      case .output(let data): text.append(data)
      case .exited(let code): return (String(decoding: text, as: UTF8.self), code)
      }
    }
    return (String(decoding: text, as: UTF8.self), nil)
  }

  @Test func reportsStatus() async throws {
    try await withDaemon { client, _ in
      let status = try await client.status()
      #expect(status.version == HangerVersion.current)
    }
  }

  @Test func reportsAMissingDaemon() async {
    let client = DaemonClient(paths: HangerPaths(root: URL(filePath: "/tmp/hanger-nowhere")))
    await #expect(throws: DaemonClientError.notRunning) { try await client.status() }
  }

  @Test func reportsAMissingBundle() async throws {
    try await withDaemon { client, paths in
      let request = WorkspaceRequest(
        repository: Repository(name: "a", rootCommit: String(repeating: "a", count: 40)))
      await #expect(throws: CocoaError.self) {
        try await client.createWorkspace(request, from: paths.root.appending(path: "missing"))
      }
    }
  }

  @Test func givesTheAgentARealTerminal() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(
        request(
          #"tty; ps -o tty= -p $$; stty size; pwd; echo "nested=[$CLAUDECODE$HANGER_JOB] id=$HANGER_SESSION_ID"; exit 3"#,
          size: TerminalSize(columns: 101, rows: 33)))
      let attached = try await client.attach(
        to: session.id, size: TerminalSize(columns: 101, rows: 33))
      let (text, code) = try await readToEnd(attached)
      #expect(code == 3)
      let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
      #expect(lines.count == 5, "\(text)")
      #expect(lines[0].hasPrefix("/dev/ttys"))
      // The controlling terminal, not just the open one. Ctrl-C depends on it.
      #expect(lines[0] == "/dev/\(lines[1])")
      #expect(lines[2] == "33 101")
      #expect(lines[3] == "/private/tmp")
      #expect(lines[4] == "nested=[] id=\(session.id.uuidString)")
    }
  }

  @Test func sessionSurvivesDetachingAndReplaysOutput() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(
        request("echo first; read line; echo got-$line; read line; echo done-$line"))
      let first = try await client.attach(to: session.id, size: .standard)
      _ = try await read(first, until: "first")
      try await first.send(Data("one\r".utf8))
      _ = try await read(first, until: "got-one")
      first.detach()

      #expect(try await client.sessions().map(\.state) == [.running])
      let second = try await client.attach(to: session.id, size: .standard)
      let replay = try await read(second, until: "got-one")
      #expect(replay.contains("first"))
      try await second.send(Data("two\r".utf8))
      let (rest, code) = try await readToEnd(second)
      #expect(rest.contains("done-two"))
      #expect(code == 0)
    }
  }

  @Test func severalClientsSeeTheSameSession() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(request("echo ready; read line; echo got-$line"))
      let one = try await client.attach(to: session.id, size: .standard)
      let two = try await client.attach(to: session.id, size: .standard)
      _ = try await read(one, until: "ready")
      _ = try await read(two, until: "ready")
      try await one.send(Data("hi\r".utf8))
      #expect(try await readToEnd(one).text.contains("got-hi"))
      #expect(try await readToEnd(two).text.contains("got-hi"))
    }
  }

  @Test func resizeAndControlCReachTheAgent() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(
        request("trap 'stty size' WINCH; trap 'echo interrupted; exit 7' INT; echo ready; while :; do sleep 0.05; done"))
      let attached = try await client.attach(to: session.id, size: .standard)
      _ = try await read(attached, until: "ready")
      try await attached.resize(TerminalSize(columns: 120, rows: 40))
      _ = try await read(attached, until: "40 120")
      try await attached.send(Data([0x03]))
      let (text, code) = try await readToEnd(attached)
      #expect(text.contains("interrupted"))
      #expect(code == 7)
    }
  }

  @Test func deliversLargeOutputCompletelyAndInOrder() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(
        request("read go; i=0; while [ $i -lt 20000 ]; do echo line-$i; i=$((i+1)); done"))
      let attached = try await client.attach(to: session.id, size: .standard)
      try await attached.send(Data("\r".utf8))
      let (text, code) = try await readToEnd(attached)
      let numbers = text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("line-") }
        .compactMap { Int($0.dropFirst(5)) }
      #expect(numbers == Array(0..<20000))
      #expect(code == 0)
    }
  }

  @Test func inputSentJustBeforeDetachingArrives() async throws {
    try await withDaemon { client, paths in
      for attempt in 0..<10 {
        let file = paths.root.appending(path: "got-\(attempt)").path(percentEncoded: false)
        let session = try await client.createSession(
          request("stty -echo; while :; do echo $RANDOM; done & read line; echo $line > \(file); wait"))
        let attached = try await client.attach(to: session.id, size: .standard)
        for _ in 0..<20 { _ = try await attached.nextEvent() }
        try await attached.send(Data("hello\r".utf8))
        attached.detach()
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: file), ContinuousClock.now < deadline {
          try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: file), "attempt \(attempt)")
        _ = try await client.stopSession(session.id)
      }
    }
  }

  @Test func aSlowClientStaysConnected() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(
        request("read go; yes 0123456789abcdef | head -c 9000000; echo; echo the-end"))
      let attached = try await client.attach(to: session.id, size: .standard)
      try await attached.send(Data("\r".utf8))
      while try await client.sessions().first?.state.isAlive == true {
        try await Task.sleep(for: .milliseconds(50))
      }
      let (text, code) = try await readToEnd(attached)
      #expect(code == 0)
      #expect(text.contains("the-end"))
    }
  }

  @Test func shutsDownWhileAnAgentIgnoresALargePaste() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(request("stty raw; echo ready; sleep 100"))
      let attached = try await client.attach(to: session.id, size: .standard)
      _ = try await read(attached, until: "ready")
      let paste = Task {
        for _ in 0..<64 { try await attached.send(Data(repeating: 0x61, count: 256 * 1024)) }
      }
      try await Task.sleep(for: .milliseconds(300))
      paste.cancel()
    }
  }

  @Test func stopKillsAnAgentThatIgnoresTheRequest() async throws {
    try await withDaemon(gracePeriod: .milliseconds(200)) { client, _ in
      let session = try await client.createSession(
        request("trap '' HUP TERM; echo ready; while :; do sleep 0.05; done"))
      let attached = try await client.attach(to: session.id, size: .standard)
      _ = try await read(attached, until: "ready")
      let stopped = try await client.stopSession(session.id)
      #expect(stopped.state == .exited(code: 128 + SIGKILL))
    }
  }

  @Test func shutdownKillsAnAgentThatIgnoresTheRequest() async throws {
    let processID = Mutex<pid_t?>(nil)
    try await withDaemon(gracePeriod: .milliseconds(200)) { client, _ in
      let session = try await client.createSession(
        request("trap '' HUP TERM; echo pid=$$.; while :; do sleep 0.05; done"))
      let attached = try await client.attach(to: session.id, size: .standard)
      let text = try await read(attached, until: ".")
      let match = try #require(text.firstMatch(of: /pid=(\d+)\./))
      processID.withLock { $0 = pid_t(match.1) }
    }
    let id = try #require(processID.withLock { $0 })
    #expect(kill(id, 0) == -1 && errno == ESRCH)
  }

  @Test func worksInADirectoryReachedThroughASymbolicLink() async throws {
    try await withDaemon { client, _ in
      var linked = request("exit 0")
      linked.workingDirectory = "/tmp"
      let session = try await client.createSession(linked)
      #expect(session.workingDirectory == "/tmp")
    }
  }

  @Test func aSessionReturnsItsSimulatorWhenItEnds() async throws {
    let simulators = FakeSimulators([(id: "A", type: "Phone")])
    try await withDaemon(simulators: simulators) { client, _ in
      let first = try await client.createSession(request("read line"))
      let second = try await client.createSession(request("read line"))
      let device = try await client.takeSimulator(
        SimulatorRequest(device: "Phone", holder: .session(first.id)))
      let waiting = Task {
        try await client.takeSimulator(
          SimulatorRequest(device: "Phone", holder: .session(second.id)))
      }
      while try await client.simulators().waiting.isEmpty {}
      _ = try await client.stopSession(first.id)
      #expect(try await waiting.value == device)
      _ = try await client.stopSession(second.id)
      await #expect(throws: DaemonClientError.self) {
        try await client.takeSimulator(SimulatorRequest(device: nil, holder: .session(second.id)))
      }
    }
    #expect(await simulators.log == ["boot A", "shutdown A"])
  }

  @Test func aClientThatLeavesGivesUpItsPlaceInTheQueue() async throws {
    try await withDaemon(simulators: FakeSimulators([(id: "A", type: "Phone")])) { client, _ in
      let holder = SimulatorHolder.process(getpid())
      _ = try await client.takeSimulator(SimulatorRequest(device: nil, holder: holder))
      let session = try await client.createSession(request("read line"))
      let waiting = Task {
        try await client.takeSimulator(
          SimulatorRequest(device: nil, holder: .session(session.id)))
      }
      while try await client.simulators().waiting.isEmpty {}
      waiting.cancel()
      _ = await waiting.result
      while try await !client.simulators().waiting.isEmpty {}
      #expect(try await client.releaseSimulator(.heldBy(holder)) == ["A"])
    }
  }

  @Test func agentsBorrowSimulatorsOverMCP() async throws {
    try await withDaemon(simulators: FakeSimulators([(id: "A", type: "Phone")])) { client, _ in
      let session = try await client.createSession(request("read line"))
      let (near, far) = InMemoryTransport.makePair()
      let serving = Task {
        try await MCPServer(client: client, holder: .session(session.id)).run(on: far)
      }
      // The first message is lost if it is sent before the server listens. The client then tries again.
      let agent = Client(
        name: "test", version: "1", configuration: .init(discoveryTimeout: .milliseconds(200)))
      try await agent.connect(transport: near)
      let unknown = try await agent.callTool(name: "sim_lease", arguments: ["device": "Watch"])
      #expect(unknown.isError)
      let lease = try await agent.callTool(name: "sim_lease", arguments: ["device": "Phone"])
      #expect(lease.content.first?.textValue?.contains("UDID: A") == true)
      let status = try await agent.callTool(name: "sim_status", arguments: [:])
      #expect(status.content.first?.textValue?.contains("| yours | A") == true)

      let other = SimulatorHolder.process(getpid())
      let waiting = Task {
        try await client.takeSimulator(SimulatorRequest(device: nil, holder: other))
      }
      while try await client.simulators().waiting.isEmpty {}
      let blocked = Task { try await agent.callTool(name: "sim_release", arguments: [:]) }
      #expect(try await blocked.value.content.first?.textValue == "Returned A.")
      #expect(try await waiting.value.id == "A")
      await agent.disconnect()
      serving.cancel()
      _ = await serving.result
    }
  }

  /// A process that runs until the test ends, standing in for a build.
  private func withBuilds(
    _ count: Int,
    _ body: ([Job]) async throws -> Void
  ) async throws {
    let processes = (0..<count).map { _ in Process() }
    for process in processes {
      process.executableURL = URL(filePath: "/bin/sleep")
      process.arguments = ["60"]
      try process.run()
    }
    defer { processes.forEach { $0.terminate() } }
    try await body(
      processes.map { Job(processID: $0.processIdentifier, tool: "xcodebuild", directory: "/") })
  }

  @Test func makesBuildsWait() async throws {
    struct Failure: Error {}
    let jobs = JobQueue(pollInterval: .milliseconds(20)) { throw Failure() }
    try await withDaemon(jobs: jobs) { client, _ in
      try await withBuilds(2) { builds in
        try await client.startJob(builds[0])
        let waiting = Task { try await client.startJob(builds[1]) }
        while try await client.jobs().waiting.isEmpty {}
        #expect(try await client.jobs() == JobOverview(running: [builds[0]], waiting: [builds[1]]))
        // Whoever asked is gone, so nobody may get the room it waited for.
        waiting.cancel()
        _ = await waiting.result
        while try await !client.jobs().waiting.isEmpty {}
        #expect(try await client.jobs().running == [builds[0]])
      }
    }
  }

  private final class Output: Sendable {
    private let events = Mutex<[RunEvent]>([])
    var all: [RunEvent] { events.withLock { $0 } }
    var standardOutput: String { text { if case .standardOutput(let data) = $0 { data } else { nil } } }
    var standardError: String { text { if case .standardError(let data) = $0 { data } else { nil } } }

    func add(_ event: RunEvent) { events.withLock { $0.append(event) } }

    private func text(_ data: (RunEvent) -> Data?) -> String {
      String(decoding: all.compactMap(data).reduce(Data(), +), as: UTF8.self)
    }
  }

  private func withSource(
    _ body: (URL, [String: String]) async throws -> Void
  ) async throws {
    let root = URL(filePath: "/private/tmp/hanger-src-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appending(path: "App", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(
      at: source.appending(path: "Sub"), withIntermediateDirectories: true)
    let environment = ["HOME": root.path(percentEncoded: false), "PATH": "/usr/bin:/bin"]
    let git = Git(directory: source, environment: environment)
    try await git("init", "--quiet", "--initial-branch=main")
    try await git("config", "user.name", "Test")
    try await git("config", "user.email", "test@example.com")
    try Data("build/\n".utf8).write(to: source.appending(path: ".gitignore"))
    try Data("one".utf8).write(to: source.appending(path: "Sub/a.txt"))
    try await git("add", "--all")
    try await git("commit", "--quiet", "-m", "First")
    try await body(source, environment)
  }

  @Test func runsACommandInACopy() async throws {
    try await withDaemon { client, paths in
      try await withSource { source, environment in
        try Data("uncommitted".utf8).write(to: source.appending(path: "Sub/a.txt"))
        let output = Output()
        let code = try await client.run(
          [
            "/bin/sh", "-c",
            #"cat a.txt; echo " $0 [$CLAUDECODE] [$HANGER_JOB] $$ $(cat | wc -c)"; echo oops >&2; exit 7"#,
            source.appending(path: "Sub/a.txt").path(percentEncoded: false),
          ],
          inCopyOf: source.appending(path: "Sub"), environment: environment, onEvent: output.add)
        #expect(code == 7)
        let words = output.standardOutput.split(whereSeparator: \.isWhitespace)
        try #require(words.count == 6, "\(output.standardOutput)")
        #expect(words[0] == "uncommitted")
        // A path into the repository leads into the copy.
        #expect(words[1] == "./../Sub/a.txt")
        #expect(words[2] == "[]")
        // Builds it starts belong to the same job, and it cannot wait for input.
        #expect(words[3] == "[\(words[4])]")
        #expect(words[5] == "0")
        #expect(output.standardError == "oops\n")
        #expect(try await client.jobs() == JobOverview(running: [], waiting: []))
        #expect(try await client.workspaces().map(\.isInUse) == [false])
        #expect(
          try FileManager.default.contentsOfDirectory(
            atPath: paths.uploads.path(percentEncoded: false)
          ).isEmpty)
      }
    }
  }

  @Test func reportsHowACommandEnded() async throws {
    try await withDaemon { client, _ in
      try await withSource { source, environment in
        var codes: [Int32] = []
        for command in [["true"], ["/bin/sh", "-c", "kill -TERM $$"], ["no-such-command"]] {
          codes.append(
            try await client.run(command, inCopyOf: source, environment: environment) { _ in })
        }
        #expect(codes == [0, 143, 127])
      }
    }
  }

  @Test func bringsTheResultBundleBack() async throws {
    try await withDaemon { client, _ in
      try await withSource { source, environment in
        let script = """
          #!/bin/sh
          echo "$@"
          while [ $# -gt 0 ]; do
            [ "$1" = -resultBundlePath ] && bundle=$2
            shift
          done
          [ -e "$bundle" ] && exit 9
          mkdir "$bundle" && echo result > "$bundle/Info.plist"
          exit 65
          """
        let tool = source.appending(path: "xcodebuild")
        try Data(script.utf8).write(to: tool)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o755], ofItemAtPath: tool.path(percentEncoded: false))
        for name in ["First", "Second"] {
          let output = Output()
          // It comes back even though the tests failed.
          let code = try await client.run(
            [
              "./xcodebuild", "-scheme", "App", "test", "-resultBundlePath",
              "build/\(name).xcresult",
            ],
            inCopyOf: source, environment: environment, onEvent: output.add)
          #expect(code == 65)
          let bundle = source.appending(path: "build/\(name).xcresult")
          #expect(
            try String(contentsOf: bundle.appending(path: "Info.plist"), encoding: .utf8)
              == "result\n")
          #expect(output.standardOutput.hasPrefix("-derivedDataPath /"))
          #expect(
            try FileManager.default.contentsOfDirectory(
              atPath: source.appending(path: "build").path(percentEncoded: false)
            ).allSatisfy { $0.hasSuffix(".xcresult") })
        }
        let output = Output()
        await #expect(throws: RunError.self) {
          try await client.run(
            ["./xcodebuild", "test", "-resultBundlePath", "build/First.xcresult"],
            inCopyOf: source, environment: environment, onEvent: output.add)
        }
        #expect(output.all.isEmpty)
      }
    }
  }

  @Test(arguments: [
    "sleep 100 & echo $$ $!; wait",
    "trap '' TERM; sleep 100 & echo $$ $!; wait",
    // Only what it started ignores the signal, so it outlives the command itself.
    "(trap '' TERM; exec sleep 100) & sleep 0.1; echo $$ $!; wait",
  ])
  func stopsTheCommandWhenNobodyWaitsForIt(script: String) async throws {
    try await withDaemon(gracePeriod: .milliseconds(100)) { client, _ in
      try await withSource { source, environment in
        let output = Output()
        let run = Task {
          try await client.run(
            ["/bin/sh", "-c", script], inCopyOf: source,
            environment: environment, onEvent: output.add)
        }
        while !output.standardOutput.hasSuffix("\n") { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await client.workspaces().map(\.isInUse) == [true])
        let id = try #require(try await client.workspaces().first?.workspace.id)
        await #expect(throws: DaemonClientError.self) {
          try await client.removeWorkspace(id, force: true)
        }
        run.cancel()
        _ = await run.result
        for text in output.standardOutput.split(whereSeparator: \.isWhitespace) {
          let process = try #require(pid_t(text))
          while kill(process, 0) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        while try await client.workspaces().contains(where: \.isInUse) {}
        #expect(try await client.jobs().running.isEmpty)
      }
    }
  }

  @Test func looksAtSimulatorsOnAnotherMac() async throws {
    let phones = FakeSimulators([("A", "Phone"), ("B", "Phone")], booted: ["A"])
    try await withPairedDaemons(farSimulators: phones) { near, far, host in
      let client = near.on(host.id)
      let image = try await client.screenshot(ScreenshotRequest(simulatorID: "A", display: "3"))
      #expect(String(decoding: image, as: UTF8.self) == "A 3")
      // Larger than what fits into one frame.
      let large = try await client.screenshot(ScreenshotRequest(simulatorID: "A", display: "large"))
      #expect(large.count == 20_000_007)
      #expect(
        try FileManager.default.contentsOfDirectory(
          atPath: far.paths.uploads.path(percentEncoded: false)
        ).isEmpty)
      let text = Mutex("")
      try await client.log(LogRequest(simulatorID: "A", past: "5m")) { data in
        text.withLock { $0 += String(decoding: data, as: UTF8.self) }
      }
      #expect(text.withLock { $0 } == "first\nlast\n")

      // Neither may reach a simulator that is off, or anything else simctl would take for one.
      for id in ["B", "booted", "all"] {
        await #expect(throws: DaemonClientError.self) {
          try await client.screenshot(ScreenshotRequest(simulatorID: id))
        }
        await #expect(throws: DaemonClientError.self) {
          try await client.log(LogRequest(simulatorID: id, past: "5m")) { _ in }
        }
      }
      await #expect(throws: DaemonClientError.rejected("no such display")) {
        try await client.screenshot(ScreenshotRequest(simulatorID: "A", display: "bad"))
      }
      await #expect(throws: DaemonClientError.rejected("bad predicate")) {
        try await client.log(LogRequest(simulatorID: "A", predicate: "bad")) { _ in }
      }
    }
  }

  @Test func stopsLookingWhenNobodyWaitsForIt() async throws {
    let phones = FakeSimulators([("A", "Phone")], booted: ["A"])
    try await withPairedDaemons(farSimulators: phones) { near, _, host in
      let client = near.on(host.id)
      let log = Task { try await client.log(LogRequest(simulatorID: "A")) { _ in } }
      let screenshot = Task {
        _ = try await client.screenshot(ScreenshotRequest(simulatorID: "A", display: "slow"))
      }
      while await phones.openRequests < 2 { try await Task.sleep(for: .milliseconds(5)) }
      for task in [log, screenshot] {
        task.cancel()
        _ = await task.result
      }
      while await phones.openRequests > 0 { try await Task.sleep(for: .milliseconds(5)) }
    }
  }

  @Test func asksForTheLogInWordsItKnows() {
    #expect(
      LogRequest(simulatorID: "A", level: .debug, predicate: "x").command
        == ["log", "stream", "--level", "debug", "--style", "compact", "--predicate", "x"])
    #expect(
      LogRequest(simulatorID: "A", level: .debug, past: "5m").command
        == ["log", "show", "--last", "5m", "--info", "--debug", "--style", "compact"])
    #expect(
      LogRequest(simulatorID: "A", past: "5m").command
        == ["log", "show", "--last", "5m", "--style", "compact"])
  }

  @Test func saysThatTheConnectionWasLost() async throws {
    let output = Output()
    let run = Mutex<Task<Int32, any Error>?>(nil)
    try await withSource { source, environment in
      try await withDaemon { client, _ in
        run.withLock {
          $0 = Task {
            try await client.run(
              ["/bin/sh", "-c", "echo ready; exec sleep 100"], inCopyOf: source,
              environment: environment, onEvent: output.add)
          }
        }
        while output.standardOutput.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
      }
      let task = try #require(run.withLock { $0 })
      await #expect(throws: DaemonClientError.lostCommand) { try await task.value }
    }
  }

  @Test func commandsWaitForBuilds() async throws {
    struct Failure: Error {}
    let jobs = JobQueue(pollInterval: .milliseconds(20)) { throw Failure() }
    try await withDaemon(jobs: jobs) { client, _ in
      try await withSource { source, environment in
        try await withBuilds(1) { builds in
          try await client.startJob(builds[0])
          let output = Output()
          let run = Task {
            try await client.run(
              ["echo", "ran"], inCopyOf: source, environment: environment, onEvent: output.add)
          }
          while !output.all.contains(.waiting) { try await Task.sleep(for: .milliseconds(5)) }
          #expect(output.standardOutput.isEmpty)
          #expect(try await client.jobs().waiting.map(\.tool) == ["echo"])
          kill(builds[0].processID, SIGKILL)
          #expect(try await run.value == 0)
          #expect(output.standardOutput == "ran\n")
        }
      }
    }
  }

  @Test func runsACommandOnAnotherMac() async throws {
    try await withPairedDaemons { near, far, host in
      try await withSource { source, environment in
        let output = Output()
        let code = try await near.on(host.id).run(
          ["/bin/sh", "-c", "head -c 3000000 /dev/zero; exit 3"], inCopyOf: source,
          environment: environment, onEvent: output.add)
        #expect(code == 3)
        #expect(output.standardOutput.utf8.count == 3_000_000)
        #expect(try await far.workspaces().count == 1)
        #expect(try await near.workspaces().isEmpty)
      }
    }
  }

  @Test func measuringForBuildsDoesNotHideWhatSessionsUse() async throws {
    try await withDaemon { client, _ in
      _ = try await client.createSession(request("while :; do :; done"))
      _ = try await client.resourcesEverywhere()
      try await withBuilds(2) { builds in
        try await client.startJob(builds[0])
        // Looking for room for the second one measures this Mac.
        let second = Task { try await client.startJob(builds[1]) }
        try await Task.sleep(for: .milliseconds(1200))
        let usage = try await client.resourcesEverywhere().first?.resources?.sessions.first
        #expect(try #require(usage).coreUsage > 0)
        second.cancel()
        _ = await second.result
      }
    }
  }

  @Test func agentsReportWhatTheyAreDoing() async throws {
    try await withDaemon { client, _ in
      let session = try await client.createSession(request("read line"))
      #expect(try await client.report(ActivityReport(.waiting), for: session.id).state == .waitingForInput)
      #expect(try await client.sessions().map(\.state) == [.waitingForInput])
      #expect(try await client.report(ActivityReport(.running), for: session.id).state == .running)
      let stopped = try await client.stopSession(session.id)
      #expect(try await client.report(ActivityReport(.waiting), for: session.id).state == stopped.state)
      await #expect(throws: DaemonClientError.self) {
        try await client.report(ActivityReport(.waiting), for: UUID())
      }
    }
  }

  @Test func aSubagentDoesNotHideThatTheAgentWaits() async throws {
    try await withDaemon { client, _ in
      let id = try await client.createSession(request("read line")).id
      func state(
        after activity: AgentActivity,
        by subagent: String? = nil
      ) async throws -> SessionState {
        try await client.report(ActivityReport(activity, subagentID: subagent), for: id).state
      }
      #expect(try await state(after: .waiting) == .waitingForInput)
      #expect(try await state(after: .running, by: "a") == .waitingForInput)
      #expect(try await state(after: .waiting, by: "a") == .waitingForInput)
      #expect(try await state(after: .running) == .waitingForInput)
      #expect(try await state(after: .running, by: "a") == .running)
      #expect(try await state(after: .waiting, by: "b") == .waitingForInput)
      #expect(try await state(after: .prompted) == .running)
    }
  }

  private func withPairedDaemons(
    farSimulators: FakeSimulators = FakeSimulators([]),
    _ body: (DaemonClient, DaemonClient, PairedHost) async throws -> Void
  ) async throws {
    try await withDaemon { near, _ in
      try await withDaemon(simulators: farSimulators) { far, _ in
        let invitation = try await far.inviteHost()
        let address = HostAddress(name: "127.0.0.1", port: invitation.port)
        let host = try await near.pairHost(.address(address), code: invitation.code)
        try await body(near, far, host)
      }
    }
  }

  @Test func usesSessionsOnAnotherMac() async throws {
    try await withPairedDaemons { near, far, host in
      let remote = near.on(host.id)
      let session = try await remote.createSession(request("read a; echo got-$a; read b; exit 7"))
      #expect(try await near.sessions().isEmpty)
      #expect(try await far.sessions().map(\.id) == [session.id])
      let everywhere = try await near.sessionsEverywhere()
      #expect(everywhere.map(\.host) == [nil, host])
      #expect(everywhere.map { $0.sessions?.map(\.id) } == [[], [session.id]])

      let first = try await remote.attach(to: session.id, size: .standard)
      try await first.send(Data("one\n".utf8))
      _ = try await read(first, until: "got-one")
      first.detach()

      // The session outlives the connection, and its owner sees the same one.
      let second = try await far.attach(to: session.id, size: .standard)
      _ = try await read(second, until: "got-one")
      let third = try await remote.attach(to: session.id, size: .standard)
      try await third.send(Data("two\n".utf8))
      var last: AttachedSession.Event?
      while let event = try await third.nextEvent() {
        last = event
        if case .exited = event { break }
      }
      #expect(last == .exited(code: 7))
      second.detach()
      third.detach()
    }
  }

  @Test func showsTheSimulatorsOfAnotherMac() async throws {
    let simulators = FakeSimulators([(id: "A", type: "Phone")])
    try await withPairedDaemons(farSimulators: simulators) { near, far, host in
      let holder = SimulatorHolder.process(getpid())
      _ = try await far.takeSimulator(SimulatorRequest(device: nil, holder: holder))
      let overview = try await near.on(host.id).simulators()
      #expect(overview.simulators.map(\.device.id) == ["A"])
      #expect(overview.simulators.map(\.availability) == [.lent(to: holder)])
      #expect(try await near.simulators().simulators.isEmpty)
      // Looking is allowed. Borrowing stays with the Mac's own sessions.
      await #expect(throws: DaemonClientError.self) {
        try await near.on(host.id).releaseSimulator(.device("A"))
      }
    }
  }

  @Test func measuresEveryMac() async throws {
    try await withPairedDaemons { near, far, host in
      let session = try await far.createSession(request("read a"))
      let hosts = try await near.resourcesEverywhere()
      #expect(hosts.map(\.host) == [nil, host])
      #expect(hosts.map { $0.resources?.sessions.map(\.sessionID) } == [[], [session.id]])
    }
  }

  @Test func reportsAFailedUploadWithoutWaitingForAllOfIt() async throws {
    try await withPairedDaemons { near, far, host in
      let bundle = near.paths.root.appending(path: "large")
      try Data(count: 50_000_000).write(to: bundle)
      let invalid = WorkspaceRequest(repository: Repository(name: "a", rootCommit: "../../a"))
      for client in [far, near.on(host.id)] {
        await #expect(throws: DaemonClientError.self) {
          try await client.createWorkspace(invalid, from: bundle)
        }
      }
      // It is turned away before any of it is stored.
      #expect(
        !FileManager.default.fileExists(
          atPath: far.paths.uploads.path(percentEncoded: false)))
      #expect(try await near.on(host.id).workspaces().isEmpty)
    }
  }

  @Test func reportsErrorsFromAnotherMac() async throws {
    try await withPairedDaemons { near, _, host in
      let remote = near.on(host.id)
      await #expect(throws: DaemonClientError.self) { try await remote.stopSession(UUID()) }
      // A paired Mac uses this Mac's sessions, but does not manage who else is paired.
      await #expect(throws: DaemonClientError.self) { try await remote.inviteHost() }
      await #expect(throws: DaemonClientError.self) { try await remote.on(host.id).hosts() }
      await #expect(throws: DaemonClientError.self) { try await near.on("unknown").sessions() }
    }
  }

  @Test func removingAMacDisconnectsIt() async throws {
    try await withPairedDaemons { near, far, host in
      let remote = near.on(host.id)
      let session = try await remote.createSession(request("echo ready; read line"))
      let attached = try await remote.attach(to: session.id, size: .standard)
      _ = try await read(attached, until: "ready")
      let guest = try #require(try await far.hosts().first?.host)
      _ = try await far.removeHost(guest.id)
      while (try? await attached.nextEvent()) != nil {}
      #expect(try await far.sessions().first?.state == .running)
      #expect(try await near.sessionsEverywhere().last?.sessions == nil)
      await #expect(throws: DaemonClientError.self) { try await remote.sessions() }
    }
  }

  @Test func removingAMacEndsWhatThisMacOpenedThere() async throws {
    try await withPairedDaemons { near, far, host in
      let remote = near.on(host.id)
      let session = try await remote.createSession(request("echo ready; read line"))
      let attached = try await remote.attach(to: session.id, size: .standard)
      _ = try await read(attached, until: "ready")
      _ = try await near.removeHost(host.id)
      while (try? await attached.nextEvent()) != nil {}
      #expect(try await far.sessions().first?.state == .running)
      #expect(try await near.pairedHosts().isEmpty)
    }
  }

  @Test func explainsWhenTheOtherMacNoLongerKnowsThisOne() async throws {
    try await withPairedDaemons { near, far, host in
      try await withDaemon { another, _ in
        // Another pairing keeps the far Mac listening.
        let invitation = try await far.inviteHost()
        let address = HostAddress(name: "127.0.0.1", port: invitation.port)
        let other = try #require(try await far.pairedHosts().first)
        _ = try await another.pairHost(.address(address), code: invitation.code)
        _ = try await far.removeHost(other.id)
        await #expect {
          try await near.on(host.id).sessions()
        } throws: {
          "\($0)".contains("pair the two again")
        }
      }
    }
  }

  @Test func rejectsBadRequests() async throws {
    try await withDaemon { client, _ in
      await #expect(throws: DaemonClientError.self) { try await client.stopSession(UUID()) }
      var missing = request("true")
      missing.workingDirectory = "/nonexistent"
      await #expect(throws: DaemonClientError.rejected("/nonexistent is not a directory.")) {
        try await client.createSession(missing)
      }
      let sessions = try await client.sessions()
      #expect(sessions.isEmpty)
    }
  }

  @Test func onlyOneDaemonRunsPerHome() async throws {
    try await withDaemon { client, paths in
      let second = DaemonServer(paths: paths, manager: SessionManager(environment: [:]))
      await #expect(throws: DaemonStartError.self) { try await second.run() }
      let sessions = try await client.sessions()
      #expect(sessions.isEmpty)
    }
  }

  @Test func replacesASocketLeftByACrash() async throws {
    let root = URL(filePath: "/tmp/hanger-test-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let paths = HangerPaths(root: root)
    try Data().write(to: paths.socket)
    let server = DaemonServer(paths: paths, manager: SessionManager(environment: [:]))
    let (ready, continuation) = AsyncStream.makeStream(of: Void.self)
    let task = Task {
      defer { continuation.finish() }
      try await server.run { continuation.yield() }
    }
    for await _ in ready { break }
    #expect(try await DaemonClient(paths: paths).sessions().isEmpty)
    task.cancel()
    _ = await task.result
  }

  @Test func refusesADirectoryOthersCanEnter() async throws {
    let root = URL(filePath: "/tmp/hanger-test-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(
      at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    let server = DaemonServer(
      paths: HangerPaths(root: root), manager: SessionManager(environment: [:]))
    await #expect(throws: DaemonStartError.self) { try await server.run() }
  }
}
