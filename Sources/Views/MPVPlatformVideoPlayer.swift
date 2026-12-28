import AVFoundation
import CoreGraphics
import Foundation
import Metal
import MPVCore
import Observation
import QuartzCore

#if os(macOS) && !targetEnvironment(macCatalyst)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// A native player surface using Metal/MoltenVK or AVFoundation sample buffers.
@MainActor
public final class MPVPlatformVideoPlayer: MPVPlatformView {

    /// The player rendered by this surface.
    public let player: MPVPlayer

    /// Optional current/potential readings for deterministic display tests.
    var wideGamutOverrideForTesting: Bool?
    var edrHeadroomOverrideForTesting: (current: Double, potential: Double)?
    private(set) var videoOverlay: MPVVideoOverlay?
    private(set) var videoOverlayHost: MPVVideoOverlayHostingView?

    /// Test-only timing injection. Set before the surface is attached.
    var resizeCoordinatorTimingOverrideForTesting:
        MPVRenderSurfaceResizeCoordinator.Timing?

    /// Injects a display endpoint without requiring physical HDMI hardware.
    var displayMatchingTargetOverrideForTesting: (any MPVDisplayMatchingTarget)?

    let surfaceToken = UUID()
    private(set) var headroomPollCount = 0
    private var attachedLayerAddress: Int64?
    private var isRetainedForPictureInPicture = false
    private var surfaceConfiguration: MPVRenderSurfaceConfiguration?
    @MPVMainActorResource
    private var headroomObservationTimer: Timer?
    private var displayRefreshTask: Task<Void, Never>?
    @MPVMainActorResource
    private var geometryDisplayLink: CADisplayLink?
    private var geometryTrackingStartedAt: CFTimeInterval = 0
    private var lastUncoordinatedLayoutUptimeNanoseconds: UInt64?

    private lazy var geometryDisplayLinkTarget = MPVGeometryDisplayLinkTarget { [weak self] in
        self?.updateAnimatedPresentationGeometry()
    }

    private let notificationCenter: NotificationCenter

    private lazy var calibratedDisplayProfile = MPVCalibratedDisplayProfile(
        policy: player.configuration.colorManagement.displayProfile
    )

    private lazy var displayMatchingCoordinator: MPVDisplayMatchingCoordinator = {
        let coordinator = MPVDisplayMatchingCoordinator()
        let token = surfaceToken

        coordinator.displayModeSwitchDidChange = { [weak self, weak player] mode in
            player?.setDisplaySwitch(mode, for: token)
            self?.scheduleDisplayRefresh()
        }

        return coordinator
    }()

    private weak var videoOverlayContainer: MPVPlatformView?

    #if os(macOS) && !targetEnvironment(macCatalyst)
    @MPVMainActorResource
    private var notificationObservations: [NSObjectProtocol] = []
    @MPVMainActorResource
    private var windowNotificationObservations: [NSObjectProtocol] = []
    private var isAnimatedGeometryTransition = false

    private static let appKitTransitionStateTimeoutNanoseconds: UInt64 =
        600_000_000

    private var appKitTransitionStateTimeoutTask: Task<Void, Never>?
    private var isAppKitContinuousGeometryChange = false
    /// Simulated backing-scale input for deterministic integration tests.
    var displayScaleOverrideForTesting: CGFloat?
    #elseif canImport(UIKit)
    @MPVMainActorResource
    private var notificationObservations: [NSObjectProtocol] = []
    private var registeredTransitionIdentifier: ObjectIdentifier?
    #if os(iOS)
    /// Simulated display inputs for deterministic host-contract tests.
    var displayEnvironmentOverrideForTesting: (scale: CGFloat, potentialEDRHeadroom: CGFloat)?
    #endif
    #endif

    private lazy var resizeCoordinator = MPVRenderSurfaceResizeCoordinator(
        timing: resizeCoordinatorTimingOverrideForTesting ?? .init(),
        commit: { [weak self] request in
            guard let self,
                  self.attachedLayerAddress == request.layerAddress,
                  self.player.isRenderSurfaceActive(token: self.surfaceToken),
                  MPVMetalLayer.isValidDrawableSize(request.drawableSize),
                  MPVRenderSurfaceResizeCoordinator.layerAddress(
                      of: self.metalLayer
                  ) == request.layerAddress
            else { return false }

            let didResize = await self.player.resizeRenderTargetAndWait(
                token: self.surfaceToken,
                layerAddress: request.layerAddress,
                drawableWidth: Int(request.drawableSize.width),
                drawableHeight: Int(request.drawableSize.height),
                force: request.geometryChangeKind == .final,
                live: request.geometryChangeKind == .continuousInteractive
            )

            guard didResize,
                  self.attachedLayerAddress == request.layerAddress,
                  self.player.isRenderSurfaceActive(token: self.surfaceToken),
                  MPVRenderSurfaceResizeCoordinator.layerAddress(
                      of: self.metalLayer
                  ) == request.layerAddress
            else { return false }

            return true
        },
        emitDiagnostic: { [weak self] snapshot in
            guard let self else { return }

            self.emitSurfaceDiagnostic(self.resizeDiagnosticMessage(snapshot()))
        }
    )

    /// The layer consumed by mpv's Metal/MoltenVK video output.
    public var metalLayer: CAMetalLayer {
        guard let layer = layer as? MPVMetalLayer else {
            preconditionFailure("MPVPlatformVideoPlayer must be backed by MPVMetalLayer")
        }

        return layer
    }

    #if os(macOS) && !targetEnvironment(macCatalyst)
    /// Reports an opaque video surface.
    override public var isOpaque: Bool {
        true
    }

    #elseif canImport(UIKit)
    /// The Metal-backed layer type used by the video surface.
    override public class var layerClass: AnyClass {
        MPVMetalLayer.self
    }
    #endif

    /// Whether this surface owns the player's render target.
    var isActiveRenderingSurface: Bool {
        player.isRenderSurfaceActive(token: surfaceToken)
    }

    /// Last submitted hint, not confirmation of the physical HDMI output mode.
    var displayMatchingContent: MPVDisplayMatchingContent? {
        displayMatchingCoordinator.content
    }

