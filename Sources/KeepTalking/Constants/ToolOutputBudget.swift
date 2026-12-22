public enum ToolOutputBudget {
    /// For a model whose context window isn't indexed.
    public static let unknownWindowBytes = 8 * 1024
    /// Only keeps a result inside the relay's 1 MiB frame once it is sealed.
    /// The agent that asked fits it to its own window.
    public static let envelopeBytes = 384 * 1024
    public static let contextBytes = 4 * 1024
}
