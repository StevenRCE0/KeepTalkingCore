/// Size bounds on a single message.
public enum KeepTalkingMessageLimits {
    /// Ceiling on a message's content, enforced when the message is created.
    ///
    /// Transport never fragments envelopes, so an envelope over the 1 MiB frame
    /// ceiling (`KeepTalkingIrohSFUFrame.maxPublishLength`) simply cannot be
    /// sent — and, because a sync page carries whole items, cannot be
    /// replicated either. Refusing at creation is what keeps that from becoming
    /// a permanent condition: the alternative is a persisted row that retries
    /// forever in the outbox and stalls its own sync stream.
    ///
    /// Set to half the frame ceiling because the check is on plaintext while
    /// the ceiling applies after JSON framing (escaping inflates text) and
    /// sealing. The headroom also covers the rest of the envelope.
    public static let maximumContentBytes = 512 * 1024
}
