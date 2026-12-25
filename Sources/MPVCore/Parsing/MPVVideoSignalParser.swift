import Foundation

package enum MPVVideoSignalParser {

    private static let masteringKeys = [
        "prim-red-x",
        "prim-red-y",
        "prim-green-x",
        "prim-green-y",
        "prim-blue-x",
        "prim-blue-y",
        "prim-white-x",
        "prim-white-y",
    ]
    private static let sceneKeys = ["scene-max-r", "scene-max-g", "scene-max-b", "scene-avg"]
    private static let whitespace = CharacterSet.whitespacesAndNewlines

    package static func parse(_ node: MPVNodeValue?, track: MPVNodeValue? = nil) -> MPVVideoSignal {
        let values = node?.mapValue ?? [:]
        let track = track?.mapValue ?? [:]
        guard !values.isEmpty || !track.isEmpty else { return .unknown }

        let pixelFormat = string(values["hw-pixelformat"]) ?? string(values["pixelformat"])
        let depth = integer(values["bit-depth"])
        let chroma = string(values["chroma-subsampling"])
        let inferred = depth == nil || chroma == nil ? pixelFormatDescription(pixelFormat) : nil
        let mastering = numericValues(values, keys: masteringKeys)
        let scene = numericValues(values, keys: sceneKeys)

        return MPVVideoSignal(
            primaries: string(values["primaries"]),
            transferFunction: MPVTransferFunction(mpvValue: string(values["gamma"])),
            matrix: string(values["colormatrix"]),
            range: string(values["colorlevels"]),
            bitDepth: depth ?? inferred?.depth,
            chromaSubsampling: chroma ?? inferred?.chroma,
            chromaLocation: string(values["chroma-location"]),
            pixelFormat: pixelFormat,
            minimumLuminance: number(values["min-luma"]),
            maximumLuminance: number(values["max-luma"]),
            maxContentLightLevel: number(values["max-cll"]),
            maxFrameAverageLightLevel: number(values["max-fall"]),
            signalPeak: number(values["sig-peak"]),
            masteringDisplayPrimaries: mastering,
            hdr10PlusMetadata: scene,
            hasHDR10PlusMetadata: values["hdr10-plus"]?.boolValue
                ?? (scene.isEmpty ? nil : true),
            dolbyVisionProfile: integer(values["dolby-vision-profile"])
                ?? integer(track["dolby-vision-profile"]),
            dolbyVisionLevel: integer(values["dolby-vision-level"])
                ?? integer(track["dolby-vision-level"]),
            dolbyVisionBaseLayerCompatibilityID: integer(values["dolby-vision-bl-signal-compatibility-id"])
                ?? integer(track["dolby-vision-bl-signal-compatibility-id"])
        )
    }

    /// `average-bpp` includes chroma packing and is not component depth.
    /// Recognize only unambiguous formats. Hardware handles alone stay unknown.
    package static func pixelFormatDescription(_ format: String?) -> (depth: Int?, chroma: String?) {
        guard let format = format?.lowercased() else { return (nil, nil) }

        switch format {
        case "nv12", "nv21": return (8, "4:2:0")
        case "p010", "p010le", "p010be": return (10, "4:2:0")
        case "p016", "p016le", "p016be": return (16, "4:2:0")
        case "uyvy422", "yuyv422": return (8, "4:2:2")
        case "bgra", "rgba", "argb", "abgr", "bgr0", "rgb0", "rgb24", "bgr24":
            return (8, "4:4:4")
        default: break
        }

        // Read the planar layout and optional depth directly from the format name.
        guard format.hasPrefix("yuv") else { return (nil, nil) }

        var layout = format.dropFirst(3)
        if layout.first == "j" || layout.first == "a" {
            layout = layout.dropFirst()
        }

        let chroma: String
        switch layout.prefix(4) {
        case "420p": chroma = "4:2:0"
        case "422p": chroma = "4:2:2"
        case "444p": chroma = "4:4:4"
        case "440p": chroma = "4:4:0"
        case "411p": chroma = "4:1:1"
        case "410p": chroma = "4:1:0"
        default: return (nil, nil)
        }

        var digits = layout.dropFirst(4)
        if digits.hasSuffix("le") || digits.hasSuffix("be") {
            digits = digits.dropLast(2)
        }
        guard digits.utf8.allSatisfy({ (48 ... 57).contains($0) }) else { return (nil, nil) }

        return (digits.isEmpty ? 8 : Int(digits), chroma)
    }

    private static func string(_ node: MPVNodeValue?) -> String? {
        guard let raw = node?.stringValue, let first = raw.unicodeScalars.first, let last = raw.unicodeScalars.last else { return nil }

        let text = whitespace.contains(first) || whitespace.contains(last) ? raw.trimmingCharacters(in: whitespace) : raw
        switch text.lowercased() {
        case "", "auto", "unknown", "unspecified": return nil
        default: return text
        }
    }

    private static func number(_ node: MPVNodeValue?) -> Double? {
        let value = node?.doubleValue ?? string(node).flatMap(Double.init)
        return value?.positiveOrZero
    }

    private static func integer(_ node: MPVNodeValue?) -> Int? {
        guard let value = number(node),
              value.rounded(.towardZero) == value,
              value < Double(Int.max)
        else {
            return nil
        }

        return Int(value)
    }

    private static func numericValues(_ values: [String: MPVNodeValue], keys: [String]) -> [String: Double] {
        var result: [String: Double] = [:]
        for key in keys {
            guard let value = number(values[key]) else { continue }

            if result.isEmpty {
                result.reserveCapacity(keys.count)
            }
            result[key] = value
        }
        return result
    }
}
