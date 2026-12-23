enum SimctlArguments {
  private static let creating: Set = ["create", "clone"]
  private static let harmless: Set = [
    "help", "list", "runtime", "logverbose", "diagnose", "personalization",
  ]

  static func needsCheck(_ arguments: [String]) -> Bool {
    subcommandIndex(in: arguments).map { !harmless.contains(arguments[$0]) } ?? false
  }

  static func check(
    _ arguments: [String],
    against simulators: SessionSimulators
  ) throws -> [String] {
    guard let index = subcommandIndex(in: arguments) else { return arguments }
    let subcommand = arguments[index]
    if creating.contains(subcommand) { throw ShimRefusal.creating(subcommand) }
    if subcommand == "delete" { throw ShimRefusal.everyDevice }

    var checked = arguments
    let positions = devicePositions(in: arguments, after: index, subcommand: subcommand)
    for position in positions {
      switch arguments[position] {
      case "all": throw ShimRefusal.everyDevice
      case "booted": checked[position] = try simulators.resolve(nil)
      case "host" where subcommand == "pbsync": break
      default: checked[position] = try simulators.resolve(arguments[position])
      }
    }
    return checked
  }

  private static func subcommandIndex(in arguments: [String]) -> Int? {
    var index = 0
    while index < arguments.count {
      switch arguments[index] {
      case "--set", "--profiles": index += 2
      case let argument where argument.hasPrefix("-"): index += 1
      default: return index
      }
    }
    return nil
  }

  private static func devicePositions(
    in arguments: [String],
    after subcommandIndex: Int,
    subcommand: String
  ) -> [Int] {
    var positions: [Int] = []
    var index = subcommandIndex + 1
    while index < arguments.count {
      if arguments[index] == "-a" {
        index += 2
      } else if arguments[index].hasPrefix("-") {
        index += 1
      } else {
        positions.append(index)
        index += 1
      }
    }
    switch subcommand {
    case "shutdown", "erase": return positions
    case "pair", "pbsync": return Array(positions.prefix(2))
    default: return Array(positions.prefix(1))
    }
  }
}
