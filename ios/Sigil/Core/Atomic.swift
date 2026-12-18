import Foundation

final class Atomic<T> {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func update(_ change: (T) -> T) { lock.lock(); value = change(value); lock.unlock() }
}
