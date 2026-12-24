public import Foundation
public import HangerCore

public struct SessionShims: Sendable {
  private static let userDirectoryVariable = "HANGER_USER_ZDOTDIR"
  private static let tools = ["xcrun", "xcodebuild"]

  private let root: URL
  private let executable: URL
  private let client: URL
  private let commands: URL
  private let zsh: URL

  public init(
    paths: HangerPaths,
    toolDirectory: URL
  ) {
    root = paths.root
    executable = toolDirectory.appending(path: "hanger-shim")
    client = toolDirectory.appending(path: "hanger")
    commands = paths.root.appending(path: "shims", directoryHint: .isDirectory)
    zsh = paths.root.appending(path: "zsh", directoryHint: .isDirectory)
  }

  func connection(sessionID: String) -> HangerConnection {
    HangerConnection(
      command: client.path(percentEncoded: false),
      environment: [
        HangerPaths.homeVariable: Self.path(of: root), "HANGER_SESSION_ID": sessionID,
      ])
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
    for name in [".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout"] {
      let file = zsh.appending(path: name)
      let contents = Data(Self.startupFile(name).utf8)
      if (try? Data(contentsOf: file)) == contents { continue }
      try contents.write(to: file, options: .atomic)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o400], ofItemAtPath: file.path(percentEncoded: false))
    }
  }

  func environment(from base: [String: String]) -> [String: String] {
    var environment = base
    environment[Self.userDirectoryVariable] =
      base["HANGER_ZDOTDIR"] == nil ? base["ZDOTDIR"] : base[Self.userDirectoryVariable]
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
    let start = """
      __hanger_directory="${HANGER_USER_ZDOTDIR-}"
      __hanger_exports="$__hanger_directory"

      """
    let body = """
      if [[ "${HISTFILE-}" == "$HANGER_ZDOTDIR"/* ]]; then
        HISTFILE="${__hanger_directory:-$HOME}/.zsh_history"
      fi
      unset ZDOTDIR
      if [[ -n "$__hanger_directory" ]]; then
        ZDOTDIR="$__hanger_directory"
      fi
      if [[ -n "$__hanger_exports" ]]; then
        export ZDOTDIR
      fi
      if [[ -f "${ZDOTDIR:-$HOME}/\(name)" ]]; then
        source "${ZDOTDIR:-$HOME}/\(name)"
      fi
      __hanger_directory="${ZDOTDIR-}"
      if [[ "${(t)ZDOTDIR-}" == *export* ]]; then
        __hanger_exports=yes
        export HANGER_USER_ZDOTDIR="$ZDOTDIR"
      else
        __hanger_exports=
        unset HANGER_USER_ZDOTDIR
      fi
      export ZDOTDIR="$HANGER_ZDOTDIR"
      export PATH="$HANGER_SHIMS:${PATH//$HANGER_SHIMS:/}"

      """
    return name == ".zshenv" ? start + body : body
  }
}
