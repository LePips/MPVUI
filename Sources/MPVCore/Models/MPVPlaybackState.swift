/// The high-level lifecycle state of an mpv player.
public enum MPVPlaybackState: Equatable, Sendable {

    /// No media has been loaded.
    case idle

    /// The player is opening a media source.
    case loading

    /// Media is loaded. The clock may still be held for display matching.
    case ready

    /// Playback is advancing normally.
    case playing

    /// Playback is intentionally paused.
    case paused

    /// Playback is waiting for media data or for the audio output clock to advance.
    case buffering

    /// The player is seeking.
    case seeking

    /// Playback reached the end of the media.
    case ended

    /// Playback was explicitly stopped.
    case stopped

    /// Playback failed and cannot continue without another operation.
    case failed(MPVPlayerError)

    /// Whether playback is advancing.
    public var isPlaying: Bool {
        self == .playing
    }

    /// Whether the state represents a short-lived transition.
    public var isTransient: Bool {
        switch self {
        case .loading, .buffering, .seeking:
            true
        default:
            false
        }
    }

    /// Whether the current playback attempt has finished.
    public var isTerminal: Bool {
        switch self {
        case .ended, .stopped, .failed:
            true
        default:
            false
        }
    }

    /// The associated player error when the state is ``failed(_:)``.
    public var error: MPVPlayerError? {
        guard case let .failed(error) = self else { return nil }

        return error
    }
}
