/// Deterministic SplitMix64 generator for the generated-input (property)
/// tests. Same seed always produces the same sequence, so a failure prints
/// the seed in the test name context and reproduces exactly. Modulo bias in
/// `int(in:)` is irrelevant at test scale.
struct SeededRandom: Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func int(in range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }

    mutating func choice<T>(_ elements: [T]) -> T {
        elements[Int(next() % UInt64(elements.count))]
    }

    mutating func chance(_ percent: Int) -> Bool {
        int(in: 0...99) < percent
    }
}
