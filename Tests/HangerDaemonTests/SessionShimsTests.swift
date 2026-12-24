import Foundation
import HangerCore
import Subprocess
import System
import Testing

@testable import HangerDaemon

/// Runs the real zsh, including /etc/zprofile, which moves the system directories to the front.
@Suite(.timeLimit(.minutes(1))) struct SessionShimsTests {
  // Common ways for .zshenv, in the home directory, to move the other files elsewhere.
  @Test(arguments: [
    #"export ZDOTDIR="$HOME/config""#, #"export ZDOTDIR="${ZDOTDIR:-$HOME/config}""#,
    #"ZDOTDIR="$HOME/config""#,
  ])
  func shimsComeFirstInEveryShellAndTheUsersSetupStillRuns(zshenv: String) async throws {
    let root = URL(filePath: "/private/tmp/hanger test-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appending(path: "home")
    let config = home.appending(path: "config")
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
    try Data("\(zshenv)\nfrom_env() { print -n found }\n".utf8)
      .write(to: home.appending(path: ".zshenv"))
    try Data("export PATH=\"/opt/mine:$PATH\" FROM_RC=yes\n".utf8)
      .write(to: config.appending(path: ".zshrc"))

    let tools = root.appending(path: "tools")
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
      at: tools.appending(path: "hanger-shim"), withDestinationURL: URL(filePath: "/usr/bin/true"))
    let shims = SessionShims(
      paths: HangerPaths(root: root.appending(path: "a b", directoryHint: .isDirectory)),
      toolDirectory: tools)
    try shims.install()
    try shims.install()
    let environment = shims.environment(from: [
      "HOME": home.path(percentEncoded: false), "PATH": "/usr/bin:/bin", "SHELL": "/bin/zsh",
    ])
    let report = #"print -r -- "$(command -v xcrun)|$FROM_RC|$HISTFILE|${path[(r)/opt/mine]}""#
    let shell = LoginShell(environment: environment)
    let first = AgentCommand(executable: "/bin/zsh", arguments: ["-c", report])
    for arguments in [shell.arguments(for: first), ["-l", "-i", "-c", report]] {
      let output = try await zsh(arguments, environment)
      #expect(output.hasPrefix("\(root.path(percentEncoded: false))/a b/shims/xcrun|yes|"), "\(output)")
      // Only an interactive zsh keeps a history.
      if arguments.last == report, arguments.contains("-i"), arguments.count == 4 {
        #expect(output.contains("/config/.zsh_history|"), "\(output)")
      }
      #expect(output.hasSuffix("|/opt/mine"), "\(output)")
      #expect(!output.contains("a b/zsh"), "\(output)")
    }
    let isExported = zshenv.hasPrefix("export")
    if !isExported {
      #expect(try await zsh(["-c", "zsh -c from_env"], environment) == "found")
    }
    for arguments in [["-c", report], ["-l", "-c", report], ["-c", "zsh -lc '\(report)'"]] {
      let output = try await zsh(arguments, environment)
      #expect(output.contains("a b/shims/xcrun|"), "\(arguments) \(output)")
    }
  }

  private func zsh(
    _ arguments: [String],
    _ environment: [String: String]
  ) async throws -> String {
    let values = Dictionary(
      uniqueKeysWithValues: environment.map { (Environment.Key(stringLiteral: $0.key), $0.value) })
    let result = try await run(
      .path("/bin/zsh"), arguments: Arguments(arguments), environment: .custom(values),
      output: .string(limit: 65536), error: .discarded)
    return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
