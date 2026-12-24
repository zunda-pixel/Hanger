enum SimctlArguments {
  private static let creating: Set = ["create", "clone"]
  private static let affectingOthers: Set = ["delete", "pair", "unpair", "pair_activate"]
  private static let harmless: Set = ["help", "list", "diagnose"]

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
    if affectingOthers.contains(subcommand) { throw ShimRefusal.everyDevice }
    if ["runtime", "personalization"].contains(subcommand) {
      let action = arguments[(index + 1)...].first { !$0.hasPrefix("-") } ?? ""
      let removes = ["delete", "unmount", "remove", "revoke"].contains { action.hasPrefix($0) }
      if removes { throw ShimRefusal.everyDevice }
      return arguments
    }

    var checked = arguments
    let positions = devicePositions(in: arguments, after: index, subcommand: subcommand)
    if subcommand == "logverbose", let first = positions.first,
      ["enable", "disable"].contains(arguments[first])
    {
      checked.insert(try simulators.resolve(nil), at: first)
      return checked
    }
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
    case "pbsync": return Array(positions.prefix(2))
    default: return Array(positions.prefix(1))
    }
  }
}
