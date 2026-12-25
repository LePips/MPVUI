import Foundation

/// Filters copied diagnostic text only. Playback still receives the original URL and options.
package enum MPVDiagnosticPrivacy {

    // Media credentials may also live in the path (e.g. an HLS capability URL).
    // Native HTTP traces can instead print just a request target, or a block of
    // headers. Remove the whole block, including continuations and quoted options.
    private static let sensitive = try? NSRegularExpression(
        pattern: [
            #"(?<=://)\S+"#,
            #"\b(?:GET|HEAD|POST|PUT|PATCH|DELETE|OPTIONS|CONNECT)\s+\S+\s+HTTP/"#,
            #"\?\S+"#,
            #"\b(?:Basic|Bearer)\s+\S+"#,
            #"\b(?:http-header-fields|headers|authorization|cookies?(?:-file)?|refer{1,2}er|user-agent|location|x-[\w-]+|api[-_]?key|(?:access[-_]?)?token|password|signature)["']?\s*[:=][\s\S]*"#
        ].joined(separator: "|"),
        options: .caseInsensitive
    )

    package static func redact(_ text: String) -> String {
        guard let sensitive else { return "[redacted]" }

        let range = NSRange(text.startIndex..., in: text)
        guard sensitive.firstMatch(in: text, range: range) != nil else { return text }

        return sensitive.stringByReplacingMatches(in: text, range: range, withTemplate: "[redacted]")
    }
}
