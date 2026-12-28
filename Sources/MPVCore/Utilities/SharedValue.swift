/// Shares one allocation between copies of a large value that rarely changes.
///
/// Copying retains a single reference instead of every string and array in the value.
struct SharedValue<Value: Equatable & Sendable>: Equatable, Sendable {

    private final class Storage: Sendable {

        let value: Value

        init(_ value: Value) {
            self.value = value
        }
    }

    private var storage: Storage

    /// Assigning allocates new storage. Avoid it when nothing changed.
    var value: Value {
        _read { yield storage.value }
        set { storage = Storage(newValue) }
    }

    init(_ value: Value) {
        storage = Storage(value)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.storage === rhs.storage || lhs.storage.value == rhs.storage.value
    }
}
