import CoreGraphics
import MPVCore
import Observation

/// Picture-in-picture controls accessed through ``MPVPlayer/pictureInPicture``.
///
/// iOS requires `.sampleBuffer` output and the native-output Libmpv build.
/// macOS uses private `PIP.framework` APIs. Avoid this presenter in apps that require only public APIs.
/// tvOS and Mac Catalyst are unsupported.
///
/// With the player's video view attached, enable a SwiftUI button when PiP is ready:
///
/// ```swift
/// Button("Start Picture in Picture") {
///     player.pictureInPicture.start()
/// }
/// .disabled(!player.pictureInPicture.isPossible || player.pictureInPicture.isTransitioning)
/// ```
@MainActor
@Observable
public final class MPVPictureInPictureController {

    /// Whether the platform and video output support picture in picture.
    public private(set) var isSupported = false
    /// Whether picture in picture can start for the current video.
    public private(set) var isPossible = false
    /// Whether picture in picture is presenting video.
    public private(set) var isActive = false
    /// Whether picture in picture is starting or stopping.
    public private(set) var isTransitioning = false
    /// Whether the system has suspended picture-in-picture playback.
    public private(set) var isSuspended = false
    /// The current picture-in-picture render size.
    public private(set) var renderSize: CGSize = .zero
    /// Whether the custom video overlay is hosted or accepted for native PiP
    /// composition. A frame can still fall back to video alone if conversion fails.
    public private(set) var isVideoOverlayActive = false
    /// The most recent picture-in-picture failure.
    public private(set) var lastError: MPVPlayerError?

    /// An asynchronous handler that restores the player's inline interface.
    /// Return `true` after restoration succeeds, or `false` if it cannot complete.
    /// By default, restoration succeeds only if the inline view is in a window.
    @ObservationIgnored
    public var userInterfaceRestorationHandler: (@MainActor () async -> Bool)?

    /// Whether iOS can start PiP when leaving the app, if system settings permit it.
    public var allowsAutomaticStartFromInline = false {
        didSet {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            sampleBufferController?.allowsAutomaticStartFromInline = allowsAutomaticStartFromInline && player?
                .isUsingExternalPlayback != true
            #endif
        }
    }

    @ObservationIgnored
    private weak var player: MPVPlayer?
    @ObservationIgnored
    private weak var surface: MPVPlatformVideoPlayer?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    @ObservationIgnored
    private var sampleBufferController: MPVSampleBufferPictureInPictureController?
    @ObservationIgnored
    private var overlayRenderer: MPVVideoOverlayRenderer?
    @ObservationIgnored
    private var overlaySurface: MPVPlatformVideoPlayer?
    @ObservationIgnored
    private var overlayLayoutWidth: CGFloat?
    @ObservationIgnored
    private var overlayDisplayScale: CGFloat = 2
    @ObservationIgnored
    private var isNativeRendering = false
    @ObservationIgnored
    private var overlayMediaInformation: MPVMediaInformation?
    @ObservationIgnored
    private var overlayGeneration: UInt64?
    #elseif os(macOS)
    @ObservationIgnored
    private var macController: MPVMacPictureInPictureController?
    #endif

    init(player: MPVPlayer) {
        self.player = player
        #if os(iOS) && !targetEnvironment(macCatalyst)
        configureSampleBufferController(for: player)
        #elseif os(macOS)
        let controller = MPVMacPictureInPictureController(player: player)
        macController = controller
        isSupported = controller.isSupported
        controller.onStateChange = { [weak self] in self?.updateMacState() }
        controller.onFailure = { [weak self] error in self?.lastError = error }
        controller.userInterfaceRestorationHandler = { [weak self] in await self?.restoreInterface() ?? false }
        #endif
    }

    nonisolated deinit {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        performMainActorCleanup { [sampleBufferController, overlayRenderer, overlaySurface, player] in
            sampleBufferController?.invalidate()
            overlayRenderer?.invalidate()
            if overlayRenderer != nil {
                player?.clearPictureInPictureOverlay()
            }
            overlaySurface?.videoOverlayHost?.isHidden = false
        }
        #elseif os(macOS)
        performMainActorCleanup { [macController] in
            macController?.invalidate()
        }
        #endif
    }