    /// Creates a surface using the existing player's configured video output.
    public init(player: MPVPlayer) {
        self.player = player
        notificationCenter = .default
        super.init(frame: .zero)
        configureBaseLayer()
    }

    /// Unavailable. Use ``init(player:)`` to create the surface.
    @available(*, unavailable, message: "Use init(player:) to inject an MPVPlayer.")
    override public init(frame _: CGRect) {
        fatalError("Use init(player:) to inject an MPVPlayer")
    }

    /// Unavailable. Use ``init(player:)`` to create the surface.
    @available(*, unavailable, message: "Use init(player:) to inject an MPVPlayer.")
    public required init?(coder _: NSCoder) {
        fatalError("Use init(player:) to inject an MPVPlayer")
    }

    /// Isolates the notification boundary so adapter tests do not broadcast
    /// synthetic fullscreen events to AppKit's own private window observers.
    init(player: MPVPlayer, notificationCenter: NotificationCenter) {
        self.player = player
        self.notificationCenter = notificationCenter
        super.init(frame: .zero)
        configureBaseLayer()
    }

    nonisolated deinit {
        displayRefreshTask?.cancel()
        #if os(macOS) && !targetEnvironment(macCatalyst)
        appKitTransitionStateTimeoutTask?.cancel()
        let observations = [_notificationObservations, _windowNotificationObservations]
        #else
        let observations = [_notificationObservations]
        #endif
        performMainActorCleanup { [_geometryDisplayLink, _headroomObservationTimer, notificationCenter, observations] in
            _geometryDisplayLink.wrappedValue?.invalidate()
            _headroomObservationTimer.wrappedValue?.invalidate()
            for observation in observations.flatMap(\.wrappedValue) {
                notificationCenter.removeObserver(observation)
            }
            _geometryDisplayLink.release()
            _headroomObservationTimer.release()
            observations.forEach { $0.release() }
        }
    }

    #if os(macOS) && !targetEnvironment(macCatalyst)
    /// Creates the surface's Metal-backed layer.
    override public func makeBackingLayer() -> CALayer {
        MPVMetalLayer()
    }

