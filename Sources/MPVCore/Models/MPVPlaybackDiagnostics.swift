/// Playback observations. Missing observations are `nil`, not zero.
public struct MPVPlaybackDiagnostics: Equatable, Sendable {

    /// Work performed by the Swift engine bridge. Counters are cumulative for
    /// the player's engine lifetime, including loads and renderer replacements.
    /// Subtract two snapshots to measure activity over a playback interval.
    public struct EngineActivity: Equatable, Sendable {

        /// Native wakeup callbacks whose queued work has begun executing.
        public var nativeWakeups: Int64 = 0
        /// Event-drain blocks executed, including drains that find no events.
        public var eventDrainPasses: Int64 = 0
        /// Native events consumed, excluding the no-event polling sentinel.
        public var nativeEvents: Int64 = 0
        /// Updates enqueued for main-actor delivery, not necessarily delivered yet.
        public var publishedUpdates: Int64 = 0
        /// Synchronous libmpv calls to read properties, including batched reads and unavailable values.
        public var propertyReads: Int64 = 0
        /// Complete media-information snapshots constructed.
        public var mediaSnapshots: Int64 = 0
        /// Buffer-status snapshots constructed.
        public var bufferSnapshots: Int64 = 0
        /// Playback-diagnostics snapshots constructed.
        public var diagnosticsSnapshots: Int64 = 0
        /// Property-change events handled for the active playback request, by name.
        public var propertyChangeEvents: [String: Int64] = [:]

        /// Creates counters with no recorded activity.
        public init() {}
    }

    /// Timing observations for one renderer pass.
    public struct RenderPass: Equatable, Sendable {

        /// The renderer's name for this pass.
        public var name: String
        /// The most recent pass duration in nanoseconds.
        public var lastNanoseconds: Int64?
        /// The renderer's rolling average pass duration in nanoseconds.
        public var averageNanoseconds: Int64?
        /// The renderer's peak pass duration in nanoseconds.
        public var peakNanoseconds: Int64?
    }

    /// The selected decoder and available acceleration evidence.
    public struct Decoder: Equatable, Sendable {

        /// The decoder session reported by mpv.
        public enum Session: Equatable, Sendable {

            /// mpv has not reported a decoder session.
            case unknown
            /// mpv reports a software decoder session.
            case software
            /// mpv reports the named hardware decoder session.
            case hardware(String)
        }

        /// The reported video codec, when available.
        public var codec: String?
        /// mpv's chosen decoder API, independent of actual VideoToolbox acceleration.
        public var selectedDecoder: String?
        /// Hardware acceleration reported by VideoToolbox's public session API.
        /// The value is `nil` on unsupported OS versions or builds.
        public var videoToolboxSessionUsesHardware: Bool?
        /// Codec support reported by VideoToolbox. Does not validate profile, bit depth, or resolution.
        public var videoToolboxSupportsCodec: Bool?
        /// Actual mpv decoder selection after opening this item.
        public var session: Session = .unknown
        /// The hardware decoder's renderer interoperability method, when reported.
        public var interop: String?
        /// The decoder's output pixel format, when reported.
        public var decodedPixelFormat: String?
        /// Why the requested decoder path was not used, if known.
        public var fallbackReason: String?

        /// Creates decoder diagnostics with no observed session.
        public init() {}
    }

    /// HDR10+ metadata on the last sample submitted to AVFoundation.
    /// Attachment does not establish how a display processed the sample.
    public enum HDR10PlusDelivery: Int64, Equatable, Sendable {

        /// The frame carried no dynamic metadata.
        case absent = 0
        /// The sample carried dynamic metadata.
        case attached = 1
        /// The source metadata could not be encoded.
        case invalid = 2
        /// Geometry or compositing changed the pixels described by the metadata.
        case pixelsTransformed = 3
        /// The runtime lacks the HDR10+ sample attachment API.
        case unavailable = 4
    }

    /// Presentation of the most recent sample submitted during Picture in Picture.
    /// This reports the output of the compositor, independent of display capabilities.
    public enum PictureInPicturePresentation: Int64, Equatable, Sendable {

        /// Unmodified video with no artwork requested.
        case original = 1
        /// Artwork composed in the original SDR or HDR color space.
        case composited = 2
        /// A PQ base layer without the original dynamic metadata.
        case hdr10BaseLayer = 3
        /// An HLG base layer without the original dynamic metadata.
        case hlgBaseLayer = 4
        /// Dolby Vision reshaped and converted to BT.2020 PQ.
        case convertedHDR = 5
        /// Tone-mapped BT.709 video with artwork.
        case toneMappedSDR = 6
        /// Composition failed for this sample. The original video was submitted.
        case videoOnly = 7
        /// A compatible base layer with newly generated Dolby Vision metadata.
        case regeneratedDolbyVision = 8
    }

