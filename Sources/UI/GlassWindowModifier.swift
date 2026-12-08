import SwiftUI

struct GlassSurface: ViewModifier {
    var cornerRadius: CGFloat = 32
    var opacity: Double = 1
    var isPinned: Bool = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .background { shape.fill(.ultraThinMaterial).opacity(opacity) }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: isPinned
                            ? [.cyan.opacity(0.75), .white.opacity(0.15), .blue.opacity(0.55)]
                            : [.white.opacity(0.45), .white.opacity(0.06), .white.opacity(0.2)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: isPinned ? 1.5 : 1
                )
                .allowsHitTesting(false)
            }
            .shadow(color: isPinned ? .cyan.opacity(0.22) : .black.opacity(0.35), radius: 24, y: 14)
    }
}

struct ParallaxEffect: ViewModifier {
    @Environment(SpatialState.self) private var spatial
    @Environment(MotionEngine.self) private var motion
    private let strength: CGFloat
    init(strength: CGFloat = 1) { self.strength = strength }

    func body(content: Content) -> some View {
        let amount = spatial.parallaxEnabled ? CGFloat(spatial.parallaxSensitivity) * strength : 0
        let roll = motion.rollOffset * amount
        let pitch = motion.pitchOffset * amount
        content
            .rotation3DEffect(.degrees(Double(roll) * 6), axis: (x: 0, y: 1, z: 0), perspective: 0.5)
            .rotation3DEffect(.degrees(Double(-pitch) * 6), axis: (x: 1, y: 0, z: 0), perspective: 0.5)
            .offset(x: roll * 12, y: pitch * 12)
    }
}

struct GlassWindowModifier: ViewModifier {
    @Environment(SpatialState.self) private var spatial
    @Environment(MotionEngine.self) private var motion
    let app: SpatialAppID
    let bounds: CGSize

    @GestureState private var freeDragTranslation: CGSize = .zero
    @GestureState private var bottomBarDragTranslation: CGSize = .zero
    @GestureState private var resizeTranslation: CGSize = .zero
    @GestureState private var pinchScaleRatio: CGFloat = 1.0
    @State private var handBase: CGSize?

    func body(content: Content) -> some View {
        let stored = spatial.geometry(for: app, in: bounds)
        let anchor = spatial.anchor(for: app)
        let isPinned = (anchor?.isPinned ?? false) && spatial.worldAnchoringEnabled

        // Compute effective scale (combining stored scale, global windowDepthScale, and live pinch gesture)
        let effectiveScale = min(max(0.5, stored.scale * CGFloat(spatial.windowDepthScale) * pinchScaleRatio), 1.8)

        let baseWidth = max(240, stored.width + resizeTranslation.width)
        let baseHeight = max(210, stored.height + resizeTranslation.height)

        // Compute screen position:
        // - If Pinned: projected from the 3D world anchor relative to where the user is currently looking.
        //   When pinned in North and user turns 180° to South, deltaYaw = ±pi, placing the window far off-screen
        //   in its true physical location until the user turns back to North or drags the bottom bar!
        // - If Unpinned: follows user's view with 2D offset.
        let worldProjection = computeWorldProjection(
            anchor: anchor,
            isPinned: isPinned,
            stored: stored,
            extraDrag: CGSize(
                width: (isPinned ? 0 : freeDragTranslation.width) + bottomBarDragTranslation.width,
                height: (isPinned ? 0 : freeDragTranslation.height) + bottomBarDragTranslation.height
            )
        )

        VStack(spacing: 6) {
            // Main Glass Window Container
            VStack(spacing: 0) {
                titleBar(isPinned: isPinned, anchor: anchor, currentScale: stored.scale)
                Divider().overlay(.white.opacity(0.15))
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                footerControls(currentScale: stored.scale, isPinned: isPinned)
            }
            .frame(width: baseWidth, height: baseHeight)
            .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
            .modifier(GlassSurface(opacity: spatial.windowOpacity, isPinned: isPinned))

            // visionOS-style Bottom Spatial Move Handle & Close/Pin Pill
            bottomSpatialBar(isPinned: isPinned)
        }
        .scaleEffect(effectiveScale)
        .rotation3DEffect(
            .degrees(worldProjection.perspectiveYawDeg),
            axis: (x: 0, y: 1, z: 0),
            perspective: 0.45
        )
        .rotation3DEffect(
            .degrees(worldProjection.perspectivePitchDeg),
            axis: (x: 1, y: 0, z: 0),
            perspective: 0.45
        )
        .modifier(ParallaxEffect(strength: isPinned ? 0.25 : 1.0))
        .offset(x: worldProjection.offsetX, y: worldProjection.offsetY)
        .opacity(worldProjection.visibilityAlpha)
        .allowsHitTesting(worldProjection.visibilityAlpha > 0.15)
        .gesture(
            MagnificationGesture()
                .updating($pinchScaleRatio) { value, state, _ in
                    state = value
                }
                .onEnded { value in
                    spatial.setScale(stored.scale * value, for: app, in: bounds)
                    Haptics.tap()
                }
        )
        .contentShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .onTapGesture {
            spatial.activate(app)
        }
    }