    /// Requests picture in picture. Call after ``isPossible`` becomes `true`.
    /// Failures update ``lastError``.
    public func start() {
        guard player?.isUsingExternalPlayback != true else {
            lastError = .pictureInPictureNotReady
            return
        }
        guard isSupported else {
            lastError = .pictureInPictureUnsupported
            return
        }

        lastError = nil
        #if os(iOS) && !targetEnvironment(macCatalyst)
        sampleBufferController?.start()
        #elseif os(macOS)
        macController?.start()
        #endif
    }

    /// Requests that picture in picture close.
    public func stop() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        sampleBufferController?.stop()
        #elseif os(macOS)
        macController?.stop()
        #endif
    }

    /// Stops active or transitioning picture in picture, or requests a start.
    public func toggle() {
        if isActive || isTransitioning {
            stop()
        } else {
            start()
        }
    }

    /// Clears the last picture-in-picture failure.
    public func clearLastError() {
        lastError = nil
        #if os(iOS) && !targetEnvironment(macCatalyst)
        sampleBufferController?.clearLastError()
        #endif
    }

    /// Retire AVKit/AppKit before the player tears down its native output,
    /// including when an app separately retains this controller.
    func invalidate() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        sampleBufferController?.invalidate()
        setNativeRendering(false)
        #elseif os(macOS)
        macController?.invalidate()
        #endif
        player = nil
        surface = nil
        isSupported = false
        isPossible = false
        isActive = false
        isTransitioning = false
        isSuspended = false
        renderSize = .zero
        isVideoOverlayActive = false
    }

    func attach(to surface: MPVPlatformVideoPlayer) {
        self.surface = surface
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if isNativeRendering, overlaySurface !== surface {
            removeNativeOverlay()
            overlaySurface = surface
            updateNativeOverlay()
        }
        #elseif os(macOS)
        macController?.attach(to: surface)
        #endif
        refreshPlaybackState()
    }

    func detach(from surface: MPVPlatformVideoPlayer) {
        if self.surface === surface {
            self.surface = nil
        }
        #if os(macOS)
        macController?.detach(from: surface)
        #endif
        refreshPlaybackState()
    }

    func refreshPlaybackState() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        sampleBufferController?.allowsAutomaticStartFromInline = allowsAutomaticStartFromInline && player?.isUsingExternalPlayback != true
        sampleBufferController?.refreshPlaybackState()
        refreshNativeOverlayGeometry()
        #elseif os(macOS)
        macController?.synchronizePlaybackState()
        updateMacState()
        #endif
    }

    func overlayDidChange(on surface: MPVPlatformVideoPlayer) {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if isNativeRendering, overlaySurface === surface {
            updateNativeOverlay()
        }
        #elseif os(macOS)
        updateMacState()
        #endif
    }

    private func restoreInterface() async -> Bool {
        if let userInterfaceRestorationHandler {
            return await userInterfaceRestorationHandler()
        }
        #if os(macOS)
        return macController?.hasInlineSource ?? false
        #else
        return surface?.window != nil
        #endif
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private func configureSampleBufferController(for player: MPVPlayer) {
        guard player.videoOutput == .sampleBuffer else { return }

        let controller = MPVSampleBufferPictureInPictureController(
            player: player,
            displayLayer: player.sampleBufferDisplayLayer,
            onStateChange: { [weak self] state in
                guard let self else { return }

                self.isSupported = state.isSupported
                self.isPossible = state.isPossible
                self.isActive = state.isActive
                self.isTransitioning = state.isStarting || state.isStopping
                self.isSuspended = state.isSuspended
                self.lastError = state.lastError
                self.updateRenderSize(state.renderSize)
            },
            userInterfaceRestorationHandler: { [weak self] in await self?.restoreInterface() ?? false },
            onRenderingModeChange: { [weak self] enabled in
                self?.setNativeRendering(enabled)
            }
        )
        controller.allowsAutomaticStartFromInline = allowsAutomaticStartFromInline && player.isUsingExternalPlayback != true
        sampleBufferController = controller
    }

    /// Shared entry point for AVKit's manual/automatic-start and teardown callbacks.
    func setNativeRendering(_ enabled: Bool) {
        guard enabled != isNativeRendering else { return }

        if enabled {
            player?.setNativePictureInPictureComposition(true)
            overlaySurface = surface

            let measuredWidth = surface?.videoOverlayHost?.layoutSize.width ?? 0
            let width = measuredWidth > 0 ? measuredWidth : surface?.bounds.width ?? 0
            overlayLayoutWidth = width.isFinite && width > 0 ? width : nil
            overlayDisplayScale = surface?.window?.screen.scale ?? 2
        }

        isNativeRendering = enabled

        if enabled {
            updateNativeOverlay()
        } else {
            // The surface can own the last player reference. Its release can
            // reenter invalidate() and read overlaySurface during this write.
            let retiredSurface = overlaySurface
            removeNativeOverlay()
            player?.setNativePictureInPictureComposition(false)
            overlaySurface = nil
            overlayLayoutWidth = nil
            withExtendedLifetime(retiredSurface) {}
        }
    }

    func updateRenderSize(_ size: CGSize) {
        renderSize = size
        refreshNativeOverlayGeometry()
    }

    private func updateNativeOverlay() {
        guard isNativeRendering, let overlay = overlaySurface?.videoOverlay else {
            removeNativeOverlay()
            return
        }

        if let overlayRenderer {
            overlayRenderer.updateContent(overlay.content)
        } else {
            overlayRenderer = MPVVideoOverlayRenderer(
                content: overlay.content,
                submit: { [weak player] bitmap in
                    await player?.setPictureInPictureOverlay(bitmap) ?? false
                },
                availabilityChanged: { [weak self] accepted in
                    guard let self else { return }

                    self.isVideoOverlayActive = accepted
                    self.overlaySurface?.videoOverlayHost?.isHidden = accepted
                }
            )
        }

        refreshNativeOverlayGeometry()
    }

    private func refreshNativeOverlayGeometry() {
        guard let overlayRenderer, let player else { return }

        let dimensions = player.mediaInformation.dimensions
        var width = CGFloat(dimensions?.effectiveWidth ?? 16)
        var height = CGFloat(dimensions?.effectiveHeight ?? 9)

        if abs(player.mediaInformation.rotation % 180) == 90 {
            swap(&width, &height)
        }

        guard width > 0, height > 0 else { return }

        // Preserve inline text wrapping, even if the source resizes or leaves
        // its window. PiP pixel dimensions affect resolution, never layout.
        let logicalWidth = overlayLayoutWidth ?? 320

        overlayRenderer.updateSize(
            CGSize(width: logicalWidth, height: logicalWidth * height / width),
            displayScale: overlayDisplayScale,
            rasterSize: renderSize
        )

        if overlayGeneration != player.mediaGeneration || overlayMediaInformation != player.mediaInformation {
            overlayGeneration = player.mediaGeneration
            overlayMediaInformation = player.mediaInformation

            if let content = overlaySurface?.videoOverlay?.content {
                overlayRenderer.updateContent(content)
            }
        }
    }

    private func removeNativeOverlay() {
        if overlayRenderer != nil {
            overlayRenderer?.invalidate()
            overlayRenderer = nil
            player?.clearPictureInPictureOverlay()
        }

        overlaySurface?.videoOverlayHost?.isHidden = false
        overlayMediaInformation = nil
        overlayGeneration = nil
        isVideoOverlayActive = false
    }
    #endif

    #if os(macOS)
    private func updateMacState() {
        guard let macController else { return }

        isSupported = macController.isSupported
        isPossible = macController.isPossible
        isActive = macController.isActive
        isTransitioning = macController.isTransitioning
        renderSize = macController.renderSize
        isVideoOverlayActive = (isActive || isTransitioning) && macController.presentsVideoOverlay
    }
    #endif
}
