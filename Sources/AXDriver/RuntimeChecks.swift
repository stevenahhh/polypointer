#if DEBUG
/// Breaks one rule each, for the tests that prove that this target still checks them although debug builds
/// optimise it. Not in release builds.
enum RuntimeChecks {
    static func assertion(_ holds: Bool) { assert(holds) }

    static func precondition(_ holds: Bool) { Swift.precondition(holds) }

    static func sum(_ number: Int, _ other: Int) -> Int { number + other }

    static func element(_ index: Int, of numbers: [Int]) -> Int { numbers[index] }

    /// Changes `value` only in here, because the test target would check a change of its own itself.
    final class Counter {
        private(set) var value = 0

        func change(_ meanwhile: () -> Void) { Self.increase(&value, meanwhile) }

        @inline(never) private static func increase(_ value: inout Int, _ meanwhile: () -> Void) {
            meanwhile()
            value += 1
        }
    }
}
#endif