    /// Native sample-buffer output counters and build timings.
    public struct NativeOutputStatistics: Equatable, Sendable {

        /// Samples submitted to the video renderer since the last reset.
        public var enqueuedSamples: Int64?
        /// Nonempty subtitle or OSD buffers submitted to the separate inline layer.
        public var inlineOverlaySamples: Int64?
        /// Dynamic metadata delivery on the last submitted video sample.
        public var hdr10PlusDelivery: HDR10PlusDelivery?
        /// The last enqueued PiP presentation, or `nil` for inline or unreported output.
        public var pictureInPicturePresentation: PictureInPicturePresentation?
        /// Pixel-buffer copies for native output uploads, composition, and geometry changes.
        /// Excludes copies within the decoder, Core Image, or GPU, and copies
        /// made by the compositor or for presentation.
        public var pixelBufferCopies: Int64?
        /// The number of native video samples built since the last reset.
        public var sampleBuildCount: Int64?
        /// The most recent native sample build duration in nanoseconds.
        public var lastSampleBuildNanoseconds: Int64?
        /// Total native sample build time in nanoseconds since the last reset.
        public var totalSampleBuildNanoseconds: Int64?
    }

    /// Sampled after diagnostics collection, before publishing this snapshot.
    public var engineActivity = EngineActivity()

    /// The current audio output, channel layouts, and Spatial Audio observations.
    public var audio: MPVAudioStatus = .init()

    /// Interruptions observed since the current source was loaded.
    public package(set) var stalls = MPVPlaybackStalls()

    /// Counters reset when the native video output resets or reconfigures.
    public var nativeOutputStatistics: NativeOutputStatistics?
    /// Frames dropped by the decoder, when reported.
    public var decoderDroppedFrames: Int64?
    /// Frames dropped by the video output, when reported.
    public var outputDroppedFrames: Int64?
    /// mpv's display-sync mistiming counter, not every missed physical refresh.
    public var mistimedFrames: Int64?
    /// Frames delayed by the video output, when reported.
    public var delayedFrames: Int64?
    /// The reported audio/video timing difference in seconds.
    public var audioVideoDriftSeconds: Double?
    /// Accumulated audio/video synchronization correction in seconds.
    public var totalAudioVideoCorrectionSeconds: Double?
    /// The frame rate reported by the media container.
    public var containerFramesPerSecond: Double?
    /// Timestamp-based estimate from filter output, including deinterlacing.
    public var estimatedFilterFramesPerSecond: Double?
    /// Only provided when no active filter changes cadence.
    public var estimatedDecodedFramesPerSecond: Double?
    /// The display's nominal refresh rate in frames per second.
    public var nominalDisplayFramesPerSecond: Double?
    /// The refresh rate estimated by display sync, when the output route supports it.
    public var estimatedDisplayFramesPerSecond: Double?
    /// Pass timings for newly rendered frames, when available.
    public var freshRenderPasses: [RenderPass]?
    /// Pass timings for redrawing an existing frame, when available.
    public var redrawRenderPasses: [RenderPass]?
    /// Monotonic elapsed time from requested load to the first playback-restart event.
    public var startLatencySeconds: Double?
    /// Time from native load submission to the first video sample queued with AVFoundation.
    /// This measures submission, before compositor or display latency.
    public package(set) var firstVideoEnqueueSeconds: Double?
    /// Time from native load submission until mpv's audio clock first advances
    /// between observations. Requires diagnostics during unpaused startup.
    /// This includes event delivery and cannot measure acoustic latency.
    public package(set) var firstAudioClockAdvanceSeconds: Double?
    /// Monotonic elapsed time from seek event to playback-restart, not HDMI-visible latency.
    public var seekLatencySeconds: Double?
    /// The current decoder observations.
    public var decoder: Decoder = .init()
    /// The requested and accepted renderer quality settings.
    public var renderingQuality: MPVRenderingQualityStatus = .init()
    /// The current deinterlacing configuration and observations.
    public var deinterlace: MPVDeinterlaceStatus = .init()
    /// Reported reasons for using fallback playback paths.
    public var fallbackReasons: [String] = []

    /// Creates playback diagnostics with no measurements.
    public init() {}
}
