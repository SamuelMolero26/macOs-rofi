import os

/// Discovery the resident server keeps between shows (ADR 0003 §7). An
/// entry stays until its watcher reports a change under the directories it
/// was read from; the next use reads again.
public final class DiscoveryCache: Sendable {
    /// Watches `directories` and calls `changed` on any change below them.
    /// Returns what stops the watch.
    public typealias Watch =
        @Sendable (_ directories: [String], _ changed: @escaping @Sendable () -> Void) ->
        @Sendable () -> Void

    /// A read value. A bare `(any Sendable)?` would let an empty slot cast
    /// to an optional `T` as a cached nil.
    private struct Stored: Sendable {
        let value: any Sendable
    }

    private struct Entry: Sendable {
        let token: Int
        var stored: Stored?
        var stop: (@Sendable () -> Void)?
    }

    private struct State: Sendable {
        var entries: [String: Entry] = [:]
        var nextToken = 0
    }

    private let watch: Watch
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(watch: @escaping Watch) {
        self.watch = watch
    }

    /// The cached value for `key`, else `read()`'s. The watch starts before
    /// the read, so a change during the read is not kept.
    public func value<T: Sendable>(_ key: String, watching directories: [String], read: @Sendable () -> T) -> T {
        let (cached, token, replaced) = state.withLock { state -> (T?, Int, Entry?) in
            if let stored = state.entries[key]?.stored, let value = stored.value as? T { return (value, 0, nil) }
            state.nextToken += 1
            let replaced = state.entries.updateValue(Entry(token: state.nextToken), forKey: key)
            return (nil, state.nextToken, replaced)
        }
        if let cached { return cached }
        replaced?.stop?()
        let stop = watch(directories) { [weak self] in self?.drop(key, token: token) }
        let watching = state.withLock { state in
            guard state.entries[key]?.token == token else { return false }
            state.entries[key]?.stop = stop
            return true
        }
        if !watching { stop() }
        let value = read()
        state.withLock { state in
            if state.entries[key]?.token == token { state.entries[key]?.stored = Stored(value: value) }
        }
        return value
    }

    private func drop(_ key: String, token: Int) {
        let dropped = state.withLock { state -> Entry? in
            guard state.entries[key]?.token == token else { return nil }
            return state.entries.removeValue(forKey: key)
        }
        dropped?.stop?()
    }
}
