/// Audio decoding, spatialization, and session settings for a playback session.
///
/// Set ``MPVSessionConfiguration/audio`` before creating the session.
/// Changes require a new session. Apple audio options have no effect on Android.
public struct MPVAudioConfiguration: Equatable, Sendable {

    // MARK: - Types

    /// Ownership of the shared audio session on iOS and tvOS. Has no effect on macOS.
    public enum AudioSession: String, CaseIterable, Sendable {

        /// Activates playback and multichannel support when audio opens. Music and
        /// decoded PCM on Apple TV use long-form audio routing to reach HomePods.
        /// Video uses movie-playback mode.
        /// The host handles interruptions and deactivation.
        case automatic
        /// The host configures, activates, and deactivates `AVAudioSession`.
        /// Use the playback category and enable multichannel content. Use movie-playback mode
        /// for video or the default mode with long-form audio routing for music.
        case hostManaged
    }

    /// The decoding method for AC-3 and E-AC-3 audio.
    public enum DolbyDecoding: String, CaseIterable, Sendable {

        /// Sends AC-3 and E-AC-3 to Apple, preserving any embedded Atmos data.
        /// Detected route or playback failures and incompatible audio processing fall back to PCM.
        /// Silent output with an advancing system clock cannot be detected automatically.
        /// Apple determines whether the active route renders Atmos.
        case automatic
        /// Decodes to PCM in mpv. Surround channels support spatialization, but
        /// this path does not deliver Atmos object metadata.
        case software
    }

    /// Content eligible for Apple's spatializer. System settings still control
    /// Off, Fixed, Head Tracked, and Personalized Spatial Audio.
    public enum Spatialization: String, CaseIterable, Sendable {

        /// Allows mono, stereo, and surround content, including audio-only media.
        case automatic
        /// Allows surround content only.
        case multichannel
        /// Disables Apple's spatializer for this player, for example, for binaural media.
        case disabled

        package var mpvValue: String {
            switch self {
            case .automatic: "all"
            case .multichannel: "multichannel"
            case .disabled: "no"
            }
        }
    }

    /// Audio output reuse between entries in a playlist opened by mpv.
    public enum GaplessPlayback: String, CaseIterable, Sendable {

        /// Reuse the output when the decoded formats are compatible.
        case automatic = "weak"
        /// Keep the first output format, resampling subsequent tracks as needed.
        case enabled = "yes"
        /// Drain and reopen the output between entries.
        case disabled = "no"
    }

    /// Loudness adjustment using gain tags embedded in the source.
    public enum ReplayGain: String, CaseIterable, Sendable {

        /// Preserve the recorded levels.
        case disabled = "no"
        /// Adjust each track independently.
        case track
        /// Preserve relative levels within an album, falling back to track gain.
        case album
    }

    /// Audio-session ownership on iOS and tvOS. Defaults to `.automatic`.
    public let audioSession: AudioSession

    /// The decoding method for AC-3 and E-AC-3. Defaults to `.automatic`.
    public let dolbyDecoding: DolbyDecoding

    /// Source layouts eligible for Apple's spatializer. Defaults to `.automatic`.
    public let spatialization: Spatialization

    /// Measures decoded PCM for ``MPVSession/audioLevel()`` and ``MPVSession/audioBandLevels()``.
    /// Disabled by default. Compressed passthrough remains unchanged.
    public let isLevelMeteringEnabled: Bool

    /// Initial curve, retained until the session receives a live equalizer change.
    public let equalizer: MPVAudioEqualizer

    /// Output reuse for native playlists. Slow loads can still interrupt playback.
    public let gaplessPlayback: GaplessPlayback

    /// Open the following native playlist entry once the current input is fully read.
    public let prefetchesNextPlaylistEntry: Bool

    /// Which embedded loudness adjustment to apply before playback.
    public let replayGain: ReplayGain

    /// Creates the audio settings for a playback session.
    public init(
        audioSession: AudioSession = .automatic,
        dolbyDecoding: DolbyDecoding = .automatic,
        spatialization: Spatialization = .automatic,
        isLevelMeteringEnabled: Bool = false,
        equalizer: MPVAudioEqualizer = .init(),
        gaplessPlayback: GaplessPlayback = .automatic,
        prefetchesNextPlaylistEntry: Bool = false,
        replayGain: ReplayGain = .disabled
    ) {
        self.audioSession = audioSession
        self.dolbyDecoding = dolbyDecoding
        self.spatialization = spatialization
        self.isLevelMeteringEnabled = isLevelMeteringEnabled
        self.equalizer = equalizer
        self.gaplessPlayback = gaplessPlayback
        self.prefetchesNextPlaylistEntry = prefetchesNextPlaylistEntry
        self.replayGain = replayGain
    }
}
