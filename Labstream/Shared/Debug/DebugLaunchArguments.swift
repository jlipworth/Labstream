#if DEBUG
nonisolated enum DebugLaunchArguments {
    /// The argument immediately following `flag`, or nil if `flag` is absent or last.
    static func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// `value(after:in:)` parsed as an `Int`, or nil.
    static func intValue(after flag: String, in arguments: [String]) -> Int? {
        value(after: flag, in: arguments).flatMap(Int.init)
    }
}
#endif
