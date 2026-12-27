/// Converts the bundled mpv extension's copied node snapshot into public Swift
/// values and resolves WebVTT cue settings into physical viewport placement.
package enum MPVTextSubtitleParser {

    // Validate text before filtering by time, but only resolve placement for visible cues.
    struct Cue {

        private let fields: [String: MPVNodeValue]
        private let text: String

        var timeRange: Range<Duration>? {
            Self.timeRange(start: fields["start"]?.doubleValue, end: fields["end"]?.doubleValue)
        }

        init?(_ value: MPVNodeValue) {
            guard let fields = value.mapValue, let text = fields["text"]?.stringValue, !text.isEmpty else { return nil }

            self.fields = fields
            self.text = text
        }

        // sub-text-cues encodes integer milliseconds as floating-point seconds.
        // Restore exact boundaries before comparing against Swift durations.
        static func timeRange(start: Double?, end: Double?) -> Range<Duration>? {
            guard let start, let end,
                  let lower = Int64(exactly: (start * 1000).rounded()),
                  let upper = Int64(exactly: (end * 1000).rounded()),
                  lower < upper else { return nil }

            return .milliseconds(lower) ..< .milliseconds(upper)
        }

        func region(resolvingWebVTT resolve: (String, String) -> WebVTTPlacement = webVTTPlacement) -> TextSubtitleRegion {
            let placement: TextSubtitlePlacement =
                if fields["format"]?.stringValue == "webvtt" {
                    .webVTT(resolve(fields["settings"]?.stringValue ?? "", text))
                } else {
                    .automatic
                }

            let trackID = fields["track-id"]?.integerValue.flatMap { value in
                Int(exactly: value).flatMap { id in
                    id > 0 ? MPVMediaTrackIdentifier(type: .subtitle, mpvID: id) : nil
                }
            }

            return TextSubtitleRegion(
                text: text,
                placement: placement,
                trackID: trackID,
                role: fields["role"]?.stringValue.flatMap(MPVSubtitleRole.init(rawValue:))
            )
        }
    }

    // A track often repeats the same line and position settings. Keep a bounded
    // set per query, resolving start/end alignment from each cue's own text.
    struct TimelineSettings {

        private var parsed: [String: CueSettings] = [:]

        mutating func region(for cue: Cue) -> TextSubtitleRegion {
            cue.region { raw, text in
                let settings: CueSettings
                if let previous = parsed[raw] {
                    settings = previous
                } else {
                    settings = CueSettings(rawValue: raw)
                    if parsed.count < 32 {
                        parsed[raw] = settings
                    }
                }
                return webVTTPlacement(settings, cueText: text)
            }
        }
    }

    private static let safeAreaInset: Float = 0.04

    /// Integer WebVTT line positions are based on the rendered first-line box,
    /// which does not exist until the client chooses a font. This estimate keeps
    /// their ordering and edge affinity useful without claiming pixel identity.
    private static let estimatedSnapLineStep: Float = 0.05

    package static func snapshot(from node: MPVNodeValue?, reusing previous: TextSubtitleSnapshot = .init()) -> TextSubtitleSnapshot {
        TextSubtitleSnapshot(regions: node?.arrayValue?.compactMap(reusing: previous.regions) { Cue($0)?.region() } ?? [])
    }

    package static func webVTTPlacement(
        from rawSettings: String,
        cueText: String = ""
    ) -> WebVTTPlacement {
        webVTTPlacement(CueSettings(rawValue: rawSettings), cueText: cueText)
    }

    private static func webVTTPlacement(_ settings: CueSettings, cueText: String) -> WebVTTPlacement {
        let writingDirection = settings.writingDirection
        let textAlignment = physicalTextAlignment(for: settings.alignment, cueText: cueText)

        let inlinePosition =
            settings.position?.value
                ?? defaultInlinePosition(for: settings.alignment)

        let inlineAnchor =
            settings.position?.anchor
                ?? defaultPositionAnchor(for: textAlignment)

        let maximumExtent = settings.size.map {
            min($0, availableInlineExtent(at: inlinePosition, anchor: inlineAnchor))
        }

        switch writingDirection {
        case .horizontal:
            let line = horizontalLinePlacement(settings.line)

            return WebVTTPlacement(
                horizontalPosition: inlinePosition,
                verticalPosition: line.position,
                horizontalAnchor: horizontalInlineAnchor(inlineAnchor),
                verticalAnchor: line.anchor,
                maximumWidth: maximumExtent,
                textAlignment: textAlignment,
                writingDirection: writingDirection
            )

        case .verticalGrowingLeft, .verticalGrowingRight:
            let line = verticalLinePlacement(
                settings.line,
                direction: writingDirection
            )

            return WebVTTPlacement(
                horizontalPosition: line.position,
                verticalPosition: inlinePosition,
                horizontalAnchor: line.anchor,
                verticalAnchor: verticalInlineAnchor(inlineAnchor),
                maximumHeight: maximumExtent,
                textAlignment: textAlignment,
                writingDirection: writingDirection
            )
        }
    }
}

