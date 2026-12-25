/// A complete semantic text subtitle presentation, in presentation order.
///
/// An empty ``regions`` array clears the presentation. Use ``text`` for a flattened string.
public struct TextSubtitleSnapshot: Sendable, Hashable {

    /// The text regions in presentation order.
    public let regions: [TextSubtitleRegion]

    /// Region text joined with newlines in presentation order.
    ///
    /// - Complexity: O(n + m), where n is the number of regions and m is their total text length.
    public var text: String {
        if regions.count == 1 {
            return regions[0].text
        }
        return regions.lazy.map(\.text).joined(separator: "\n")
    }

    /// Whether this snapshot represents a cleared subtitle presentation.
    public var isEmpty: Bool {
        regions.isEmpty
    }

    /// Creates a subtitle snapshot from regions in presentation order.
    public init(regions: [TextSubtitleRegion] = []) {
        self.regions = regions
    }
}