    // MARK: - 3D World Projection Math

    private struct WorldProjectionResult {
        var offsetX: CGFloat
        var offsetY: CGFloat
        var perspectiveYawDeg: Double
        var perspectivePitchDeg: Double
        var visibilityAlpha: Double
    }

    private func computeWorldProjection(
        anchor: SpatialWorldAnchor?,
        isPinned: Bool,
        stored: SpatialWindowGeometry,
        extraDrag: CGSize
    ) -> WorldProjectionResult {
        guard isPinned, let anchor else {
            return WorldProjectionResult(
                offsetX: stored.x + extraDrag.width,
                offsetY: stored.y + extraDrag.height,
                perspectiveYawDeg: 0,
                perspectivePitchDeg: 0,
                visibilityAlpha: 1.0
            )
        }

        // Angular difference between where the window is pinned and where the camera is currently facing.
        // Turning left increases motion.worldYaw -> window moves right (+X) out of view.
        // Turning 180° (North -> South) makes deltaYaw ≈ ±pi (±180°), far outside the ±33° camera FOV!
        let deltaYaw = MotionEngine.normalizeAngle(motion.worldYaw - anchor.yaw)
        let deltaPitch = motion.worldPitch - anchor.pitch

        let pixelsPerRadianX = bounds.width / CGFloat(SpatialState.horizontalFOV)
        let pixelsPerRadianY = bounds.height / CGFloat(SpatialState.verticalFOV)

        // Use tangent projection near the center and smooth linear extension beyond ±55° so
        // 180° rear angles stay cleanly off-screen without wrapping around.
        let clampedForTan = max(-0.95, min(0.95, deltaYaw))
        let overflowYaw = deltaYaw - clampedForTan
        let projectedX = (CGFloat(tan(clampedForTan)) + CGFloat(overflowYaw) * 1.8) * pixelsPerRadianX

        let clampedPitch = max(-0.9, min(0.9, deltaPitch))
        let overflowPitch = deltaPitch - clampedPitch
        let projectedY = (CGFloat(tan(clampedPitch)) + CGFloat(overflowPitch) * 1.6) * pixelsPerRadianY

        // Fade out cleanly when the window is behind the user (> ~72° off-axis)
        let absAngle = hypot(deltaYaw, deltaPitch)
        let fadeStart = 1.05 // ~60 deg
        let fadeEnd = 1.40   // ~80 deg
        let alpha: Double
        if absAngle <= fadeStart {
            alpha = 1.0
        } else if absAngle >= fadeEnd {
            alpha = 0.0
        } else {
            alpha = 1.0 - (absAngle - fadeStart) / (fadeEnd - fadeStart)
        }

        // Subtle 3D perspective angle as the window enters/exits peripheral vision
        let yawDeg = max(-28, min(28, deltaYaw * 180.0 / .pi * 0.35))
        let pitchDeg = max(-22, min(22, -deltaPitch * 180.0 / .pi * 0.35))

        return WorldProjectionResult(
            offsetX: projectedX + extraDrag.width,
            offsetY: projectedY + extraDrag.height,
            perspectiveYawDeg: yawDeg,
            perspectivePitchDeg: pitchDeg,
            visibilityAlpha: alpha
        )
    }

    // MARK: - Title Bar with Pin, Zoom, Maximize, Minimize, Close