private extension MPVTextSubtitleParser {

    enum CueAlignment {

        case start
        case center
        case end
        case left
        case right

        init?(rawValue: Substring) {
            switch rawValue {
            case "start": self = .start
            case "center": self = .center
            case "end": self = .end
            case "left": self = .left
            case "right": self = .right
            default: return nil
            }
        }
    }

    enum PositionAnchor {

        case lineLeft
        case center
        case lineRight

        init?(rawValue: Substring) {
            switch rawValue {
            case "line-left": self = .lineLeft
            case "center": self = .center
            case "line-right": self = .lineRight
            default: return nil
            }
        }
    }

    enum LineAnchor {

        case start
        case center
        case end

        init?(rawValue: Substring) {
            switch rawValue {
            case "start": self = .start
            case "center": self = .center
            case "end": self = .end
            default: return nil
            }
        }
    }

    enum LineSetting {

        case percentage(Float, anchor: LineAnchor)
        case snap(Float)
    }

    enum BaseDirection {

        case leftToRight
        case rightToLeft
    }

    struct PositionSetting {

        let value: Float
        let anchor: PositionAnchor?
    }

    struct CueSettings {

        var writingDirection: WebVTTPlacement.WritingDirection = .horizontal
        var line: LineSetting?
        var position: PositionSetting?
        var size: Float?
        var alignment: CueAlignment = .center

        init(rawValue: String) {
            var remaining = rawValue[...]
            while !remaining.isEmpty {
                let field = remaining.prefix(while: { !$0.isWhitespace })
                remaining = remaining[field.endIndex...].drop(while: { $0.isWhitespace })
                guard let separator = field.firstIndex(of: ":") else { continue }

                let key = field[..<separator]
                let value = field[field.index(after: separator)...]
                guard !value.isEmpty else { continue }

                // Invalid values leave the prior value unchanged. A later
                // valid occurrence replaces an earlier one, matching WebVTT's
                // sequential cue-settings parser.
                switch key {
                case "vertical":
                    switch value {
                    case "rl": writingDirection = .verticalGrowingLeft
                    case "lr": writingDirection = .verticalGrowingRight
                    default: break
                    }

                case "line":
                    if let parsed = parseLine(value) {
                        line = parsed
                    }

                case "position":
                    if let parsed = parsePosition(value) {
                        position = parsed
                    }

                case "size":
                    if let parsed = percentage(value) {
                        size = parsed
                    }

                case "align":
                    if let parsed = CueAlignment(rawValue: value) {
                        alignment = parsed
                    }

                default:
                    break
                }
            }
        }
    }

    struct HorizontalLinePlacement {

        let position: Float
        let anchor: WebVTTPlacement.VerticalAnchor
    }

    struct VerticalLinePlacement {

        let position: Float
        let anchor: WebVTTPlacement.HorizontalAnchor
    }

    static func splitAnchor(_ value: Substring) -> (Substring, Substring?) {
        guard let comma = value.firstIndex(of: ",") else { return (value, nil) }

        return (value[..<comma], value[value.index(after: comma)...])
    }

    static func parsePosition(_ value: Substring) -> PositionSetting? {
        let (number, rawAnchor) = splitAnchor(value)
        guard let position = percentage(number) else { return nil }

        let anchor: PositionAnchor?

        if let rawAnchor {
            guard let parsedAnchor = PositionAnchor(rawValue: rawAnchor) else {
                return nil
            }

            anchor = parsedAnchor
        } else {
            anchor = nil
        }

        return PositionSetting(value: position, anchor: anchor)
    }

    static func parseLine(_ value: Substring) -> LineSetting? {
        let (number, rawAnchor) = splitAnchor(value)
        let anchor: LineAnchor

        if let rawAnchor {
            guard let parsedAnchor = LineAnchor(rawValue: rawAnchor) else {
                return nil
            }

            anchor = parsedAnchor
        } else {
            anchor = .start
        }

        if let position = percentage(number) {
            return .percentage(position, anchor: anchor)
        }

        guard let line = decimal(number, signed: true) else { return nil }

        return .snap(line)
    }

    static func percentage(_ value: Substring) -> Float? {
        guard value.last == "%",
              let result = decimal(value.dropLast(), signed: false),
              (0 ... 100).contains(result)
        else { return nil }

        return result / 100
    }

    // Float also accepts hexadecimal and exponent forms, which are not WebVTT numbers.
    static func decimal(_ value: Substring, signed: Bool) -> Float? {
        let digits = signed && value.first == "-" ? value.dropFirst() : value
        guard digits.first != ".", digits.last != ".",
              digits.utf8.allSatisfy({ (48 ... 57).contains($0) || $0 == UInt8(ascii: ".") }),
              let result = Float(value), result.isFinite
        else { return nil }

        return result
    }

