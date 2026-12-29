import CMPV

package enum MPVPlaybackDiagnosticsParser {

    package enum VideoToolboxSessionResult {

        case hardware
        case software
        case unknown
    }

    package static func finite(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite ? $0 : nil }
    }

    package static func nonnegative(_ value: Int64?) -> Int64? {
        value.flatMap { $0 >= 0 ? $0 : nil }
    }

    package static func videoToolboxSession(_ log: MPVLogMessage) -> VideoToolboxSessionResult? {
        guard log.prefix == "ffmpeg/video",
              let payload = MPVNativeDiagnosticParser.payload(log, sentinel: "MPVUI_VIDEOTOOLBOX_SESSION:", allowsDecoder: true)
        else { return nil }

        let fields = payload.split(whereSeparator: \.isWhitespace)

        if fields.contains("hardware=yes") {
            return .hardware
        }

        if fields.contains("hardware=no") {
            return .software
        }

        if fields.contains("hardware=unknown") {
            return .unknown
        }

        return nil
    }

    package static func decoder(
        codec: String?,
        hardwareDecoder: String?,
        interop: String?,
        pixelFormat: String?,
        requested: MPVHardwareDecoding,
        sessionUsesHardware: Bool? = nil,
        codecSupportsHardware: Bool? = nil
    ) -> MPVPlaybackDiagnostics.Decoder {
        var result = MPVPlaybackDiagnostics.Decoder()
        result.codec = codec
        result.selectedDecoder = hardwareDecoder
        result.videoToolboxSessionUsesHardware = hardwareDecoder?.hasPrefix("videotoolbox") == true ? sessionUsesHardware : nil
        result.videoToolboxSupportsCodec = codecSupportsHardware
        result.interop = interop
        result.decodedPixelFormat = pixelFormat

        if let hardwareDecoder, !hardwareDecoder.isEmpty {
            if hardwareDecoder == "no" || sessionUsesHardware == false {
                result.session = .software

                if requested != .disabled {
                    result.fallbackReason = hardwareDecoder == "no"
                        ? """
                        mpv selected software decoding for this item; the codec-level hardware probe does not validate this profile, \
                        bit depth or resolution.
                        """
                        : "VideoToolbox created a software decoding session for this item."
                }
            } else if sessionUsesHardware == true {
                result.session = .hardware(hardwareDecoder)
            }
        }

        return result
    }

    static func nativeStatistics(_ node: mpv_node)
    -> (output: MPVPlaybackDiagnostics.NativeOutputStatistics?, firstEnqueue: Int64?) {
        guard node.format == MPV_FORMAT_NODE_MAP else { return (nil, nil) }

        // Keep only scalar counters. No native pointers escape the property read.
        let output = MPVPlaybackDiagnostics.NativeOutputStatistics(
            enqueuedSamples: nonnegative(node.field("enqueue-count")?.scalar.integerValue),
            inlineOverlaySamples: nonnegative(node.field("inline-osd-count")?.scalar.integerValue),
            hdr10PlusDelivery: node.field("hdr10plus-state")?
                .scalar
                .integerValue
                .flatMap(MPVPlaybackDiagnostics.HDR10PlusDelivery.init(rawValue:)),
            pictureInPicturePresentation: node.field("pip-presentation")?.scalar.integerValue.flatMap(
                MPVPlaybackDiagnostics.PictureInPicturePresentation.init(rawValue:)
            ),
            pixelBufferCopies: nonnegative(node.field("pixel-buffer-copies")?.scalar.integerValue),
            sampleBuildCount: nonnegative(node.field("sample-build-count")?.scalar.integerValue),
            lastSampleBuildNanoseconds: nonnegative(node.field("last-sample-build-ns")?.scalar.integerValue),
            totalSampleBuildNanoseconds: nonnegative(node.field("total-sample-build-ns")?.scalar.integerValue)
        )
        return (output, node.field("first-enqueue-ns")?.scalar.integerValue)
    }

    static func renderPasses(_ node: mpv_node)
    -> (fresh: [MPVPlaybackDiagnostics.RenderPass]?, redraw: [MPVPlaybackDiagnostics.RenderPass]?) {
        // Each pass also carries a history of samples. Keep only the aggregate timings.
        func read(_ passes: mpv_node?) -> [MPVPlaybackDiagnostics.RenderPass]? {
            passes?.borrowedArray?.compactMap { pass in
                guard let name = pass.field("desc")?.borrowedString else { return nil }

                return .init(
                    name: String(cString: name),
                    lastNanoseconds: nonnegative(pass.field("last")?.scalar.integerValue),
                    averageNanoseconds: nonnegative(pass.field("avg")?.scalar.integerValue),
                    peakNanoseconds: nonnegative(pass.field("peak")?.scalar.integerValue)
                )
            }
        }

        return (read(node.field("fresh")), read(node.field("redraw")))
    }
}
