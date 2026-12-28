import CoreGraphics
import MPVCore

/// The display and color contract shared by every native player surface.
struct MPVRenderSurfaceConfiguration: Sendable {

    // MARK: - Boolean options

    let displaySupportsExtendedDynamicRange: Bool
    let usesExtendedDynamicRange: Bool

    // MARK: - Numeric options

    let outputHeadroom: Double
    let scale: CGFloat

    // MARK: - Display and color

    let colorConfiguration: MPVRenderColorConfiguration?
    let configuredDynamicRange: MPVPresentationStatus.DynamicRange
    let displayCapabilities: MPVDisplayCapabilities
    let drawableSize: CGSize
    let policyFallbackReason: MPVPresentationStatus.FallbackReason?

    init(
        colorConfiguration: MPVRenderColorConfiguration? = nil,
        configuredDynamicRange: MPVPresentationStatus.DynamicRange? = nil,
        displayCapabilities: MPVDisplayCapabilities? = nil,
        displaySupportsExtendedDynamicRange: Bool,
        drawableSize: CGSize,
        outputHeadroom: Double,
        policyFallbackReason: MPVPresentationStatus.FallbackReason? = nil,
        scale: CGFloat,
        usesExtendedDynamicRange: Bool
    ) {
        self.usesExtendedDynamicRange = usesExtendedDynamicRange

        self.displaySupportsExtendedDynamicRange =
            displaySupportsExtendedDynamicRange

        self.drawableSize = drawableSize
        self.scale = scale
        self.outputHeadroom = Self.quantizedOutputHeadroom(outputHeadroom)

        self.displayCapabilities = displayCapabilities ?? MPVDisplayCapabilities(
            hdrSupport: displaySupportsExtendedDynamicRange ? .supported : .unsupported,
            currentEDRHeadroom: outputHeadroom,
            potentialEDRHeadroom: outputHeadroom
        )

        self.configuredDynamicRange = configuredDynamicRange
            ?? (usesExtendedDynamicRange ? .hdr : .sdr)

        self.policyFallbackReason = policyFallbackReason
        self.colorConfiguration = colorConfiguration
    }

    static func drawableSize(for boundsSize: CGSize, scale: CGFloat) -> CGSize {
        CGSize(
            width: max(
                0,
                (boundsSize.width * scale).rounded(.toNearestOrEven)
            ),
            height: max(
                0,
                (boundsSize.height * scale).rounded(.toNearestOrEven)
            )
        )
    }

    private static func quantizedOutputHeadroom(_ outputHeadroom: Double) -> Double {
        guard outputHeadroom.isFinite else { return 1 }

        let clampedHeadroom = max(outputHeadroom, 1)
        let scaledHeadroom = clampedHeadroom * 100
        guard scaledHeadroom.isFinite else { return clampedHeadroom }

        return scaledHeadroom.rounded(.toNearestOrEven) / 100
    }

    private static func matchIgnoringHeadroom(
        _ lhs: MPVRenderColorConfiguration?,
        _ rhs: MPVRenderColorConfiguration?
    ) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }

        return lhs.matchesIgnoringHeadroom(rhs)
    }

    /// Whether the layer's output contract changes, which must happen while the
    /// native renderer is suspended. Brightness alone does not.
    func requiresRendererReconfiguration(
        comparedTo other: MPVRenderSurfaceConfiguration
    ) -> Bool {
        usesExtendedDynamicRange != other.usesExtendedDynamicRange
            || displaySupportsExtendedDynamicRange
            != other.displaySupportsExtendedDynamicRange
            || !displayCapabilities.matchesIgnoringCurrentHeadroom(other.displayCapabilities)
            || configuredDynamicRange != other.configuredDynamicRange
            || policyFallbackReason != other.policyFallbackReason
            || !Self.matchIgnoringHeadroom(colorConfiguration, other.colorConfiguration)
    }

    /// Whether the headroom reported by the display, or used by HDR output, changes.
    func changesBrightness(comparedTo other: MPVRenderSurfaceConfiguration) -> Bool {
        outputHeadroom != other.outputHeadroom
            || displayCapabilities.currentEDRHeadroom != other.displayCapabilities.currentEDRHeadroom
            || colorConfiguration?.outputHeadroom != other.colorConfiguration?.outputHeadroom
    }

    func requiresGeometryCommit(
        comparedTo other: MPVRenderSurfaceConfiguration
    ) -> Bool {
        drawableSize != other.drawableSize
            || abs(scale - other.scale) >= .ulpOfOne
    }
}
