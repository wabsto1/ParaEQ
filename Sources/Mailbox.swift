import CAtomics

/// Hands the latest value from one thread to another without locks: neither
/// side ever waits, and the reader never sees a half-written value. Used to
/// send settings from the main thread to the IO thread.
///
/// Exactly one thread may post and one may take. `T` must be a trivial type
/// (numbers, structs of numbers, raw pointers), so copying never touches
/// reference counts.
///
/// Three slots: the writer owns one, the reader owns one, and `shared` holds
/// the third, flagged when it has something new. Each side swaps its own slot
/// for the shared one.
final class Mailbox<T> {
    private static var fresh: Int32 { 4 }
    private let slots: UnsafeMutablePointer<T>
    private let shared: UnsafeMutablePointer<Int32>
    private var writing: Int32 = 0
    private var reading: Int32 = 1

    init(_ makeSlot: () -> T) {
        slots = .allocate(capacity: 3)
        for i in 0..<3 { (slots + i).initialize(to: makeSlot()) }
        shared = .allocate(capacity: 1)
        shared.initialize(to: 2)
    }

    deinit {
        slots.deallocate()
        shared.deallocate()
    }

    /// Writer: publish a value, replacing any that was never taken. `fill`
    /// must set the whole slot, which holds an older value. Returns whether it
    /// did replace one.
    @discardableResult
    func post(_ fill: (inout T) -> Void) -> Bool {
        fill(&slots[Int(writing)])
        let old = catomics_exchange(shared, writing | Self.fresh)
        writing = old & 3
        return old & Self.fresh != 0
    }

    /// Reader: the newest value, or nil if there is none since the last call.
    /// A slot's contents stay untouched until the next successful `take`.
    func take() -> T? {
        guard catomics_load(shared) & Self.fresh != 0 else { return nil }
        reading = catomics_exchange(shared, reading) & 3
        return slots[Int(reading)]
    }
}
