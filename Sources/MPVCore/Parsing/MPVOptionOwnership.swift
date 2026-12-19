import Foundation

/// One ownership table for startup options and deferred property writes.
/// Raw commands may customize mpv without replacing the configured video output.
package enum MPVOptionOwnership {

    // Keep the original tokens for libmpv. Use the same parsed command for
    // validation, track fallback, seek ordering and replay after recreation.
    package struct Command: Sendable {

        private static let prefixes: Set<String> = [
            "no-osd",
            "osd-bar",
            "osd-msg",
            "osd-msg-bar",
            "osd-auto",
            "expand-properties",
            "raw",
            "repeatable",
            "nonrepeatable",
            "nonscalable",
            "async",
            "sync",
        ]

        private static let protectedProperties = rendererProperties.union(["sub-text-intercept", "sub-text-snapshot"])

        let tokens: [String]
        let name: String
        let arguments: ArraySlice<String>
        let property: String?
        let expandsProperties: Bool

        var protectedProperty: String? {
            guard let property else { return nil }

            // libmpv expands property names as well as values. Ownership and
            // timeline ordering require a literal name at submission time.
            if expandsProperties, property.contains("$") {
                return property
            }
            return Self.protectedProperties.contains(normalizedProperty(property)) ? property : nil
        }

        package init(_ tokens: [String]) {
            self.tokens = tokens
            var components = tokens[...]
            var expands = false
            while let first = components.first, Self.prefixes.contains(first) {
                if first == "expand-properties" || first == "raw" {
                    expands = first == "expand-properties"
                }
                components = components.dropFirst()
            }

            expandsProperties = expands
            name = (components.first ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "_", with: "-")
            components = components.dropFirst()
            if name == "cycle-values", components.first == "!reverse" {
                components = components.dropFirst()
            }
            arguments = components
            property = propertyCommands.contains(name) ? components.first : nil
        }
    }

    /// Renderer and surface wiring must remain consistent with the configuration.
    package static let rendererProperties: Set<String> = ["vo", "gpu-api", "gpu-context", "wid", "force-window", "avfoundation-osd-layer"]

    /// Properties already managed
    package static let reservedProperties: Set<String> = [
        "external-surface-size",
        "external-surface-size-live",
        "force-window",
        "avfoundation-presentation",
        "avfoundation-pip-composite-osd",
        "avfoundation-pip-active",
        "avfoundation-osd-layer",
        "avfoundation-osd-display-width",
        "avfoundation-osd-display-height",
        "avfoundation-subtitle-luminance",
        "gpu-api",
        "gpu-context",
        "mute",
        "pause",
        "speed",
        "sub-text-intercept",
        "sub-text-snapshot",
        "target-colorspace-hint",
        "target-peak",
        "target-prim",
        "target-trc",
        "vo",
        "volume",
        "wid",
    ]

    package static let managedOptions = reservedProperties.union(MPVRenderingOptions.reserved).union(
        [
            "avfoundation-native-dovi-profile7",
            "external-surface-update",
            "icc-profile",
            "icc-profile-auto",
            "target-lut",
            "target-lut-type",
            "dither-depth",
            "sdr-adjust-gamma",
            "sdr-reference-luminance",
            "gamma-factor",
            "gamma-auto",
            "target-contrast",
            "target-gamut",
            "treat-srgb-as-power22",
            "hdr-reference-white",
            "icc-intent",
        ]
    )

    static let propertyCommands: Set<String> = ["set", "add", "multiply", "cycle", "cycle-values", "change-list"]
    static let timelineProperties: Set<String> = ["time-pos", "playback-time", "percent-pos", "chapter"]

    package static func normalizedProperty(_ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        for prefix in ["options/", "file-local-options/"] where name.hasPrefix(prefix) {
            return String(name.dropFirst(prefix.count))
        }

        return name
    }

    package static func isManaged(_ rawName: String, deinterlace: MPVDeinterlacePolicy) -> Bool {
        let name = normalizedProperty(rawName)

        if Self.managedOptions.contains(name) {
            return true
        }

        if name == "vf" || name.hasPrefix("vf-") {
            return deinterlace.mode != .disabled
        }

        return isShaderList(name)
    }

    static func isShaderList(_ rawName: String) -> Bool {
        let name = normalizedProperty(rawName)
        return name == "glsl-shaders" || name == "glsl-shader" || name.hasPrefix("glsl-shaders-")
    }
}