    /// Updates rendering and display observations after the surface changes windows.
    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureWindowTransitionObservations()
        platformDidMoveToWindow()
    }

    /// Refreshes rendering for the window's current backing properties.
    override public func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateRenderingConfiguration()
    }

    /// Updates render geometry for the current layout or window transition.
    override public func layout() {
        super.layout()

        let kind: MPVGeometryChangeKind =
            if inLiveResize
                || isAppKitContinuousGeometryChange
            {
                .continuousInteractive
            } else if isAnimatedGeometryTransition {
                .animatedTransition
            } else if NSAnimationContext.current.allowsImplicitAnimation
                || layer?.animation(forKey: "bounds") != nil
                || layer?.animation(forKey: "position") != nil
            {
                .animatedTransition
            } else {
                uncoordinatedLayoutGeometryKind()
            }
        platformDidLayout(kind: kind)
    }

    /// Begins coordinating render geometry during live resizing.
    override public func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        isAppKitContinuousGeometryChange = true
        resizeCoordinator.beginContinuousInteraction()
    }

    /// Commits the final render geometry after live resizing.
    override public func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        isAppKitContinuousGeometryChange = false

        guard let geometry = currentGeometry() else {
            resizeCoordinator.abortContinuousInteraction()
            return
        }

        resizeCoordinator.endContinuousInteraction(
            finalSize: geometry.drawableSize,
            contentsScale: geometry.contentsScale
        )
    }

    #elseif canImport(UIKit)
    /// Updates rendering after the surface changes windows.
    override public func didMoveToWindow() {
        super.didMoveToWindow()
        platformDidMoveToWindow()
    }

    /// Updates render geometry alongside UIKit layout and transitions.
    override public func layoutSubviews() {
        super.layoutSubviews()

        if let transitionCoordinator = activeTransitionCoordinator(),
           transitionCoordinator.isAnimated
        {
            lastUncoordinatedLayoutUptimeNanoseconds = nil
            platformDidLayout(kind: .animatedTransition)
            registerTransitionCompletionIfNeeded(transitionCoordinator)
        } else if UIView.inheritedAnimationDuration > 0 {
            // SwiftUI and container animations do not always expose a view-
            // controller transition coordinator. Retain the current drawable;
            // the coordinator's bounded fallback supplies the exact final.
            lastUncoordinatedLayoutUptimeNanoseconds = nil
            registeredTransitionIdentifier = nil
            platformDidLayout(kind: .animatedTransition)
        } else {
            registeredTransitionIdentifier = nil
            platformDidLayout(kind: uncoordinatedLayoutGeometryKind())
        }
    }

    #endif

    /// Re-evaluates display capability and synchronizes the layer with mpv.
    public func updateRenderingConfiguration() {
        refreshRenderingConfiguration(updateGeometry: true)
    }

    /// Makes this view the player's active rendering surface.
    public func activateRenderingSurface() {
        guard window != nil else { return }

        let wasActive = player.isRenderSurfaceActive(token: surfaceToken)

        player.activateRenderSurface(token: surfaceToken)

        guard player.isRenderSurfaceActive(token: surfaceToken) else {
            // The PiP presenter retains the old render owner, but needs the
            // new inline view as its restoration destination.
            player.pictureInPictureSurfaceDidAttach(self)
            return
        }

        if !wasActive {
            resizeCoordinator.surfaceWasSuperseded()
            attachedLayerAddress = nil
        }

        updateRenderingConfiguration()
        player.pictureInPictureSurfaceDidAttach(self)
    }

    /// Disconnects mpv before this view or its Metal layer is released.
    public func detach() {
        guard !isRetainedForPictureInPicture else { return }

        stopTrackingPresentationGeometry()
        headroomObservationTimer?.invalidate()
        headroomObservationTimer = nil
        displayRefreshTask?.cancel()
        displayRefreshTask = nil
        displayMatchingCoordinator.detach()
        player.pictureInPictureSurfaceDidDetach(self)

        if player.videoOutput == .sampleBuffer,
           player.isRenderSurfaceActive(token: surfaceToken)
        {
            player.sampleBufferDisplayLayer.removeFromSuperlayer()
            player.sampleBufferOSDLayer.removeFromSuperlayer()
        }

        resizeCoordinator.deactivate()

        player.detachRenderTarget(
            token: surfaceToken,
            layerAddress: attachedLayerAddress
        )

        attachedLayerAddress = nil
        surfaceConfiguration = nil
        #if os(macOS) && !targetEnvironment(macCatalyst)
        isAnimatedGeometryTransition = false
        appKitTransitionStateTimeoutTask?.cancel()
        appKitTransitionStateTimeoutTask = nil
        isAppKitContinuousGeometryChange = false
        #elseif canImport(UIKit)
        registeredTransitionIdentifier = nil
        lastUncoordinatedLayoutUptimeNanoseconds = nil
        #endif
    }

    func displayMatchingForPreparation() -> MPVDisplayMatchingCoordinator {
        updateDisplayMatching()
        return displayMatchingCoordinator
    }

    /// Keep the SwiftUI host outside a representable that can be dismantled
    /// while macOS PiP is still visible. Ownership stays with this surface.
    func moveVideoOverlay(to container: MPVPlatformView?) {
        videoOverlayContainer = container
        guard let videoOverlayHost else { return }

        let destination = container ?? self

        videoOverlayHost.removeFromSuperview()
        videoOverlayHost.frame = destination.bounds
        destination.addSubview(videoOverlayHost)
    }

    func setVideoOverlay(_ overlay: MPVVideoOverlay?) {
        videoOverlay = overlay

        if let overlay {
            if let videoOverlayHost {
                videoOverlayHost.setContent(overlay.content)
            } else {
                let host = MPVVideoOverlayHostingView(content: overlay.content)
                let container = videoOverlayContainer ?? self
                host.frame = container.bounds
                #if os(macOS) && !targetEnvironment(macCatalyst)
                host.autoresizingMask = [.width, .height]
                #else
                host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                #endif
                container.addSubview(host)
                videoOverlayHost = host
            }
        } else {
            videoOverlayHost?.removeFromSuperview()
            videoOverlayHost = nil
        }

        player.pictureInPictureOverlayDidChange(self)
    }

    func swiftUISourceWasDismantled() {
        #if os(macOS) && !targetEnvironment(macCatalyst)
        guard isRetainedForPictureInPicture else {
            return
        }

        // SwiftUI retires the source graph after dismantle returns. Refresh the
        // independent PiP host on the next turn so it keeps scheduling updates.
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.isRetainedForPictureInPicture,
                  let host = self.videoOverlayHost
            else {
                return
            }

            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
        #endif
    }

    private func refreshRenderingConfiguration(updateGeometry: Bool) {
        updateHeadroomObservation()
        guard window != nil else { return }

        if player.videoOutput == .sampleBuffer {
            updateSampleBufferSurface()
            return
        }

        handleLayerReplacementIfNeeded()

        guard player.isRenderSurfaceActive(token: surfaceToken) else {
            resizeCoordinator.surfaceWasSuperseded()
            displayMatchingCoordinator.detach()
            return
        }

        var newConfiguration = makeSurfaceConfiguration()

        if !updateGeometry, let previous = surfaceConfiguration {
            // Brightness/metadata polling must not turn an in-flight resize
            // into a discrete geometry request or restart its final boundary.
            newConfiguration = MPVRenderSurfaceConfiguration(
                colorConfiguration: newConfiguration.colorConfiguration,
                configuredDynamicRange: newConfiguration.configuredDynamicRange,
                displayCapabilities: newConfiguration.displayCapabilities,
                displaySupportsExtendedDynamicRange: newConfiguration.displaySupportsExtendedDynamicRange,
                drawableSize: previous.drawableSize,
                outputHeadroom: newConfiguration.outputHeadroom,
                policyFallbackReason: newConfiguration.policyFallbackReason,
                scale: previous.scale,
                usesExtendedDynamicRange: newConfiguration.usesExtendedDynamicRange
            )
        }

        let requiresColorUpdate = surfaceConfiguration.map {
            newConfiguration.requiresRendererReconfiguration(comparedTo: $0)
        } ?? true

        let changesPixelFormat = surfaceConfiguration.map {
            $0.colorConfiguration?.pixelFormat != newConfiguration.colorConfiguration?.pixelFormat
                || $0.usesExtendedDynamicRange != newConfiguration.usesExtendedDynamicRange
        } ?? false

        let requiresGeometryCommit =
            surfaceConfiguration.map {
                newConfiguration.requiresGeometryCommit(comparedTo: $0)
            } ?? true

        if attachedLayerAddress == nil || changesPixelFormat {
            guard currentGeometry() != nil else { return }
        }

        let changesBrightness = surfaceConfiguration.map {
            newConfiguration.changesBrightness(comparedTo: $0)
        } ?? false

        let suspendsRenderer = requiresColorUpdate && attachedLayerAddress != nil

        if suspendsRenderer, let address = attachedLayerAddress {
            guard player.beginRenderColorUpdate(token: surfaceToken, layerAddress: address) else {
                // A loading item has no active VO yet, or an older library
                // lacks the fence. Keep
                // the visible contract intact and retry at the next refresh.
                updateDisplayMatching()
                return
            }
        }

        surfaceConfiguration = newConfiguration

        if attachedLayerAddress == nil {
            guard commitCurrentDrawableSize() else { return }

            attach(using: newConfiguration)
        } else if changesPixelFormat {
            // Retire geometry callbacks for the old swapchain, retaining the
            // layer, decoder, media timebase, and mpv handle.
            #if canImport(UIKit)
            registeredTransitionIdentifier = nil
            lastUncoordinatedLayoutUptimeNanoseconds = nil
            #endif
            resizeCoordinator.rendererConfigurationDidChange()
            guard commitCurrentDrawableSize() else { return }

            attach(using: newConfiguration, update: .finishesColorUpdate)
        } else {
            if requiresColorUpdate {
                configureLayer(for: newConfiguration, preserveCommittedScale: true)
                updateAttachedRenderTarget(using: newConfiguration, update: .finishesColorUpdate)
            } else if changesBrightness {
                configureLayerHeadroom(for: newConfiguration)
                updateAttachedRenderTarget(using: newConfiguration, update: .brightness)
            }

            if requiresGeometryCommit, geometryDisplayLink == nil {
                // Keep the attached layer at its committed scale until the
                // coordinator submits the native resize.
                synchronizeRenderTargetAfterGeometryChange(kind: resizeCoordinator.geometryKindForRefresh)
            }
        }

        updateDisplayMatching()
    }
}

