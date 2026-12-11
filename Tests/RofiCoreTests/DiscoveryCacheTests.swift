import RofiCore
import Testing

// ADR 0003 §7: the resident server reuses discovery until FSEvents reports a
// change under the directories it was read from. Values are optional, as
// run's `[String]?` is: an empty slot must not read as a cached nil.
@Suite struct DiscoveryCacheTests {
    @Test func reusesAReadUntilItsDirectoriesChange() {
        let watcher = FakeWatcher()
        let cache = DiscoveryCache(watch: watcher.watch)
        let reads = Counter()
        let read = { cache.value("k", watching: ["/a"]) { reads.next() } }

        #expect(read() == 1)
        #expect(read() == 1)
        #expect(watcher.watched == [["/a"]])

        watcher.changes[0]()
        #expect(watcher.cancelled == 1)
        #expect(read() == 2)
        #expect(read() == 2)
    }

    @Test func aChangeDuringTheReadIsNotKept() {
        let watcher = FakeWatcher()
        let cache = DiscoveryCache(watch: watcher.watch)
        let reads = Counter()
        let changeWhileReading = {
            cache.value("k", watching: ["/a"]) {
                watcher.changes.last?()
                return reads.next()
            }
        }

        #expect(changeWhileReading() == 1)
        #expect(cache.value("k", watching: ["/a"]) { reads.next() } == 2)
    }
}

private final class Counter: @unchecked Sendable {
    private var count = 0
    func next() -> Int? {
        count += 1
        return count
    }
}

private final class FakeWatcher: @unchecked Sendable {
    var watched: [[String]] = []
    var changes: [@Sendable () -> Void] = []
    var cancelled = 0

    func watch(_ directories: [String], _ changed: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        watched.append(directories)
        changes.append(changed)
        return { self.cancelled += 1 }
    }
}
