enum GrepLimit {
    static let lineCharacters = 300
    static let fileBytes = 4 * 1024 * 1024
    static let skippedDirectories: Set<String> = ["node_modules"]
}