extension MPVPlatformVideoPlayer {

    var resizeDiagnosticSnapshot: MPVRenderSurfaceResizeCoordinator.DiagnosticSnapshot {
        resizeCoordinator.diagnosticSnapshot
    }

    func retainRenderingForPictureInPicture() {
        guard isActiveRenderingSurface else { return }

        isRetainedForPictureInPicture = true
        player.retainRenderSurfaceForPictureInPicture(token: surfaceToken)
    }

    func releaseRenderingFromPictureInPicture() {
        isRetainedForPictureInPicture = false
        player.releaseRenderSurfaceFromPictureInPicture(token: surfaceToken)

        if window == nil {
            detach()
            MPVPlayerSurfaceRegistry.shared.activateMostRecentSurface(for: player)
        } else {
            activateRenderingSurface()
        }
    }

    /// Applies one complete renderer/color contract to the shared Metal layer.
    /// Live changes run only inside the native renderer suspension boundary.
    func configureMetalLayer(
        usesExtendedDynamicRange: Bool,
        scale: CGFloat,
        outputHeadroom: Double,
        colorConfiguration: MPVRenderColorConfiguration? = nil
    ) {
        #if os(tvOS)
        let effectiveHDR: Bool = if #available(tvOS 26.0, *) {
            usesExtendedDynamicRange
        } else {
            false
        }
        #else
        let effectiveHDR = usesExtendedDynamicRange
        #endif
        applyWithoutImplicitAnimations {
            metalLayer.contentsScale = max(scale, 1)

            let space = colorConfiguration?.layerColorSpace ?? CGColorSpace(
                name: effectiveHDR ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB
            )!

            let format = colorConfiguration?.pixelFormat ?? (effectiveHDR ? .rgba16Float : .bgra8Unorm)
            (metalLayer as? MPVMetalLayer)?.configureHostColorSpace(space, pixelFormat: format)
            #if os(macOS)
            metalLayer.edrMetadata = nil
            metalLayer.wantsExtendedDynamicRangeContent = effectiveHDR
            #elseif os(iOS)
            metalLayer.edrMetadata = nil
            (metalLayer as? MPVMetalLayer)?.configureExtendedDynamicRangeContent(effectiveHDR)
            #endif
            if #available(macOS 26.0, iOS 26.0, tvOS 26.0, *) {
                metalLayer.preferredDynamicRange = effectiveHDR
                    ? (player.configuration.hdrPolicy == .constrained ? .constrainedHigh : .high)
                    : .standard

                metalLayer.contentsHeadroom = CGFloat(effectiveHDR ? max(outputHeadroom, 1) : 1)

                metalLayer.toneMapMode = effectiveHDR
                    && player.configuration.hdrPolicy == .constrained ? .ifSupported : .never
            }
        }
    }

    /// Requests an exact authoritative commit of the current geometry. This
    /// deliberately reaches the native boundary even when the dimensions are
    /// unchanged, which is required for transition trailing-edge confirmation.
    @discardableResult
    func requestAuthoritativeFinalResize() -> Bool {
        guard let geometry = currentGeometry() else { return false }

        return resizeCoordinator.requestResize(
            to: geometry.drawableSize,
            contentsScale: geometry.contentsScale,
            kind: .final
        )
    }

    #if os(macOS) && !targetEnvironment(macCatalyst)
    /// Mirrors AppKit's will-full-screen adapter without broadcasting a
    /// framework notification to unrelated private NSWindow observers.
    func beginAnimatedGeometryTransition() {
        beginAppKitAnimatedGeometryTransition()
    }

    /// Mirrors AppKit's did-full-screen adapter and commits exact final geometry.
    func completeAnimatedGeometryTransition() {
        endAppKitAnimatedGeometryTransition()
        guard let geometry = currentGeometry() else { return }

        resizeCoordinator.completeAnimatedTransition(
            finalSize: geometry.drawableSize,
            contentsScale: geometry.contentsScale
        )
    }
    #endif

    private func updateSampleBufferSurface() {
        guard isActiveRenderingSurface, bounds.width > 0, bounds.height > 0 else { return }

        let displayLayer = player.sampleBufferDisplayLayer
        let osdLayer = player.sampleBufferOSDLayer
        let scale = platformScale

        if displayLayer.superlayer !== metalLayer || osdLayer.superlayer !== metalLayer || displayLayer.contentsScale != scale {
            applyWithoutImplicitAnimations {
                if displayLayer.superlayer !== metalLayer {
                    displayLayer.removeFromSuperlayer()
                    metalLayer.insertSublayer(displayLayer, at: 0)
                    (metalLayer as? MPVMetalLayer)?.videoSublayer = displayLayer
                }

                if osdLayer.superlayer !== metalLayer {
                    osdLayer.removeFromSuperlayer()
                    metalLayer.insertSublayer(osdLayer, above: displayLayer)
                    (metalLayer as? MPVMetalLayer)?.osdSublayer = osdLayer
                }
                displayLayer.contentsScale = scale
                osdLayer.contentsScale = scale
                osdLayer.videoGravity = displayLayer.videoGravity
            }
        }

        let configuration = makeSurfaceConfiguration()

        configureNativeLayerPolicy(displayLayer)
        surfaceConfiguration = configuration

        player.updateSampleBufferOutput(
            displayCapabilities: configuration.displayCapabilities,
            configuredDynamicRange: configuration.configuredDynamicRange,
            policyFallbackReason: configuration.policyFallbackReason,
            colorConfiguration: configuration.colorConfiguration,
            drawableSize: CGSize(width: bounds.width * scale, height: bounds.height * scale)
        )

        player.attachSampleBufferOutput()
        updateDisplayMatching()
    }

    private func configureNativeLayerPolicy(_ displayLayer: AVSampleBufferDisplayLayer) {
        if #available(macOS 26.0, iOS 26.0, tvOS 26.0, *) {
            let dynamicRange: CALayer.DynamicRange = switch player.configuration.hdrPolicy {
            case .automatic: .automatic
            case .disabled: .standard
            case .always: .high
            case .constrained: .constrainedHigh
            }

            guard displayLayer.toneMapMode != .ifSupported
                || displayLayer.preferredDynamicRange != dynamicRange else { return }

            applyWithoutImplicitAnimations {
                displayLayer.toneMapMode = .ifSupported
                displayLayer.preferredDynamicRange = dynamicRange
            }
        }
    }
}

