public import Foundation
import HangerCore
import HangerGit
import Subprocess
import System

public struct CommandRunner: Sendable {
  private static let gate =
    #"read -r hanger_go || exit 1; unset hanger_go; export HANGER_JOB=$$; exec "$0" "$@" </dev/null"#
  private static let signalExitCode: Int32 = 128
  private static let chunkLength = 1024 * 1024

  private let environment: [String: String]
  private let stopGracePeriod: Duration

  public init(
    environment: [String: String] = ProcessInfo.processInfo.environment,
    stopGracePeriod: Duration = .seconds(5)
  ) {
    let inherited = ["CLAUDECODE", "HANGER_SESSION_ID", Job.environmentVariable]
    self.environment = environment.filter { !inherited.contains($0.key) }
    self.stopGracePeriod = stopGracePeriod
  }

  func run(
    _ command: PreparedCommand,
    in directory: String,
    waitForRoom: @escaping @Sendable (Job) async throws -> Void,
    onData: @escaping @Sendable (RunData) async throws -> Void
  ) async throws -> Int32 {
    guard let tool = command.arguments.first else {
      throw SessionError(description: "There is no command to run.")
    }
    let shell = LoginShell(environment: environment)
    var options = PlatformOptions()
    options.createSession = true
    let teardown = [
      TeardownStep.gracefulShutDown(
        toProcessGroup: true, allowedDurationToNextStep: stopGracePeriod)
    ]
    options.teardownSequence = teardown
    let variables = environment.map { (Environment.Key(stringLiteral: $0.key), $0.value) }
    let result = try await Subprocess.run(
      .path(FilePath(shell.path)),
      arguments: Arguments(["-l", "-c", Self.gate] + command.arguments),
      environment: .custom(Dictionary(uniqueKeysWithValues: variables)),
      workingDirectory: FilePath(directory),
      platformOptions: options,
      input: .inputWriter, output: .sequence, error: .sequence
    ) { execution in
      let (isDone, done) = AsyncStream.makeStream(of: Void.self)
      try await withThrowingTaskGroup { group in
        group.addTask {
          try await waitForRoom(
            Job(
              processID: execution.processIdentifier.value,
              tool: URL(filePath: tool).lastPathComponent, directory: directory,
              derivedData: command.derivedData))
          _ = try await execution.standardInputWriter.write("\n")
          try await execution.standardInputWriter.finish()
          async let output: Void = Self.forward(
            execution.standardOutput, as: .standardOutput, to: onData)
          async let error: Void = Self.forward(
            execution.standardError, as: .standardError, to: onData)
          _ = try await (output, error)
          done.finish()
        }
        group.addTask {
          for await _ in isDone {}
          guard Task.isCancelled else { return }
          await execution.teardown(using: teardown)
          try? execution.send(signal: .kill, toProcessGroup: true)
        }
        defer { group.cancelAll() }
        while try await group.next() != nil {}
      }
    }
    return switch result.terminationStatus {
    case .exited(let code): code
    case .signaled(let signal): Self.signalExitCode + signal
    }
  }

  private static func forward(
    _ buffers: SubprocessOutputSequence,
    as kind: RunData.Kind,
    to onData: @Sendable (RunData) async throws -> Void
  ) async throws {
    for try await buffer in buffers {
      try await onData(RunData(kind, Data(buffer: buffer)))
    }
  }

  func sendResultBundle(
    of command: PreparedCommand,
    scratch: URL,
    onData: @Sendable (RunData) async throws -> Void
  ) async throws {
    guard let bundle = command.resultBundle,
      FileManager.default.fileExists(atPath: bundle.path(percentEncoded: false))
    else { return }
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let archive = scratch.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: archive) }
    try await DirectoryArchive.pack(bundle, into: archive)
    let file = try FileHandle(forReadingFrom: archive)
    defer { try? file.close() }
    while let data = try file.read(upToCount: Self.chunkLength), !data.isEmpty {
      try await onData(RunData(.resultBundle, data))
    }
  }
}

struct PreparedCommand: Sendable, Equatable {
  let arguments: [String]
  let resultBundle: URL?
  let derivedData: String?

  init(
    _ command: [String],
    in directory: String,
    output: URL
  ) {
    var arguments = command
    var resultBundle: URL?
    if let index = XcodeBuild.valueIndex(of: "-resultBundlePath", in: arguments) {
      let bundle = output.appending(path: "Result.xcresult", directoryHint: .isDirectory)
      arguments[index] = bundle.directoryPath
      resultBundle = bundle
    }
    if let start = XcodeBuild.argumentsStart(in: arguments),
      XcodeBuild(command: arguments, directory: directory) != nil,
      !arguments.contains("-derivedDataPath"),
      arguments.contains("-scheme") || arguments.contains("-testProductsPath")
    {
      arguments.insert(
        contentsOf: ["-derivedDataPath", output.appending(path: "DerivedData").directoryPath],
        at: start)
    }
    self.arguments = arguments
    self.resultBundle = resultBundle
    derivedData = XcodeBuild(command: arguments, directory: directory)?.derivedData
  }
}
