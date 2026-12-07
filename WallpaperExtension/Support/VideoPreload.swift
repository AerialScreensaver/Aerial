/// Queue-confined next-video storage. Preparation may finish asynchronously.
struct VideoPreload<Value> {
    private var generation: UInt64 = 0
    private var isPreparing = false
    private(set) var value: Value?

    var needsPreparation: Bool { value == nil && !isPreparing }

    mutating func begin() -> UInt64 {
        invalidate()
        isPreparing = true
        return generation
    }

    mutating func invalidate() {
        generation &+= 1
        value = nil
        isPreparing = false
    }

    func isCurrent(_ expected: UInt64) -> Bool { expected == generation }

    @discardableResult
    mutating func complete(_ value: Value, generation expected: UInt64) -> Bool {
        guard isCurrent(expected) else { return false }
        isPreparing = false
        self.value = value
        return true
    }
}