private extension MPVPlatformVideoPlayer {

    struct Geometry {

        let drawableSize: CGSize
        let contentsScale: CGFloat
    }

    var platformScale: CGFloat {
        #if os(macOS) && !targetEnvironment(macCatalyst)
        max(
            displayScaleOverrideForTesting
                ?? window?.backingScaleFactor
                ?? 1,
            1
        )
        #elseif os(iOS)
        max(displayEnvironmentOverrideForTesting?.scale ?? window?.screen.scale ?? contentScaleFactor, 1)
        #else
        max(window?.screen.scale ?? contentScaleFactor, 1)
        #endif
    }

    func configureBaseLayer() {
        #if os(macOS) && !targetEnvironment(macCatalyst)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        #else
        backgroundColor = .black
        #endif

        configureMetalLayerForHosting()
        observePlayerRenderingState()
        #if os(macOS) && !targetEnvironment(macCatalyst)
        configureDisplayObservations()
        #elseif canImport(UIKit)
        configureDisplayObservations()
        #endif
        #if canImport(UIKit)
        registerForTraitChanges([
            UITraitDisplayScale.self,
            UITraitDisplayGamut.self,
        ]) { (surface: MPVPlatformVideoPlayer, _: UITraitCollection) in
            surface.updateRenderingConfiguration()
        }
        #endif
    }

    func configureMetalLayerForHosting() {
        (metalLayer as? MPVMetalLayer)?.geometryAnimationDidStart = { [weak self] in
            self?.startTrackingPresentationGeometry()
        }

        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.isOpaque = true
        metalLayer.framebufferOnly = true
        metalLayer.backgroundColor = PlatformColor.black.cgColor
        metalLayer.contentsGravity = .resize
        #if canImport(UIKit)
        // Match MoltenVK 1.4.x's default before it creates the first
        // swapchain; later renderer requests are marshalled by MPVMetalLayer.
        metalLayer.minificationFilter = .nearest
        metalLayer.magnificationFilter = .nearest
        #endif
        metalLayer.presentsWithTransaction = false
        metalLayer.toneMapMode = .never
        #if os(macOS) && !targetEnvironment(macCatalyst)
        metalLayer.displaySyncEnabled = true
        #endif
    }

