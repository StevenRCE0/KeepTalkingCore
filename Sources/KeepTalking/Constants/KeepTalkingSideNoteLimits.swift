/// Bounds on what one note and one context may hold.
///
/// Side notes sync by exchanging the entire set when digests disagree, paged
/// like messages so the set never has to fit one envelope. These bounds keep
/// each note inside a page and keep a context's set, and so the exchange,
/// small; they no longer stand between the set and the transport ceiling.
public enum KeepTalkingSideNoteLimits {
    public static let maximumValueBytes = 4 * 1024

    public static let maximumKeyBytes = 256

    public static let maximumLiveNotes = 32

    public static let maximumTombstones = 96
}