    private func titleBar(isPinned: Bool, anchor: SpatialWorldAnchor?, currentScale: CGFloat) -> some View {
        HStack(spacing: 6) {
            Image(systemName: app.symbol)
                .foregroundStyle(app.tint)
            Text(app.title)
                .font(.headline)
                .lineLimit(1)

            if isPinned, let anchor {
                let dir = motion.cardinalDirection(forWorldYaw: anchor.yaw)
                HStack(spacing: 3) {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9, weight: .bold))
                    Text(dir)
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                }
                .foregroundStyle(.cyan)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.cyan.opacity(0.18), in: Capsule())
            }

            Spacer(minLength: 4)

            // Pin / Anchor in real-world space button
            barButton(
                isPinned ? "pin.fill" : "pin",
                label: isPinned ? "Unpin Window" : "Pin in Space",
                tint: isPinned ? .cyan : .white,
                activeBackground: isPinned
            ) {
                spatial.togglePin(for: app, currentYaw: motion.worldYaw, currentPitch: motion.worldPitch, in: bounds)
            }

            // Zoom Out (-)
            barButton("minus.magnifyingglass", label: "Zoom Out") {
                spatial.adjustScale(by: -0.12, for: app, in: bounds)
            }

            // Zoom In (+)
            barButton("plus.magnifyingglass", label: "Zoom In") {
                spatial.adjustScale(by: 0.12, for: app, in: bounds)
            }

            // Maximize / Restore
            barButton("arrow.up.left.and.arrow.down.right", label: "Maximize") {
                maximize()
            }

            // Minimize
            barButton("minus", label: "Minimize") {
                spatial.minimize(app)
            }

            // Close
            if app != .launcher {
                barButton("xmark", label: "Close", tint: .white) {
                    spatial.close(app)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .gesture(titleBarDragGesture(isPinned: isPinned))
        .handTarget(onDrag: { _, translation, _ in
            // When pinned, title bar does NOT move the window accidentally; only bottom grab bar moves it.
            guard !spatial.isPinned(app) else { return }
            let base = handBase ?? CGSize(
                width: spatial.geometry(for: app, in: bounds).x,
                height: spatial.geometry(for: app, in: bounds).y
            )
            handBase = base
            var frame = spatial.geometry(for: app, in: bounds)
            frame.x = base.width + translation.width
            frame.y = base.height + translation.height
            spatial.setGeometry(frame, for: app, in: bounds)
        }, onDragEnd: { handBase = nil })
    }

    /// Top title bar only drags the window when it is NOT pinned in world space.
    /// Once pinned, the window stays locked to its compass direction unless dragged from the bottom bar.
    private func titleBarDragGesture(isPinned: Bool) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .updating($freeDragTranslation) { value, state, _ in
                guard !isPinned else { return }
                state = value.translation
            }
            .onEnded { value in
                guard !isPinned else { return }
                var frame = spatial.geometry(for: app, in: bounds)
                frame.x += value.translation.width
                frame.y += value.translation.height
                spatial.setGeometry(frame, for: app, in: bounds)
                Haptics.tap()
            }
    }

    // MARK: - Footer Quick Scale & Resize Controls

    private func footerControls(currentScale: CGFloat, isPinned: Bool) -> some View {
        HStack(spacing: 8) {
            // Scale indicator & quick reset button
            Button {
                Haptics.tap()
                withAnimation(.spring(duration: 0.3)) {
                    spatial.setScale(1.0, for: app, in: bounds)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 10, weight: .semibold))
                    Text("\(Int(round(currentScale * 100)))%")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                }
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.white.opacity(0.08), in: Capsule())
            }
            .buttonStyle(SpatialPressStyle())
            .handTap {
                withAnimation(.spring(duration: 0.3)) {
                    spatial.setScale(1.0, for: app, in: bounds)
                }
            }

            if isPinned {
                Text("مثبّت في المكان • اسحب الشريط السفلي للتحريك")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.cyan.opacity(0.85))
                    .lineLimit(1)
            }

            Spacer()

            // Corner Resize Handle
            Image(systemName: "arrow.down.right.and.arrow.up.left")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 34, height: 26)
                .background(.white.opacity(0.08), in: Capsule())
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 2)
                        .updating($resizeTranslation) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            var frame = spatial.geometry(for: app, in: bounds)
                            frame.width += value.translation.width
                            frame.height += value.translation.height
                            spatial.setGeometry(frame, for: app, in: bounds)
                            Haptics.tap()
                        }
                )
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
        .padding(.top, 2)
    }

    // MARK: - visionOS Bottom Spatial Grab Bar (Moves Pinned & Unpinned Windows)

    private func bottomSpatialBar(isPinned: Bool) -> some View {
        HStack(spacing: 10) {
            if app != .launcher {
                Button {
                    Haptics.heavy()
                    withAnimation(.spring(duration: 0.3)) {
                        spatial.close(app)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 24, height: 24)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 0.8))
                }
                .buttonStyle(SpatialPressStyle())
                .handTap { spatial.close(app) }
            }

            // Primary visionOS-style horizontal grab pill — the ONLY handle that moves pinned windows
            Capsule()
                .fill(isPinned ? Color.cyan.opacity(0.85) : Color.white.opacity(0.75))
                .frame(width: 110, height: 7)
                .padding(.vertical, 9)
                .padding(.horizontal, 14)
                .background(.ultraThinMaterial.opacity(0.6), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(isPinned ? Color.cyan.opacity(0.5) : Color.white.opacity(0.25), lineWidth: 0.8)
                )
                .shadow(color: isPinned ? .cyan.opacity(0.4) : .black.opacity(0.3), radius: 8, y: 3)
                .contentShape(Rectangle())
                .gesture(bottomBarDragGesture(isPinned: isPinned))
                .handTarget(onDrag: { _, translation, _ in
                    applyBottomBarDrag(translation: translation, isPinned: spatial.isPinned(app), commit: false)
                }, onDragEnd: {
                    handBase = nil
                    Haptics.tap()
                })
        }
    }

    private func bottomBarDragGesture(isPinned: Bool) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .updating($bottomBarDragTranslation) { value, state, _ in
                state = value.translation
            }
            .onEnded { value in
                applyBottomBarDrag(translation: value.translation, isPinned: isPinned, commit: true)
                Haptics.tap()
            }
    }

    private func applyBottomBarDrag(translation: CGSize, isPinned: Bool, commit: Bool) {
        if isPinned, let anchor = spatial.anchor(for: app) {
            if commit {
                // Convert pixel drag into new world yaw & pitch angles
                let deltaYaw = -Double(translation.width / max(1, bounds.width)) * SpatialState.horizontalFOV
                let deltaPitch = -Double(translation.height / max(1, bounds.height)) * SpatialState.verticalFOV
                spatial.updatePinnedAnchor(
                    for: app,
                    newYaw: anchor.yaw + deltaYaw,
                    newPitch: anchor.pitch + deltaPitch
                )
            } else {
                let base = handBase ?? CGSize(width: CGFloat(anchor.yaw), height: CGFloat(anchor.pitch))
                handBase = base
                let deltaYaw = -Double(translation.width / max(1, bounds.width)) * SpatialState.horizontalFOV
                let deltaPitch = -Double(translation.height / max(1, bounds.height)) * SpatialState.verticalFOV
                spatial.updatePinnedAnchor(
                    for: app,
                    newYaw: Double(base.width) + deltaYaw,
                    newPitch: Double(base.height) + deltaPitch
                )
            }
        } else {
            if commit {
                var frame = spatial.geometry(for: app, in: bounds)
                frame.x += translation.width
                frame.y += translation.height
                spatial.setGeometry(frame, for: app, in: bounds)
            } else {
                let base = handBase ?? CGSize(
                    width: spatial.geometry(for: app, in: bounds).x,
                    height: spatial.geometry(for: app, in: bounds).y
                )
                handBase = base
                var frame = spatial.geometry(for: app, in: bounds)
                frame.x = base.width + translation.width
                frame.y = base.height + translation.height
                spatial.setGeometry(frame, for: app, in: bounds)
            }
        }
    }

    private func maximize() {
        var frame = spatial.geometry(for: app, in: bounds)
        if frame.width < bounds.width * 0.90 || frame.height < bounds.height * 0.84 {
            frame = .init(x: 0, y: 0, width: max(260, bounds.width - 14), height: max(220, bounds.height - 46), scale: 1.0)
        } else {
            frame = .initial(in: bounds)
        }
        spatial.setGeometry(frame, for: app, in: bounds)
        spatial.activate(app)
    }

    private func barButton(
        _ symbol: String,
        label: String,
        tint: Color = .white,
        activeBackground: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            Haptics.tap()
            withAnimation(.spring(duration: 0.3), action)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(
                    activeBackground ? Color.cyan.opacity(0.28) : Color.white.opacity(0.12),
                    in: Circle()
                )
        }
        .buttonStyle(SpatialPressStyle())
        .accessibilityLabel(label)
        .handTap(action)
    }
}

struct SpatialPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .brightness(configuration.isPressed ? 0.15 : 0)
            .animation(.spring(duration: 0.25), value: configuration.isPressed)
    }
}

extension View {
    func spatialWindow(_ app: SpatialAppID, bounds: CGSize) -> some View {
        modifier(GlassWindowModifier(app: app, bounds: bounds))
    }
}