    func observePlayerRenderingState() {
        withObservationTracking {
            _ = player.mediaInformation
            _ = player.playbackRate
            _ = player.state
            _ = player.isPaused
            _ = player.isPlaybackReady
            _ = player.videoOutput
            _ = player.dolbyVisionStatus
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }

                self.observePlayerRenderingState()
                self.refreshRenderingConfiguration(updateGeometry: false)
            }
        }
    }

    #if os(macOS) && !targetEnvironment(macCatalyst)
    func configureDisplayObservations() {
        let names: [Notification.Name] = [
            NSApplication.didChangeScreenParametersNotification,
            NSScreen.colorSpaceDidChangeNotification,
        ]

        for name in names {
            notificationObservations.append(
                notificationCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.scheduleDisplayRefresh()
                    }
                }
            )
        }
    }

    #elseif canImport(UIKit)
    func configureDisplayObservations() {
        var names: [Notification.Name] = [
            UIScreen.referenceDisplayModeStatusDidChangeNotification,
            UIScreen.modeDidChangeNotification,
            UIScene.willConnectNotification,
            UIScene.didDisconnectNotification,
            AVPlayer.eligibleForHDRPlaybackDidChangeNotification,
        ]
        #if os(iOS)
        names.append(UIScreen.brightnessDidChangeNotification)
        #endif
        for name in names {
            notificationObservations.append(
                notificationCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scheduleDisplayRefresh() }
                }
            )
        }
    }
    #endif

    // Paused HDR frames still track display brightness. A stopped player keeps
    // its HDR metadata for replay after the renderer has been released.
    func updateHeadroomObservation() {
        let needsObservation = window != nil && isActiveRenderingSurface
            && player.state != .idle && player.state != .stopped
            && player.videoOutput == .metal && player.configuration.hdrPolicy != .disabled
            && (player.mediaInformation.hdr.isHDRContent || player.configuration.hdrPolicy == .always
                || player.configuration.hdrPolicy == .constrained || surfaceConfiguration?.usesExtendedDynamicRange == true)

        guard needsObservation else {
            headroomObservationTimer?.invalidate()
            headroomObservationTimer = nil
            return
        }
        guard headroomObservationTimer == nil else { return }

        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }

                self.headroomPollCount += 1
                self.refreshRenderingConfiguration(updateGeometry: false)
            }
        }
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        headroomObservationTimer = timer
    }

    func scheduleDisplayRefresh() {
        guard displayRefreshTask == nil else { return }

        displayRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }

            self.displayRefreshTask = nil
            self.refreshRenderingConfiguration(updateGeometry: false)
        }
    }

    func platformDidMoveToWindow() {
        if window == nil {
            if isRetainedForPictureInPicture, player.videoOutput == .sampleBuffer {
                // The system's PiP window does not expose its display route.
                // Keep the request but stop attributing the old inline screen.
                player.updateSampleBufferOutput(
                    displayCapabilities: .unknown,
                    configuredDynamicRange: surfaceConfiguration?.configuredDynamicRange ?? .automatic,
                    policyFallbackReason: surfaceConfiguration?.policyFallbackReason == .unsupportedPolicy
                        ? .unsupportedPolicy : nil
                )
            }

            detach()
        } else {
            activateRenderingSurface()
        }
    }

    func platformDidLayout(kind: MPVGeometryChangeKind) {
        if player.videoOutput == .sampleBuffer {
            // The backing layer synchronizes native geometry in the same
            // transaction as its own bounds. Layout alone does not change the
            // screen's color policy or require reattaching the native output.
            if player.sampleBufferDisplayLayer.superlayer !== metalLayer {
                updateSampleBufferSurface()
            }

            return
        }

        guard geometryDisplayLink == nil else { return }

        synchronizeRenderTargetAfterGeometryChange(kind: kind)
    }

    func startTrackingPresentationGeometry() {
        guard player.videoOutput == .metal,
              isActiveRenderingSurface,
              window != nil,
              geometryDisplayLink == nil
        else {
            return
        }

        geometryTrackingStartedAt = CACurrentMediaTime()
        synchronizeRenderTargetAfterGeometryChange(kind: .animatedTransition)
        #if os(macOS) && !targetEnvironment(macCatalyst)
        let link = displayLink(target: geometryDisplayLinkTarget, selector: #selector(MPVGeometryDisplayLinkTarget.tick))
        #else
        let link = CADisplayLink(target: geometryDisplayLinkTarget, selector: #selector(MPVGeometryDisplayLinkTarget.tick))
        #endif
        geometryDisplayLink = link
        link.add(to: .main, forMode: .common)
    }

    func stopTrackingPresentationGeometry() {
        geometryDisplayLink?.invalidate()
        geometryDisplayLink = nil
    }

    func updateAnimatedPresentationGeometry() {
        guard player.videoOutput == .metal, isActiveRenderingSurface, window != nil else {
            stopTrackingPresentationGeometry()
            return
        }

        let isAnimating = (metalLayer as? MPVMetalLayer)?.hasGeometryAnimation == true

        // Allow the platform to install explicit animations after layout.
        if !isAnimating, CACurrentMediaTime() - geometryTrackingStartedAt > 0.1 {
            stopTrackingPresentationGeometry()
            requestAuthoritativeFinalResize()
            return
        }

        let size = metalLayer.presentation()?.bounds.size ?? bounds.size
        let scale = platformScale

        resizeCoordinator.requestResize(
            to: MPVRenderSurfaceConfiguration.drawableSize(for: size, scale: scale),
            contentsScale: scale,
            kind: .continuousInteractive
        )
    }

    func makeSurfaceConfiguration() -> MPVRenderSurfaceConfiguration {
        let scale = platformScale
        let currentHeadroom: Double
        let potentialHeadroom: Double
        let supportsHDR: Bool
        let supportsWideGamut: Bool
        let systemDisplayProfile: CGColorSpace?
        let displayProfileName: String?
        let supportsCalibratedICC: Bool
        #if os(macOS) && !targetEnvironment(macCatalyst)
        let screen = window?.screen ?? NSScreen.main
        supportsWideGamut = wideGamutOverrideForTesting ?? screen?.colorSpace?.cgColorSpace?.isWideGamutRGB ?? false
        systemDisplayProfile = screen?.colorSpace?.cgColorSpace
        displayProfileName = screen?.colorSpace?.localizedName
        supportsCalibratedICC = true

        currentHeadroom = edrHeadroomOverrideForTesting?.current
            ?? Double(screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1)

        potentialHeadroom = edrHeadroomOverrideForTesting?.potential
            ?? Double(screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)

        supportsHDR = potentialHeadroom > 1
        #else
        let screen = window?.windowScene?.screen ?? window?.screen

        supportsWideGamut = wideGamutOverrideForTesting ?? (traitCollection.displayGamut == .P3)
        systemDisplayProfile = nil
        displayProfileName = supportsWideGamut ? "Display P3" : "sRGB"
        supportsCalibratedICC = false
        #if os(iOS)
        let legacyPotential = displayEnvironmentOverrideForTesting.map { Double($0.potentialEDRHeadroom) }
        #else
        let legacyPotential: Double? = nil
        #endif
        currentHeadroom = edrHeadroomOverrideForTesting?.current
            ?? legacyPotential ?? Double(screen?.currentEDRHeadroom ?? 1)

        potentialHeadroom = edrHeadroomOverrideForTesting?.potential
            ?? legacyPotential ?? Double(screen?.potentialEDRHeadroom ?? 1)
        #if os(tvOS)
        // Eligibility includes a connected route that can switch to HDR. It is
        // capability evidence, not evidence of the current HDMI presentation.
        supportsHDR = potentialHeadroom > 1 || AVPlayer.eligibleForHDRPlayback
        #else
        supportsHDR = potentialHeadroom > 1
        #endif
        #endif
        let supportsLayerPolicy: Bool = if #available(macOS 26.0, iOS 26.0, tvOS 26.0, *) {
            true
        } else {
            false
        }
        #if os(tvOS)
        let supportsMetalHDR = supportsLayerPolicy
        #else
        let supportsMetalHDR = true
        #endif
        let preservesHDRWhileOpening = player.state == .loading
            && surfaceConfiguration?.usesExtendedDynamicRange == true

        let policy = MPVHDRSurfacePolicy(
            displaySupportsHDR: supportsHDR,
            native: player.videoOutput == .sampleBuffer,
            policy: player.configuration.hdrPolicy,
            sourceIsHDR: player.mediaInformation.hdr.isHDRContent || preservesHDRWhileOpening,
            supportsLayerPolicy: supportsLayerPolicy,
            supportsMetalHDR: supportsMetalHDR
        )

        let capabilities = MPVDisplayCapabilities(
            hdrSupport: supportsHDR ? .supported : .unsupported,
            currentEDRHeadroom: currentHeadroom,
            potentialEDRHeadroom: potentialHeadroom,
            supportsWideGamut: supportsWideGamut,
            displayProfileName: displayProfileName
        )

        let colorConfiguration = MPVRenderColorConfiguration.resolve(
            configuration: player.configuration,
            native: player.videoOutput == .sampleBuffer,
            usesExtendedDynamicRange: policy.usesExtendedDynamicRange,
            outputHeadroom: capabilities.currentEDRHeadroom ?? 1,
            supportsWideGamut: supportsWideGamut,
            systemDisplayProfile: systemDisplayProfile,
            displayProfileName: displayProfileName,
            calibratedProfile: calibratedDisplayProfile,
            supportsCalibratedICC: supportsCalibratedICC
        )

        return MPVRenderSurfaceConfiguration(
            colorConfiguration: colorConfiguration,
            configuredDynamicRange: policy.dynamicRange,
            displayCapabilities: capabilities,
            displaySupportsExtendedDynamicRange: supportsHDR,
            drawableSize: drawableSize(for: scale),
            outputHeadroom: policy.usesExtendedDynamicRange ? currentHeadroom : 1,
            policyFallbackReason: policy.fallbackReason,
            scale: scale,
            usesExtendedDynamicRange: policy.usesExtendedDynamicRange
        )
    }

    func configureLayer(
        for configuration: MPVRenderSurfaceConfiguration,
        preserveCommittedScale: Bool = false
    ) {
        configureMetalLayer(
            usesExtendedDynamicRange: configuration.usesExtendedDynamicRange,
            scale: preserveCommittedScale ? metalLayer.contentsScale : configuration.scale,
            outputHeadroom: configuration.outputHeadroom,
            colorConfiguration: configuration.colorConfiguration
        )
    }

    /// Core Animation composites with this value, so rendering can continue while it changes.
    func configureLayerHeadroom(for configuration: MPVRenderSurfaceConfiguration) {
        if #available(macOS 26.0, iOS 26.0, tvOS 26.0, *) {
            applyWithoutImplicitAnimations {
                metalLayer.contentsHeadroom = CGFloat(configuration.usesExtendedDynamicRange ? configuration.outputHeadroom : 1)
            }
        }
    }

    func rawGeometry() -> Geometry {
        let scale = max(surfaceConfiguration?.scale ?? platformScale, 1)

        return Geometry(
            drawableSize: drawableSize(for: scale),
            contentsScale: scale
        )
    }

    func drawableSize(for scale: CGFloat) -> CGSize {
        MPVRenderSurfaceConfiguration.drawableSize(
            for: bounds.size,
            scale: scale
        )
    }

    func currentGeometry() -> Geometry? {
        let geometry = rawGeometry()

        guard MPVMetalLayer.isValidDrawableSize(geometry.drawableSize) else {
            return nil
        }

        return geometry
    }

    @discardableResult
    func commitCurrentDrawableSize() -> Bool {
        guard let geometry = currentGeometry() else { return false }

        applyWithoutImplicitAnimations {
            metalLayer.contentsScale = geometry.contentsScale
            metalLayer.drawableSize = geometry.drawableSize
        }

        return true
    }

    func attach(using configuration: MPVRenderSurfaceConfiguration, update: MPVPlayer.RenderTargetUpdate = .attach) {
        // `NSView` can replace its backing layer before the first attachment;
        // make host policy idempotent for every concrete layer we hand to mpv.
        configureMetalLayerForHosting()
        configureLayer(for: configuration)

        let drawableSize = metalLayer.drawableSize
        guard MPVMetalLayer.isValidDrawableSize(drawableSize) else { return }

        let address = MPVRenderSurfaceResizeCoordinator.layerAddress(of: metalLayer)
        attachedLayerAddress = address

        resizeCoordinator.activate(
            layer: metalLayer,
            layerAddress: address,
            contentsScale: configuration.scale,
            committedSize: drawableSize
        )

        updateAttachedRenderTarget(using: configuration, update: update)

        emitSurfaceDiagnostic(
            "attach committed=\(drawableSize) observed=\(metalLayer.drawableSize) "
                + "scale=\(metalLayer.contentsScale) hdr="
                + "\(configuration.usesExtendedDynamicRange)"
        )
    }

    func updateAttachedRenderTarget(using configuration: MPVRenderSurfaceConfiguration, update: MPVPlayer.RenderTargetUpdate = .attach) {
        guard let address = attachedLayerAddress else { return }

        let drawableSize = metalLayer.drawableSize

        player.attachRenderTarget(
            token: surfaceToken,
            layerAddress: address,
            layerOwner: metalLayer,
            drawableWidth: Int(drawableSize.width),
            drawableHeight: Int(drawableSize.height),
            usesExtendedDynamicRange: configuration.usesExtendedDynamicRange,
            displaySupportsExtendedDynamicRange:
            configuration.displaySupportsExtendedDynamicRange,
            outputHeadroom: configuration.outputHeadroom,
            displayCapabilities: configuration.displayCapabilities,
            configuredDynamicRange: configuration.configuredDynamicRange,
            policyFallbackReason: configuration.policyFallbackReason,
            colorConfiguration: configuration.colorConfiguration,
            update: update
        )
    }

    func updateDisplayMatching() {
        // A replacement coordinator may already be idle and emit no change.
        // Synchronize its current state to release the previous surface's hold.
        defer {
            player.setDisplaySwitch(displayMatchingCoordinator.modeSwitch, for: surfaceToken)
        }
        guard player.configuration.displayMatching != .disabled else {
            displayMatchingCoordinator.detach()
            return
        }

        let outputUsesHDR = player.videoOutput == .sampleBuffer
            ? player.configuration.hdrPolicy != .disabled
            : surfaceConfiguration?.usesExtendedDynamicRange == true

        displayMatchingCoordinator.update(
            target: displayMatchingTargetOverrideForTesting ?? MPVPlatformDisplayMatchingTarget.make(for: window),
            media: player.mediaInformation,
            mediaGeneration: player.mediaGeneration,
            playbackRate: player.playbackRate,
            state: player.state,
            isActive: isActiveRenderingSurface,
            outputUsesHDR: outputUsesHDR,
            videoOutput: player.videoOutput,
            dolbyVisionStatus: player.dolbyVisionStatus,
            isPaused: player.isPaused,
            isPlaybackReady: player.isPlaybackReady
        )
    }

    func synchronizeRenderTargetAfterGeometryChange(
        kind: MPVGeometryChangeKind
    ) {
        if handleLayerReplacementIfNeeded() {
            updateRenderingConfiguration()
            return
        }

        guard window != nil,
              player.isRenderSurfaceActive(token: surfaceToken),
              let configuration = surfaceConfiguration
        else { return }

        let geometry = rawGeometry()

        guard MPVMetalLayer.isValidDrawableSize(geometry.drawableSize) else {
            resizeCoordinator.requestResize(
                to: geometry.drawableSize,
                contentsScale: geometry.contentsScale,
                kind: kind
            )

            return
        }

        if attachedLayerAddress == nil {
            commitCurrentDrawableSize()
            attach(using: configuration)
            return
        }

        resizeCoordinator.requestResize(
            to: geometry.drawableSize,
            contentsScale: geometry.contentsScale,
            kind: kind
        )
    }

    @discardableResult
    func handleLayerReplacementIfNeeded() -> Bool {
        guard let attachedLayerAddress else { return false }

        let currentLayerAddress = MPVRenderSurfaceResizeCoordinator.layerAddress(
            of: metalLayer
        )

        guard currentLayerAddress != attachedLayerAddress else { return false }

        #if canImport(UIKit)
        registeredTransitionIdentifier = nil
        lastUncoordinatedLayoutUptimeNanoseconds = nil
        #endif
        resizeCoordinator.rendererConfigurationDidChange()

        player.detachRenderTargetSynchronously(
            token: surfaceToken,
            layerAddress: attachedLayerAddress
        )

        self.attachedLayerAddress = nil
        configureMetalLayerForHosting()

        return true
    }

    func applyWithoutImplicitAnimations(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }

    func resizeDiagnosticMessage(
        _ snapshot: MPVRenderSurfaceResizeCoordinator.DiagnosticSnapshot
    ) -> String {
        let inFlight =
            snapshot.inFlight.map {
                "\($0.identifier):\($0.drawableSize)"
            } ?? "nil"

        return
            "event=\(snapshot.event.rawValue) token=\(surfaceToken) "
                + "requested=\(String(describing: snapshot.latestRequestedDrawableSize)) "
                + "pending=\(String(describing: snapshot.pendingDrawableSize)) "
                + "inFlight=\(inFlight) committed="
                + "\(String(describing: snapshot.committedDrawableSize)) failed="
                + "\(String(describing: snapshot.failedDrawableSize)) observed="
                + "\(String(describing: snapshot.observedDrawableSize)) scale="
                + "\(String(describing: snapshot.contentsScale)) kind="
                + "\(String(describing: snapshot.geometryChangeKind?.rawValue)) "
                + "latencyNs=\(String(describing: snapshot.resizeLatencyNanoseconds)) "
                + "generation=\(snapshot.surfaceGeneration) layer="
                + "\(String(describing: snapshot.activeLayerAddress)) hdr="
                + "\(surfaceConfiguration?.usesExtendedDynamicRange == true)"
    }

    func emitSurfaceDiagnostic(_ message: @autoclosure () -> String) {
        player.emitRenderSurfaceDiagnostic(message())
    }

    #if os(macOS) && !targetEnvironment(macCatalyst)
    func configureWindowTransitionObservations() {
        endAppKitAnimatedGeometryTransition()

        for observation in windowNotificationObservations {
            notificationCenter.removeObserver(observation)
        }

        windowNotificationObservations.removeAll()
        guard let window else { return }

        let center = notificationCenter

        windowNotificationObservations.append(
            center.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateRenderingConfiguration()
                }
            }
        )

        for name in [
            NSWindow.willEnterFullScreenNotification,
            NSWindow.willExitFullScreenNotification,
        ] {
            windowNotificationObservations.append(
                center.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.beginAnimatedGeometryTransition()
                    }
                }
            )
        }

        for name in [
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ] {
            windowNotificationObservations.append(
                center.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.completeAnimatedGeometryTransition()
                    }
                }
            )
        }
    }

    func beginAppKitAnimatedGeometryTransition() {
        guard let window else { return }

        isAnimatedGeometryTransition = true
        appKitTransitionStateTimeoutTask?.cancel()

        let windowIdentifier = ObjectIdentifier(window)

        appKitTransitionStateTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(
                nanoseconds: Self.appKitTransitionStateTimeoutNanoseconds
            )

            guard !Task.isCancelled,
                  let self,
                  self.window.map(ObjectIdentifier.init) == windowIdentifier
            else { return }

            self.appKitTransitionStateTimeoutTask = nil
            self.isAnimatedGeometryTransition = false
        }
    }

    func endAppKitAnimatedGeometryTransition() {
        appKitTransitionStateTimeoutTask?.cancel()
        appKitTransitionStateTimeoutTask = nil
        isAnimatedGeometryTransition = false
    }
    #endif

    func uncoordinatedLayoutGeometryKind() -> MPVGeometryChangeKind {
        let now = DispatchTime.now().uptimeNanoseconds
        defer { lastUncoordinatedLayoutUptimeNanoseconds = now }

        guard let previous = lastUncoordinatedLayoutUptimeNanoseconds,
              now >= previous,
              now - previous <= 100_000_000
        else {
            return .discrete
        }

        return .continuousInteractive
    }

    #if canImport(UIKit)
    func activeTransitionCoordinator() -> UIViewControllerTransitionCoordinator? {
        var responder: UIResponder? = self

        while let current = responder {
            if let viewController = current as? UIViewController,
               let coordinator = viewController.transitionCoordinator
            {
                return coordinator
            }

            responder = current.next
        }

        return window?.rootViewController?.transitionCoordinator
    }

    func registerTransitionCompletionIfNeeded(
        _ coordinator: UIViewControllerTransitionCoordinator
    ) {
        let identifier = ObjectIdentifier(coordinator as AnyObject)
        guard registeredTransitionIdentifier != identifier else { return }

        registeredTransitionIdentifier = identifier

        let registered = coordinator.animate(alongsideTransition: nil) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.registeredTransitionIdentifier == identifier
                else { return }

                self.registeredTransitionIdentifier = nil
                guard let geometry = self.currentGeometry() else { return }

                self.resizeCoordinator.completeAnimatedTransition(
                    finalSize: geometry.drawableSize,
                    contentsScale: geometry.contentsScale
                )
            }
        }

        if !registered {
            registeredTransitionIdentifier = nil
        }
    }
    #endif
}

/// The display link retains this target. Its closure holds the surface weakly.
@MainActor
private final class MPVGeometryDisplayLinkTarget: NSObject {

    private let update: () -> Void

    init(update: @escaping () -> Void) {
        self.update = update
    }

    @objc
    func tick() {
        update()
    }
}
