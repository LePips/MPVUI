import Foundation
import SwiftUI
#if os(Android)
import MPVCore
#else
import MPVUI
#endif

@MainActor
struct PlayerInspector: View {

    @Environment(\.dismiss)
    var dismiss

    let model: PlayerModel

    private var player: MPVPlayer {
        model.player
    }

    private var hdr: MPVHDRStatus {
        player.mediaInformation.hdr
    }

    private var diagnostics: MPVPlaybackDiagnostics {
        player.playbackDiagnostics
    }

    private var qualitySettings: [(String, String)] {
        [
            ("Scaling", "scale"),
            ("Chroma Scaling", "cscale"),
            ("Debanding", "deband"),
            ("Dithering", "dither"),
            ("Tone Mapping", "tone-mapping"),
            ("Gamut Mapping", "gamut-mapping-mode")
        ]
    }

    private var outputName: String {
        #if os(Android)
        switch player.videoOutput {
        case .gpu: "OpenGL ES (gpu-next)"
        case .nativeSurface: "Android native surface"
        default: "Unknown"
        }
        #else
        player.videoOutput == .sampleBuffer ? "AVFoundation" : "Metal (gpu-next)"
        #endif
    }

    private var effectivePresetName: String {
        if player.videoOutput == .sampleBuffer {
            return "Managed by AVFoundation"
        }

        guard !diagnostics.renderingQuality.effectiveOptions.isEmpty else { return "Unknown" }

        return readable(diagnostics.renderingQuality.resolvedPreset.rawValue)
    }

    private var colorOwnerName: String {
        switch player.renderColorStatus.conversionOwner {
        case .unknown: "Unknown"
        case .colorSync: "ColorSync · system display profile"
        case .libplaceboCalibratedICC: "Renderer · calibrated ICC"
        case .libplaceboCalibratedLUT: "Renderer · calibrated LUT"
        case .avFoundation: "AVFoundation"
        }
    }

    private var colorPrecisionName: String {
        switch player.renderColorStatus.precision {
        case .unknown: "Unknown"
        case .unorm8: "8-bit normalized"
        case .float16: "16-bit float"
        case .sourceManaged: "Managed by native output"
        }
    }

    private var fieldOrderName: String {
        switch player.configuration.deinterlace.fieldOrder {
        case .automatic: "Automatic"
        case .topFirst: "Top field first"
        case .bottomFirst: "Bottom field first"
        }
    }

    private var decoderSessionName: String {
        switch diagnostics.decoder.session {
        case .unknown: "Unknown"
        case .software: "Software"
        case let .hardware(name): "Hardware API · \(name)"
        }
    }

    private var slowestRenderPasses: [MPVPlaybackDiagnostics.RenderPass] {
        Array((diagnostics.freshRenderPasses ?? [])
            .sorted {
                ($0.averageNanoseconds ?? -1) > ($1.averageNanoseconds ?? -1)
            }
            .prefix(3))
    }

    private var pipPresentation: String? {
        switch diagnostics.nativeOutputStatistics?.pictureInPicturePresentation {
        case .original: "Original video"
        case .composited: "Original color space with overlays"
        case .hdr10BaseLayer: "HDR10 base layer"
        case .hlgBaseLayer: "HLG base layer"
        case .convertedHDR: "Dolby Vision converted to HDR"
        case .toneMappedSDR: "Tone-mapped SDR"
        case .videoOnly: "Video only · overlay unavailable"
        case .regeneratedDolbyVision: "Dolby Vision with regenerated metadata"
        case nil: nil
        }
    }

