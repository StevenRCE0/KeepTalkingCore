/// Bounds on what one note and one context may hold.
///
/// Side notes sync by exchanging the entire set when digests disagree, paged
/// like messages so the set never has to fit one envelope. These bounds keep
/// each note inside a page and keep a context's set, and so the exchange,
/// small; they no longer stand between the set and the transport ceiling.
public enum KeepTalkingSideNoteLimits {
    /// Cap on one note's value.
    public static let maximumValueBytes = 4 * 1024

    /// Cap on one note's key.
    public static let maximumKeyBytes = 256

    /// Cap on live (non-archived) notes in a context. Updating an existing note
    /// is always allowed — only creating a new one past the cap is refused.
    public static let maximumLiveNotes = 32

    /// Tombstones retained per context. Beyond this the oldest are deleted
    /// outright.
    ///
    /// Dropping a tombstone gives up the ability to distinguish "deleted" from
    /// "never seen" for that key, so a peer that still holds the live note and
    /// has been partitioned across more than this many archives can resurrect
    /// it. That is the standard tombstone-GC trade, taken knowingly: the
    /// alternative is a set, and a digest exchange, that grows without bound.
    public static let maximumTombstones = 96
}
