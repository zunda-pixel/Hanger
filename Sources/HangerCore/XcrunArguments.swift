import Foundation

public enum XcrunArguments {
  public static func launchedTool(in arguments: [String]) -> (index: Int, name: String)? {
    var index = 0
    while index < arguments.count {
      let argument = arguments[index]
      guard argument.hasPrefix("-") else {
        return (index, URL(filePath: argument).lastPathComponent)
      }
      switch argument.drop(while: { $0 == "-" }) {
      case "f", "find": return nil
      case "sdk", "toolchain": index += 2
      default: index += 1
      }
    }
    return nil
  }
}
