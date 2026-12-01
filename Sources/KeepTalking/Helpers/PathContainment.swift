import Foundation

/// Shared path-containment and symlink-canonicalization helpers.
enum PathContainment {
    /// Returns whether `path` is equal to `root` or strictly nested under `root`.
    static func isWithin(path: String, root: String) -> Bool {
        if path == root {
            return true
        }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix)
    }

    /// Resolves symlinks and standardizes `url` into its canonical file URL.
    static func canonicalURL(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Resolves symlinks on both `candidate` and every root in `roots`, returning
    /// the canonical candidate URL if it falls within at least one root.
    static func resolvedURL(_ candidate: URL, containedIn roots: [URL]) -> URL? {
        let canonicalCandidate = canonicalURL(candidate)
        let candidatePath = canonicalCandidate.path
        for root in roots {
            let rootPath = canonicalURL(root).path
            if isWithin(path: candidatePath, root: rootPath) {
                return canonicalCandidate
            }
        }
        return nil
    }
}
