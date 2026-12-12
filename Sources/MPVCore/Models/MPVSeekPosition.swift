/// The timestamp or signed offset supplied to a seek operation.
public enum MPVSeekPosition: Equatable, Sendable {

    /// A timestamp on the source timeline.
    case absolute(Duration)
    /// An offset from the current or pending playback position.
    case relative(Duration)
}
