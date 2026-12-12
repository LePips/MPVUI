/// The accuracy requested when seeking to a source timestamp.
public enum MPVSeekPrecision: String, CaseIterable, Sendable {

    /// Decodes forward to the requested timestamp.
    case exact
    /// Allows the player to land on a nearby keyframe for faster seeking.
    case keyframes

    package var absoluteFlag: String {
        "absolute+\(rawValue)"
    }

    package var relativeFlag: String {
        "relative+\(rawValue)"
    }
}
