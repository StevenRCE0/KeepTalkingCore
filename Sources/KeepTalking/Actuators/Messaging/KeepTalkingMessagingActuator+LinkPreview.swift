import Foundation

extension KeepTalkingMessagingActuator {
    static let linkPreviewBudget: Duration = .seconds(4)

    @KeepTalkingOperation
    private static func outgoingLinkPreviews(
        _ kt: KeepTalkingClientContext,
        for text: String
    ) async -> [KeepTalkingLinkPreview] {
        guard let fetcher = kt.linkPreviewFetcher else { return [] }
        let candidates = KeepTalkingLinkPreview.candidateURLs(in: text)
        guard !candidates.isEmpty else { return [] }

        let fetched = await fetchLinkPreviews(
            candidates.compactMap { URL(string: $0) },
            with: fetcher,
            within: linkPreviewBudget
        )
        let previews = candidates.compactMap { candidate -> KeepTalkingLinkPreview? in
            guard let url = URL(string: candidate), let result = fetched[url] else { return nil }

            return KeepTalkingLinkPreview(
                url: candidate,
                title: result.metadata.title,
                summary: result.metadata.summary,
                siteName: result.metadata.siteName,
                image: result.image
            )
        }
        let fitting = linkPreviews(previews, fittingAlongside: text.utf8.count)
        if !fitting.isEmpty {
            kt.onLog?("[client/link-preview] built \(fitting.count) of \(candidates.count) previews")
        }

        return fitting
    }

    static func linkPreviews(
        _ previews: [KeepTalkingLinkPreview],
        fittingAlongside textByteCount: Int
    ) -> [KeepTalkingLinkPreview] {
        let budget = KeepTalkingMessageLimits.maximumContentBytes - textByteCount - 4 * 1024
        guard budget >= 2 else { return [] }
        var previews = previews
        let encoder = JSONEncoder()
        func encodedSize() -> Int { (try? encoder.encode(previews).count) ?? .max }

        while encodedSize() > budget,
            let largest = previews.indices
                .compactMap({ index in previews[index].image.map { (index, $0.data.count) } })
                .max(by: { $0.1 < $1.1 })?
                .0
        {
            previews[largest].image = nil
        }
        while !previews.isEmpty, encodedSize() > budget {
            previews.removeLast()
        }
        return previews
    }

    static func fetchLinkPreviews(
        _ urls: [URL],
        with fetcher: any KeepTalkingLinkPreviewFetching,
        within budget: Duration
    ) async -> [URL: KeepTalkingFetchedLinkPreview] {
        let uniqueURLs = Set(urls)
        guard !uniqueURLs.isEmpty else { return [:] }
        let (arrivals, continuation) = AsyncStream<(URL, KeepTalkingFetchedLinkPreview?)>.makeStream()
        let fetches = uniqueURLs.map { url in
            Task { continuation.yield((url, await fetcher.preview(for: url))) }
        }
        let deadline = Task {
            try? await Task.sleep(for: budget)
            continuation.finish()
        }

        var results: [URL: KeepTalkingFetchedLinkPreview] = [:]
        var pending = uniqueURLs.count
        for await (url, preview) in arrivals {
            results[url] = preview
            pending -= 1
            if pending == 0 { break }
        }
        continuation.finish()
        deadline.cancel()
        fetches.forEach { $0.cancel() }
        return results
    }
}