    private var hdr10PlusDelivery: String {
        switch diagnostics.nativeOutputStatistics?.hdr10PlusDelivery {
        case .attached: "Attached"
        case .absent: "Absent"
        case .invalid: "Invalid"
        case .pixelsTransformed: "Removed after pixel changes"
        case .unavailable: "Unsupported by system"
        case nil: "Unknown"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                sourceSection
                playbackSection
                PlayerEqualizer(player: player)
                decodedMediaSection
                chaptersSection
                bufferSection
                hdrSection
                renderingSection
                dolbyVisionSection
                diagnosticsSection
                tracksSection
                errorSection
            }
            .navigationTitle("Media info")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    #if os(macOS)
                    .keyboardShortcut(.defaultAction)
                    #endif
                    .accessibilityIdentifier("inspectorDoneButton")
                }
            }
        }
        .inspectorSheetPresentation()
        .accessibilityIdentifier("playerInspector")
        .onAppear { player.setDiagnosticsEnabled(true) }
        .onDisappear { player.setDiagnosticsEnabled(false) }
    }

    private var sourceSection: some View {
        Section("Media") {
            InspectorRow("Title", value: model.selectedName)

            if let sourceURL = player.mediaInformation.sourceURL {
                InspectorRow("File", value: sourceURL.lastPathComponent, monospaced: true)

                InspectorRow(
                    "Location",
                    value: sourceURL.isFileURL
                        ? sourceURL.deletingLastPathComponent().path : sourceURL.absoluteString,
                    monospaced: true
                )
            }
        }
    }

    private var playbackSection: some View {
        Section("Playback") {
            InspectorRow("State", value: ExampleDisplayFormat.playbackState(player.state))

            InspectorRow("Position", value: ExampleDisplayFormat.duration(player.position))

            InspectorRow("Duration", value: ExampleDisplayFormat.duration(player.duration))

            InspectorRow("Seekable", value: yesNo(player.isSeekable))

            InspectorRow(
                "Rate",
                value: "\(ExampleDisplayFormat.decimal(player.playbackRate))×"
            )

            InspectorRow(
                "Volume",
                value: "\(ExampleDisplayFormat.decimal(player.volume))%"
            )

            InspectorRow("Muted", value: yesNo(player.isMuted))
        }
    }

    private var bufferSection: some View {
        Section("Buffer") {
            InspectorRow("Buffering", value: yesNo(player.bufferStatus.isBuffering))
            InspectorRow("Waiting for Input", value: yesNo(player.bufferStatus.waitReasons.contains(.cache)))
            InspectorRow("Waiting for Audio", value: yesNo(player.bufferStatus.waitReasons.contains(.audioOutput)))
            InspectorRow("Playback Stalls", value: intervals(diagnostics.stalls.total))
            InspectorRow("Input Stalls", value: intervals(diagnostics.stalls.cache))
            InspectorRow("Audio Stalls", value: intervals(diagnostics.stalls.audioOutput))

            InspectorRow(
                "Resume Progress",
                value: ExampleDisplayFormat.percentage(player.bufferStatus.progress)
            )

            InspectorRow(
                "Ahead",
                value: ExampleDisplayFormat.decimal(
                    player.bufferStatus.bufferedDurationAhead,
                    suffix: "s"
                )
            )

            InspectorRow(
                "Buffered End",
                value: ExampleDisplayFormat.duration(player.bufferStatus.bufferedEnd)
            )

            InspectorRow(
                "Bytes Ahead",
                value: ExampleDisplayFormat.bytes(player.bufferStatus.bytesAhead)
            )

            InspectorRow(
                "Input Rate",
                value: ExampleDisplayFormat.dataRate(player.bufferStatus.inputRate)
            )

            InspectorRow(
                "Seekable Ranges",
                value: "\(player.bufferStatus.seekableRanges.count)"
            )
        }
    }

    private var decodedMediaSection: some View {
        Section("Decoded Media") {
            InspectorRow("Title", value: player.mediaInformation.title ?? model.selectedName)

            InspectorRow("Container", value: player.mediaInformation.container ?? "—")

            InspectorRow(
                "File Size",
                value: ExampleDisplayFormat.bytes(player.mediaInformation.fileSize)
            )

            InspectorRow("Video Codec", value: model.details.videoCodec)

            InspectorRow("Audio Codec", value: model.details.audioCodec)

            InspectorRow(
                "Decoder",
                value: model.details.decoder
            )

            InspectorRow(
                "Video Output",
                value: outputName
            )

            InspectorRow("Dimensions", value: model.details.resolution)

            InspectorRow(
                "Frame Rate",
                value: ExampleDisplayFormat.frameRate(player.mediaInformation.framesPerSecond)
            )

            InspectorRow("Rotation", value: "\(player.mediaInformation.rotation)°")

            InspectorRow("Chapters", value: "\(player.mediaInformation.chapters.count)")
        }
    }

    @ViewBuilder
    private var chaptersSection: some View {
        if !player.mediaInformation.chapters.isEmpty {
            Section("Chapters") {
                ForEach(player.mediaInformation.chapters) { chapter in
                    Button {
                        player.seek(to: chapter.startTime)
                    } label: {
                        InspectorRow(
                            chapter.title ?? "Chapter \(chapter.id + 1)",
                            value: ExampleDisplayFormat.duration(chapter.startTime)
                        )
                    }
                    .disabled(!player.isSeekable)
                }
            }
        }
    }

    private var hdrSection: some View {
        Section {
            InspectorRow("Source Transfer", value: ExampleDisplayFormat.transferFunction(hdr.source.transferFunction))

            InspectorRow("Requested Range", value: hdrPolicyName(player.configuration.hdrPolicy))

            InspectorRow("Configured Range", value: dynamicRangeName(hdr.presentation.configuredDynamicRange))

            InspectorRow("OS Presentation", value: dynamicRangeName(hdr.presentation.actualDynamicRange))

            InspectorDisclosureGroup("Display and color conversion") {
                InspectorRow("HDR Support", value: readable(hdr.displayCapabilities.hdrSupport.rawValue))

                InspectorRow("Wide Gamut", value: yesNo(hdr.displayCapabilities.supportsWideGamut))

                InspectorRow("Current Headroom", value: number(hdr.displayCapabilities.currentEDRHeadroom, suffix: "× SDR white"))

                InspectorRow("Potential Headroom", value: number(hdr.displayCapabilities.potentialEDRHeadroom, suffix: "× SDR white"))

                InspectorRow("Conversion Owner", value: colorOwnerName)

                InspectorRow("Output Precision", value: colorPrecisionName)

                InspectorRow("Target Primaries", value: player.renderColorStatus.targetPrimaries ?? "Unknown")

                InspectorRow("Target Transfer", value: player.renderColorStatus.targetTransfer ?? "Unknown")

                InspectorRow("Display Profile", value: player.renderColorStatus.displayProfileName ?? "Unknown")

                if let url = player.renderColorStatus.calibratedProfileURL ?? player.renderColorStatus.calibratedLUTURL {
                    InspectorRow("Calibration File", value: url.lastPathComponent)
                }

                InspectorRow("Reference White Model", value: number(player.renderColorStatus.referenceWhite, suffix: "nits"))

                InspectorRow("SDR Viewing", value: player.renderColorStatus.sdrViewing.map { readable($0.rawValue) } ?? "Unknown")

                if let fallback = player.renderColorStatus.fallbackReason {
                    InspectorRow("Color Fallback", value: colorFallbackName(fallback))
                }

                if let fallback = hdr.presentation.fallbackReason {
                    InspectorRow("Range Fallback", value: presentationFallbackName(fallback))
                }
            }

            InspectorDisclosureGroup("Signal metadata") {
                InspectorRow("Source", value: signalDescription(hdr.source))

                InspectorRow("After Decode", value: signalDescription(hdr.decoded))

                InspectorRow("After Filters", value: signalDescription(hdr.videoOutputInput))

                InspectorRow("Renderer Output", value: signalDescription(hdr.output))

                InspectorRow("Mastering Minimum", value: number(hdr.minimumLuminance, suffix: "nits"))

                InspectorRow("Mastering Maximum", value: number(hdr.maximumLuminance, suffix: "nits"))

                InspectorRow("MaxCLL", value: number(hdr.maxContentLightLevel, suffix: "nits"))

                InspectorRow("MaxFALL", value: number(hdr.maxFrameAverageLightLevel, suffix: "nits"))

                InspectorRow("HDR10+ Metadata", value: yesNo(hdr.source.hasHDR10PlusMetadata))
            }
        } header: {
            Text("Color & HDR")
        } footer: {
            Text(
                """
                Configured settings describe the rendering pipeline. Screen luminance is not measured; OS presentation remains \
                Unknown when it cannot be established.
                """
            )
        }
    }

    private var renderingSection: some View {
        Section("Rendering") {
            InspectorDisclosureGroup("Quality settings") {
                InspectorRow("Requested Preset", value: readable(player.configuration.renderingQuality.preset.rawValue))

                InspectorRow("Effective Preset", value: effectivePresetName)

                ForEach(qualitySettings, id: \.0) { title, key in
                    InspectorRow(title, value: diagnostics.renderingQuality.effectiveOptions[key] ?? "Unknown / not applied")
                }

                if !diagnostics.renderingQuality.unsupportedFeatures.isEmpty {
                    InspectorRow("Not Applied", value: diagnostics.renderingQuality.unsupportedFeatures.joined(separator: "; "))
                }

                Text("Effective values are accepted renderer settings. Quality changes require recreating the player and reloading media.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            InspectorDisclosureGroup("Deinterlacing") {
                InspectorRow("Requested Mode", value: readable(player.configuration.deinterlace.mode.rawValue))

                InspectorRow("Requested Algorithm", value: readable(player.configuration.deinterlace.algorithm.rawValue))

                InspectorRow("Requested Field Order", value: fieldOrderName)

                InspectorRow("Active", value: yesNo(diagnostics.deinterlace.isActive))

                InspectorRow("Effective Filter", value: diagnostics.deinterlace.effectiveFilter ?? "Unknown / none reported")

                InspectorRow("Software Frames", value: yesNo(diagnostics.deinterlace.requiresSoftwareFrames))

                InspectorRow("Output Interlaced", value: yesNo(diagnostics.deinterlace.isOutputFrameInterlaced))

                InspectorRow("Filter Output Rate", value: frameRate(diagnostics.estimatedFilterFramesPerSecond))

                if let reason = diagnostics.deinterlace.reason {
                    InspectorRow("Details", value: reason)
                }
            }

            InspectorDisclosureGroup("Features for this item") {
                ForEach(MPVVideoFeature.allCases, id: \.self) { feature in
                    InspectorRow(featureName(feature), value: capabilityDescription(player.videoFeatureCapabilities[feature]))
                }

                if let request = player.videoFeatureRequestResult {
                    InspectorRow("Feature Request", value: readable(request.outcome.rawValue))

                    if let reason = request.reason {
                        InspectorRow("Details", value: reason)
                    }
                }

                Text("Inline app overlays do not modify video pixels. PiP availability also depends on the device and current session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var dolbyVisionSection: some View {
        Section("Dolby Vision") {
            InspectorRow(
                "Requested Policy",
                value: player.configuration.dolbyVisionPolicy == .strict ? "Strict" : "Lossy Profile 7 compatibility"
            )

            InspectorRow(
                "Source Profile",
                value: dolbyProfile(
                    player.dolbyVisionStatus.sourceProfile,
                    compatibility: player.dolbyVisionStatus.sourceBaseLayerCompatibilityID
                )
            )

            InspectorRow(
                "Effective Native Profile",
                value: dolbyProfile(
                    player.dolbyVisionStatus.effectiveProfile,
                    compatibility: player.dolbyVisionStatus.effectiveBaseLayerCompatibilityID
                )
            )

            InspectorDisclosureGroup("Validation and conversion") {
                InspectorRow("Native RPU Validation", value: readable(player.dolbyVisionStatus.nativeValidation.rawValue))

                InspectorRow("Conversion", value: readable(player.dolbyVisionStatus.conversion.rawValue))

                InspectorRow("Enhancement Layer", value: readable(player.dolbyVisionStatus.enhancementLayer.rawValue))

                if let reason = player.dolbyVisionStatus.reason {
                    InspectorRow("Details", value: reason)
                }

                Text(
                    """
                    Native validation is decoder evidence, not proof of the TV's output. Compatibility conversion discards the \
                    enhancement layer and does not reproduce full FEL video. Policy changes require a new player and media reload.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    private var diagnosticsSection: some View {
        Section("Playback Diagnostics") {
            InspectorDisclosureGroup("Audio and Spatial Audio") {
                InspectorRow("Audio Output", value: diagnostics.audio.output ?? "Unknown")

                InspectorRow("Native Audio Path", value: diagnostics.audio.nativePath ?? "Unknown")

                InspectorRow("Source Channels", value: diagnostics.audio.sourceChannels ?? "Unknown")

                InspectorRow("Output Channels", value: diagnostics.audio.outputChannels ?? "Unknown")

                InspectorRow("Output Format", value: diagnostics.audio.outputFormat ?? "Unknown")

                InspectorRow("Stereo Spatialization Allowed", value: yesNo(diagnostics.audio.allowsStereoSpatialization))

                InspectorRow("Surround Spatialization Allowed", value: yesNo(diagnostics.audio.allowsMultichannelSpatialization))

                InspectorRow("Route Spatial Audio Enabled", value: yesNo(diagnostics.audio.isSpatialAudioEnabledForRoute))

                Text(
                    """
                    Choose Fixed or Head Tracked in the system AirPods controls. These observations do not confirm Atmos or active \
                    head tracking. Compressed audio's two-channel carrier is not its surround layout; route enablement is unavailable \
                    on macOS.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            InspectorDisclosureGroup("Timing and frame delivery") {
                InspectorRow("Decoder Drops", value: count(diagnostics.decoderDroppedFrames))

                InspectorRow("Output Drops", value: count(diagnostics.outputDroppedFrames))

                InspectorRow("Mistimed Frames", value: count(diagnostics.mistimedFrames))

                InspectorRow("Delayed Frames", value: count(diagnostics.delayedFrames))

                InspectorRow("Audio / Video Drift", value: milliseconds(diagnostics.audioVideoDriftSeconds))

                InspectorRow("Playback Restart", value: milliseconds(diagnostics.startLatencySeconds))

                InspectorRow("First Video Submission", value: milliseconds(diagnostics.firstVideoEnqueueSeconds))

                InspectorRow("First Audio Clock Advance", value: milliseconds(diagnostics.firstAudioClockAdvanceSeconds))

                InspectorRow("Seek Latency", value: milliseconds(diagnostics.seekLatencySeconds))

                InspectorRow("Container Rate", value: frameRate(diagnostics.containerFramesPerSecond))

                InspectorRow("Decoded Rate", value: frameRate(diagnostics.estimatedDecodedFramesPerSecond))

                InspectorRow("Filter Output Rate", value: frameRate(diagnostics.estimatedFilterFramesPerSecond))

                InspectorRow("Nominal Display Rate", value: frameRate(diagnostics.nominalDisplayFramesPerSecond))

                InspectorRow("Estimated Refresh", value: frameRate(diagnostics.estimatedDisplayFramesPerSecond))

                Text(
                    """
                    Start and seek latency end at mpv playback restart. Video submission measures the handoff to AVFoundation. \
                    Display presentation can occur later.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            InspectorDisclosureGroup("Decoder and render work") {
                InspectorRow("Selected Decoder", value: diagnostics.decoder.selectedDecoder ?? "Unknown")

                InspectorRow("Decoder Session", value: decoderSessionName)

                InspectorRow("VideoToolbox Hardware", value: yesNo(diagnostics.decoder.videoToolboxSessionUsesHardware))

                InspectorRow("VideoToolbox Codec Probe", value: yesNo(diagnostics.decoder.videoToolboxSupportsCodec))

                InspectorRow("Pixel Format", value: diagnostics.decoder.decodedPixelFormat ?? "Unknown")

                InspectorRow("Interop", value: diagnostics.decoder.interop ?? "Unknown")

                InspectorRow("Native Buffer Copies", value: count(diagnostics.nativeOutputStatistics?.pixelBufferCopies))

                InspectorRow("Native Samples Built", value: count(diagnostics.nativeOutputStatistics?.sampleBuildCount))
                InspectorRow("Native Samples Submitted", value: count(diagnostics.nativeOutputStatistics?.enqueuedSamples))
                InspectorRow("Inline Overlay Samples", value: count(diagnostics.nativeOutputStatistics?.inlineOverlaySamples))
                InspectorRow("HDR10+ Sample Metadata", value: hdr10PlusDelivery)
                if let pipPresentation {
                    InspectorRow("PiP Presentation", value: pipPresentation)
                }

                InspectorRow(
                    "Last Sample Build",
                    value: milliseconds(diagnostics.nativeOutputStatistics?.lastSampleBuildNanoseconds.map { Double($0) / 1_000_000_000 })
                )

                ForEach(Array(slowestRenderPasses.enumerated()), id: \.offset) { _, pass in
                    InspectorRow("GPU · \(pass.name)", value: milliseconds(pass.averageNanoseconds.map { Double($0) / 1_000_000_000 }))
                }

                if slowestRenderPasses.isEmpty {
                    InspectorRow("GPU Pass Timings", value: "Unknown")
                }

                Text(
                    """
                    Copy counts cover native output work only. The codec probe does not establish support for every profile, bit \
                    depth or resolution.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            if !diagnostics.fallbackReasons.isEmpty {
                InspectorRow("Fallback Details", value: diagnostics.fallbackReasons.joined(separator: "; "))
            }
        }
    }

    private var tracksSection: some View {
        Section("Tracks") {
            let tracks = model.details.tracks
            InspectorTrackRows(title: "Video", tracks: tracks.filter { $0.type == .video })
            InspectorTrackRows(title: "Audio", tracks: tracks.filter { $0.type == .audio })
            InspectorTrackRows(title: "Subtitles", tracks: tracks.filter { $0.type == .subtitle })
        }
    }

    private var errorSection: some View {
        Section("Error") {
            if let error = player.lastError {
                InspectorRow("Description", value: error.message)

                Button("Clear Error") {
                    model.clearPlayerError()
                }
                .accessibilityIdentifier("clearPlayerErrorButton")
            } else {
                InspectorRow("Latest", value: "None")
            }
        }
    }

    private func hdrPolicyName(_ policy: MPVPlayerConfiguration.HDRPolicy) -> String {
        switch policy {
        case .automatic: "Automatic"
        case .always: "HDR when available"
        case .disabled: "SDR"
        case .constrained: "Constrained HDR"
        }
    }

    private func dynamicRangeName(_ range: MPVPresentationStatus.DynamicRange) -> String {
        switch range {
        case .unknown: "Unknown"
        case .automatic: "Chosen by the OS"
        case .sdr: "SDR"
        case .hdr: "HDR"
        case .constrainedHDR: "Constrained HDR"
        }
    }

    private func colorFallbackName(_ fallback: MPVRenderColorStatus.FallbackReason) -> String {
        switch fallback {
        case .calibratedICCRequiresMacOS: "Display calibration requires macOS."
        case .calibratedICCRequiresSDRMetal: "Display calibration requires SDR Metal output."
        case .invalidRGBDisplayProfile: "The RGB display profile is invalid."
        case .invalidCalibrationLUT: "The calibration LUT is invalid."
        case .currentDisplayProfileUnavailable: "The current display profile is unavailable."
        case .nativeManagesPrecision: "Native output manages precision."
        }
    }

    private func presentationFallbackName(_ fallback: MPVPresentationStatus.FallbackReason) -> String {
        switch fallback {
        case .unsupportedPolicy: "The requested range policy is unsupported."
        case .unsupportedSubtitleLuminance: "The native build cannot apply subtitle luminance."
        case .displayDoesNotSupportHDR: "The display route does not support HDR."
        case .insufficientCurrentHeadroom: "Current display headroom is insufficient."
        case let .liveConfigurationFailed(reason): reason
        }
    }

    private func signalDescription(_ signal: MPVVideoSignal) -> String {
        let depth = signal.bitDepth.map { "\($0)-bit" } ?? "Unknown depth"

        return [
            signal.primaries ?? "Unknown primaries",
            ExampleDisplayFormat.transferFunction(signal.transferFunction),
            signal.range ?? "Unknown range",
            depth
        ].joined(separator: " · ")
    }

    private func dolbyProfile(_ profile: Int?, compatibility: Int?) -> String {
        guard let profile else { return "Unknown / not reported" }

        if profile == 8, let compatibility {
            return [1, 4].contains(compatibility) ? "8.\(compatibility)" : "8 · compatibility ID \(compatibility)"
        }

        return String(profile) + (profile == 8 ? " · subtype unknown" : "")
    }

    private func intervals(_ value: MPVPlaybackStalls.Intervals) -> String {
        "\(value.count) · \(ExampleDisplayFormat.decimal(value.duration, suffix: "s"))"
    }

    private func featureName(_ feature: MPVVideoFeature) -> String {
        switch feature {
        case .nativeSubtitles: "Baked Subtitles"
        case .inlineSubtitles: "Inline ASS / Bitmap Subtitles"
        case .bakedOverlays: "Baked Video Overlays"
        case .zoomAndPan: "Zoom / Pan"
        case .inlineOverlays: "Inline App Overlays"
        case .pictureInPictureSubtitles: "PiP Subtitles and Overlays"
        }
    }

    private func capabilityDescription(_ capability: MPVVideoFeatureCapabilities.Capability) -> String {
        switch capability.restriction {
        case .none: readable(capability.availability.rawValue)
        case .awaitingVideoMetadata: "Unknown · awaiting video metadata"
        case .nativeSurfaceCompositionUnavailable: "Unavailable · native surface composition"
        case .nativeDolbyVisionPreservesRPU: "Unavailable · preserving native DV frames"
        case .pictureInPictureRequiresNativeOutput: "Unavailable · PiP requires native output"
        case .pictureInPictureUnavailableOnPlatform: "Unavailable on this platform"
        }
    }

    private func readable(_ raw: String) -> String {
        raw.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }

    private func number(_ value: Double?, suffix: String = "") -> String {
        guard let value, value.isFinite else { return "Unknown" }

        return ExampleDisplayFormat.decimal(value, suffix: suffix)
    }

    private func count(_ value: Int64?) -> String {
        value.map(String.init) ?? "Unknown"
    }

    private func milliseconds(_ seconds: Double?) -> String {
        number(seconds.map { $0 * 1000 }, suffix: "ms")
    }

    private func frameRate(_ rate: Double?) -> String {
        rate == nil ? "Unknown" : ExampleDisplayFormat.frameRate(rate)
    }

    private func yesNo(_ value: Bool?) -> String {
        value.map { $0 ? "Yes" : "No" } ?? "Unknown"
    }

    private func yesNo(_ value: Bool) -> String {
        value ? "Yes" : "No"
    }
}

@MainActor
struct InspectorDisclosureGroup<Content: View>: View {

    let title: String
    let content: Content

    @State
    var isExpanded = false

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        #if os(tvOS) || os(Android)
        // Keep expansion in the Swift view tree. Skip's bridged DisclosureGroup
        // updates its label but does not reevaluate flattened Form children.
        Button {
            isExpanded.toggle()
        } label: {
            HStack {
                Text(title)

                Spacer()

                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
            }
        }
        .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")

        if isExpanded {
            content
        }
        #else
        DisclosureGroup(title, isExpanded: $isExpanded) { content }
        #endif
    }
}

@MainActor
struct InspectorRow: View {

    let title: String
    let value: String
    let monospaced: Bool

    init(_ title: String, value: String, monospaced: Bool = false) {
        self.title = title
        self.value = value
        self.monospaced = monospaced
    }

    var body: some View {
        LabeledContent(title) {
            Text(value)
                .fontDesign(monospaced ? .monospaced : .default)
                .multilineTextAlignment(.trailing)
                .inspectorTextSelectionEnabled()
        }
    }
}

@MainActor
struct InspectorTrackRows: View {

    let title: String
    let tracks: [MPVMediaTrack]

    var body: some View {
        if tracks.isEmpty {
            InspectorRow(title, value: "None")
        } else {
            ForEach(tracks) { track in
                InspectorRow(
                    "\(title) \(track.mpvID)\(track.isSelected ? " · Selected" : "")",
                    value: ExampleDisplayFormat.track(track)
                )
            }
        }
    }
}

fileprivate extension View {

    func inspectorSheetPresentation() -> some View {
        #if os(macOS)
        // The default macOS Form is a non-scrolling columns layout. Grouped
        // rows scroll inside the sheet instead of expanding beyond its bounds.
        formStyle(.grouped)
            .frame(minWidth: 480, minHeight: 420)
            .presentationSizing(.form)
        #else
        self
        #endif
    }

    func inspectorTextSelectionEnabled() -> some View {
        #if os(tvOS) || os(Android)
        self
        #else
        textSelection(.enabled)
        #endif
    }
}
