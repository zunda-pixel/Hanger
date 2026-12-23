public import Foundation
public import HangerCore

public struct SessionShims: Sendable {
  private static let userDirectoryVariable = "HANGER_USER_ZDOTDIR"
  private static let tools = ["xcrun", "xcodebuild"]

  private let executable: URL
  private let commands: URL
  private let zsh: URL

  public init(
    paths: HangerPaths,
    executable: URL
  ) {
    self.executable = executable
    commands = paths.root.appending(path: "shims", directoryHint: .isDirectory)
    zsh = paths.root.appending(path: "zsh", directoryHint: .isDirectory)
  }

  func install() throws {
    let target = executable.path(percentEncoded: false)
    guard FileManager.default.isExecutableFile(atPath: target) else {
      throw SessionError(description: "There is no hanger-shim at \(target).")
    }
    for directory in [commands, zsh] {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    for tool in Self.tools {
      let link = commands.appending(path: tool).path(percentEncoded: false)
      if (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == target { continue }
      try? FileManager.default.removeItem(atPath: link)
      try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    }
    for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin"] {
      try Data(Self.startupFile(name).utf8).write(to: zsh.appending(path: name), options: .atomic)
    }
  }

  func environment(from base: [String: String]) -> [String: String] {
    var environment = base
    environment[Self.userDirectoryVariable] =
      base[Self.userDirectoryVariable] ?? base["ZDOTDIR"] ?? base["HOME"] ?? NSHomeDirectory()
    environment["ZDOTDIR"] = Self.path(of: zsh)
    environment["HANGER_ZDOTDIR"] = Self.path(of: zsh)
    environment["HANGER_SHIMS"] = Self.path(of: commands)
    return environment
  }

  private static func path(of directory: URL) -> String {
    let path = directory.path(percentEncoded: false)
    return path.hasSuffix("/") ? String(path.dropLast()) : path
  }

  private static func startupFile(_ name: String) -> String {
    """
    if [[ "$HISTFILE" == "$HANGER_ZDOTDIR"/* ]]; then
      HISTFILE="$HANGER_USER_ZDOTDIR/.zsh_history"
    fi
    ZDOTDIR="$HANGER_USER_ZDOTDIR"
    if [[ -f "$ZDOTDIR/\(name)" ]]; then
      source "$ZDOTDIR/\(name)"
    fi
    export HANGER_USER_ZDOTDIR="${ZDOTDIR:-$HOME}"
    export ZDOTDIR="$HANGER_ZDOTDIR"
    export PATH="$HANGER_SHIMS:${PATH//$HANGER_SHIMS:/}"

    """
  }
}
