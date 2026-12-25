import Foundation

/// A playback, external playback, or picture-in-picture failure.
///
/// Native failures retain their error code. ``message`` provides diagnostic context.
public enum MPVPlayerError: LocalizedError, Equatable, Sendable {

    /// The picture-in-picture operation that failed or timed out.
    public enum PictureInPictureOperation: Equatable, Sendable {

        /// Starting picture in picture.
        case start
        /// Closing picture in picture.
        case stop
        /// Seeking from picture in picture.
        case seek
        /// Restoring the inline playback interface.
        case restoreInterface
    }

    /// The mpv client could not be created.
    case clientCreationFailed
    /// The mpv client is unavailable.
    case clientUnavailable
    /// mpv initialization failed with the supplied context and native error.
    case initializationFailed(context: String, code: Int32, message: String)
    /// Media loading failed with the supplied native error.
    case loadFailed(code: Int32, message: String)
    /// Playback failed with the supplied native error.
    case playbackFailed(code: Int32, message: String)
    /// External playback could not prepare or play the media.
    case externalPlaybackFailed(String)

    /// The configured native renderer cannot present the source.
    case nativeVideoOutputUnavailable(String)

    /// A command, property update, or observation failed without ending playback.
    case commandFailed(context: String, code: Int32, message: String)
    /// The named property is managed by MPVUI and cannot be set directly.
    case reservedProperty(name: String)
    /// Subtitle selection requires a subtitle identifier from the current item.
    case invalidSubtitleTrack(MPVMediaTrackIdentifier)
    /// An external resource could not be loaded. The descriptor identifies the request.
    case externalTrackFailed(MPVExternalTrack, code: Int32, message: String)
    /// The current source cannot accept a seek.
    case seekUnavailable
    /// A native seek command failed without ending playback.
    case seekFailed(code: Int32, message: String)
    /// Playback did not reach the requested seek destination before its deadline.
    case seekTimedOut
    /// mpv lost events. The session refreshes known state or fails if startup cannot be reconstructed.
    case eventQueueOverflow
    /// Picture in picture is unsupported by the platform or video output.
    case pictureInPictureUnsupported
    /// The current video is not ready for picture in picture.
    case pictureInPictureNotReady
    /// The specified picture-in-picture operation failed.
    case pictureInPictureFailed(operation: PictureInPictureOperation, message: String)
    /// The specified picture-in-picture operation timed out.
    case pictureInPictureTimedOut(operation: PictureInPictureOperation)

    /// The player diagnostic used by Foundation's localized error presentation.
    public var errorDescription: String? {
        message
    }

    /// A diagnostic message describing the failure.
    public var message: String {
        let diagnostic = switch self {
        case .clientCreationFailed:
            "Unable to create the mpv client."
        case let .nativeVideoOutputUnavailable(reason):
            "Native video output is unavailable: \(reason)"
        case .clientUnavailable:
            "mpv is not available."
        case let .initializationFailed(context, _, message),
             let .commandFailed(context, _, message):
            "\(context): \(message)"
        case let .loadFailed(_, message):
            "Load media: \(message)"
        case let .playbackFailed(_, message):
            "Playback failed: \(message)"
        case let .externalPlaybackFailed(message):
            "External playback: \(message)"
        case let .reservedProperty(name):
            "The mpv property '\(name)' is managed by MPVUI."
        case .invalidSubtitleTrack:
            "Choose a subtitle track from the currently loaded media."
        case let .externalTrackFailed(track, _, message):
            "Load external \(track.type.rawValue): \(message)"
        case .seekUnavailable:
            "The current media cannot seek."
        case let .seekFailed(_, message):
            "Seek: \(message)"
        case .seekTimedOut:
            "Playback did not reach the requested position before the seek timed out."
        case .eventQueueOverflow:
            "The mpv event queue overflowed. Reload the media if playback failed."
        case .pictureInPictureUnsupported:
            "Picture in Picture requires native sample-buffer output on a supported iOS device, or the macOS PiP host."
        case .pictureInPictureNotReady:
            "Picture in Picture is not ready for the current video."
        case let .pictureInPictureFailed(_, message):
            message
        case .pictureInPictureTimedOut(operation: .start):
            "Picture in Picture did not start before the system transition timed out."
        case .pictureInPictureTimedOut(operation: .stop):
            "Picture in Picture did not finish closing before the system transition timed out."
        case .pictureInPictureTimedOut(operation: .seek):
            "The Picture in Picture seek timed out."
        case .pictureInPictureTimedOut(operation: .restoreInterface):
            "The playback interface did not finish restoring before Picture in Picture closed."
        }

        return MPVDiagnosticPrivacy.redact(diagnostic)
    }
}