    static func cueBaseDirection(_ text: String) -> BaseDirection {
        for scalar in text.unicodeScalars {
            if scalar.value == 0x200F {
                return .rightToLeft
            }

            if scalar.value == 0x200E {
                return .leftToRight
            }

            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter,
                 .modifierLetter, .otherLetter:
                return isRightToLeftLetter(scalar)
                    ? .rightToLeft
                    : .leftToRight

            default:
                continue
            }
        }

        return .leftToRight
    }

    static func isRightToLeftLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590 ... 0x08FF,
             0xFB1D ... 0xFDFF,
             0xFE70 ... 0xFEFF,
             0x10800 ... 0x10FFF,
             0x1E800 ... 0x1EEFF:
            true
        default:
            false
        }
    }

    static func physicalTextAlignment(
        for alignment: CueAlignment,
        cueText: String
    ) -> WebVTTPlacement.TextAlignment {
        switch alignment {
        case .left: .left
        case .center: .center
        case .right: .right
        case .start:
            cueBaseDirection(cueText) == .leftToRight ? .left : .right
        case .end:
            cueBaseDirection(cueText) == .leftToRight ? .right : .left
        }
    }

    static func defaultInlinePosition(for alignment: CueAlignment) -> Float {
        switch alignment {
        case .left: 0
        case .right: 1
        case .start, .center, .end: 0.5
        }
    }

    static func defaultPositionAnchor(for alignment: WebVTTPlacement.TextAlignment) -> PositionAnchor {
        switch alignment {
        case .left: .lineLeft
        case .center: .center
        case .right: .lineRight
        }
    }

    static func availableInlineExtent(
        at position: Float,
        anchor: PositionAnchor
    ) -> Float {
        switch anchor {
        case .lineLeft:
            max(0, 1 - position)
        case .center:
            max(0, 2 * min(position, 1 - position))
        case .lineRight:
            max(0, position)
        }
    }

    static func horizontalInlineAnchor(
        _ anchor: PositionAnchor
    ) -> WebVTTPlacement.HorizontalAnchor {
        switch anchor {
        case .lineLeft: .left
        case .center: .center
        case .lineRight: .right
        }
    }

    static func verticalInlineAnchor(
        _ anchor: PositionAnchor
    ) -> WebVTTPlacement.VerticalAnchor {
        switch anchor {
        case .lineLeft: .top
        case .center: .center
        case .lineRight: .bottom
        }
    }

    static func horizontalLinePlacement(
        _ setting: LineSetting?
    ) -> HorizontalLinePlacement {
        switch setting {
        case nil:
            return HorizontalLinePlacement(
                position: 1 - safeAreaInset,
                anchor: .bottom
            )

        case let .percentage(position, anchor):
            return HorizontalLinePlacement(
                position: position,
                anchor: verticalLineAnchor(anchor)
            )

        case let .snap(line):
            let roundedLine = (line + 0.5).rounded(.down)

            let position =
                roundedLine < 0
                    ? 1 - safeAreaInset + (roundedLine + 1) * estimatedSnapLineStep
                    : safeAreaInset + roundedLine * estimatedSnapLineStep

            return HorizontalLinePlacement(
                position: position,
                anchor: roundedLine < 0 ? .bottom : .top
            )
        }
    }

    static func verticalLinePlacement(
        _ setting: LineSetting?,
        direction: WebVTTPlacement.WritingDirection
    ) -> VerticalLinePlacement {
        let growsLeft = direction == .verticalGrowingLeft

        switch setting {
        case nil:
            return VerticalLinePlacement(
                position: growsLeft ? 1 - safeAreaInset : safeAreaInset,
                anchor: growsLeft ? .right : .left
            )

        case let .percentage(position, anchor):
            return VerticalLinePlacement(
                position: position,
                anchor: horizontalLineAnchor(anchor, growsLeft: growsLeft)
            )

        case let .snap(line):
            let roundedLine = (line + 0.5).rounded(.down)
            let fromHighEdge = growsLeft ? roundedLine >= 0 : roundedLine < 0
            let distance = roundedLine >= 0 ? roundedLine : -roundedLine - 1

            return VerticalLinePlacement(
                position: fromHighEdge
                    ? 1 - safeAreaInset - distance * estimatedSnapLineStep
                    : safeAreaInset + distance * estimatedSnapLineStep,
                anchor: fromHighEdge ? .right : .left
            )
        }
    }

    static func verticalLineAnchor(
        _ anchor: LineAnchor
    ) -> WebVTTPlacement.VerticalAnchor {
        switch anchor {
        case .start: .top
        case .center: .center
        case .end: .bottom
        }
    }

    static func horizontalLineAnchor(
        _ anchor: LineAnchor,
        growsLeft: Bool
    ) -> WebVTTPlacement.HorizontalAnchor {
        switch anchor {
        case .start: growsLeft ? .right : .left
        case .center: .center
        case .end: growsLeft ? .left : .right
        }
    }
}
