import ShhCore
import ShhTerminal
import SwiftUI
import UIKit

struct ShhDialPalette: Equatable, Sendable {
    let isLight: Bool
    let baseColor: TerminalColor
    let mantleColor: TerminalColor
    let surfaceColor: TerminalColor
    let textColor: TerminalColor
    let quietColor: TerminalColor
    let primaryAccentColor: TerminalColor
    let sessionAccentColor: TerminalColor
    let connectedColor: TerminalColor

    var base: Color { Self.color(baseColor) }
    var mantle: Color { Self.color(mantleColor) }
    var surface: Color { Self.color(surfaceColor) }
    var text: Color { Self.color(textColor) }
    var quiet: Color { Self.color(quietColor) }
    var primaryAccent: Color { Self.color(primaryAccentColor) }
    var sessionAccent: Color { Self.color(sessionAccentColor) }
    var connected: Color { Self.color(connectedColor) }

    init(theme: TerminalThemePreset) {
        let palette = theme.palette
        let isLight = palette.isLight
        let black = TerminalColor(red: 0, green: 0, blue: 0)
        let white = TerminalColor(red: 255, green: 255, blue: 255)
        let extreme = isLight ? black : white

        let baseColor = palette.background
        let mantleColor = palette.background.blended(with: black, amount: isLight ? 0.06 : 0.20)
        let surfaceColor =
            isLight
            ? palette.background.blended(with: white, amount: 0.65)
            : palette.background.blended(with: palette.foreground, amount: 0.11)

        let textColor = Self.ensuringContrast(
            palette.foreground,
            against: [surfaceColor, baseColor],
            minimum: 4.5,
            toward: extreme
        )
        let quietColor = Self.ensuringContrast(
            textColor.blended(with: surfaceColor, amount: 0.28),
            against: [surfaceColor, baseColor],
            minimum: 4.0,
            toward: extreme
        )

        let rawPrimary = palette.ansi.count > 4 ? palette.ansi[4] : palette.cursor
        let rawSession = palette.ansi.count > 6 ? palette.ansi[6] : palette.cursor
        let rawConnected = palette.ansi.count > 2 ? palette.ansi[2] : palette.foreground

        self.isLight = isLight
        self.baseColor = baseColor
        self.mantleColor = mantleColor
        self.surfaceColor = surfaceColor
        self.textColor = textColor
        self.quietColor = quietColor
        self.primaryAccentColor = Self.ensuringContrast(
            rawPrimary,
            against: [surfaceColor, baseColor],
            minimum: 4.5,
            toward: extreme
        )
        self.sessionAccentColor = Self.ensuringContrast(
            rawSession,
            against: [surfaceColor, baseColor],
            minimum: 4.5,
            toward: extreme
        )
        self.connectedColor = Self.ensuringContrast(
            rawConnected,
            against: [baseColor],
            minimum: 3.0,
            toward: extreme
        )
    }

    func highlightedForegroundColor(on accent: TerminalColor) -> TerminalColor {
        let baseContrast = accent.contrastRatio(with: baseColor)
        let textContrast = accent.contrastRatio(with: textColor)
        if max(baseContrast, textContrast) >= 4.5 {
            return baseContrast >= textContrast ? baseColor : textColor
        }
        let black = TerminalColor(red: 0, green: 0, blue: 0)
        let white = TerminalColor(red: 255, green: 255, blue: 255)
        return accent.contrastRatio(with: white) >= accent.contrastRatio(with: black)
            ? white : black
    }

    func highlightedForeground(on accent: TerminalColor) -> Color {
        Self.color(highlightedForegroundColor(on: accent))
    }

    private static func color(_ value: TerminalColor) -> Color {
        Color(
            red: Double(value.red) / 255,
            green: Double(value.green) / 255,
            blue: Double(value.blue) / 255
        )
    }

    private static func ensuringContrast(
        _ color: TerminalColor,
        against backgrounds: [TerminalColor],
        minimum: Double,
        toward target: TerminalColor
    ) -> TerminalColor {
        if backgrounds.allSatisfy({ color.contrastRatio(with: $0) >= minimum }) {
            return color
        }
        for step in 1...20 {
            let candidate = color.blended(with: target, amount: Double(step) / 20.0)
            if backgrounds.allSatisfy({ candidate.contrastRatio(with: $0) >= minimum }) {
                return candidate
            }
        }
        return target
    }
}

struct SystemDialHaptics: DialHaptics {
    func emit(_ event: DialHapticEvent) {
        switch event {
        case .open, .selection, .boundary:
            UIImpactFeedbackGenerator(style: event == .boundary ? .soft : .light).impactOccurred()
        case .commit, .confirmation:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .success:
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .failure:
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        }
    }
}

struct DialPointerEvent: Equatable {
    let id: UUID
    let location: CGPoint
    let startLocation: CGPoint?
    let ended: Bool

    init(
        id: UUID = UUID(), location: CGPoint, startLocation: CGPoint? = nil, ended: Bool
    ) {
        self.id = id
        self.location = location
        self.startLocation = startLocation
        self.ended = ended
    }
}

struct CommandDialTrigger: View {
    @Binding var isOpen: Bool
    let size: CommandDialSize
    let placement: CommandDialPlacement
    let terminalTheme: TerminalThemePreset
    let onOpen: () -> Void
    let onClose: () -> Void
    let onDrag: (DialPointerEvent) -> Void

    @State private var triggerGate = CommandDialTriggerGate()
    @GestureState private var isDragActive = false

    init(
        isOpen: Binding<Bool>,
        size: CommandDialSize,
        placement: CommandDialPlacement,
        terminalTheme: TerminalThemePreset = .default,
        onOpen: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onDrag: @escaping (DialPointerEvent) -> Void
    ) {
        self._isOpen = isOpen
        self.size = size
        self.placement = placement
        self.terminalTheme = terminalTheme
        self.onOpen = onOpen
        self.onClose = onClose
        self.onDrag = onDrag
    }

    private var dimension: CGFloat { size == .compact ? 54 : 60 }
    private var palette: ShhDialPalette { ShhDialPalette(theme: terminalTheme) }

    var body: some View {
        Button {
            guard triggerGate.shouldHandleButtonTap() else { return }
            if isOpen {
                onClose()
            } else {
                isOpen = true
                onOpen()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(palette.surface)
                    .overlay(
                        Circle().stroke(palette.primaryAccent.opacity(0.85), lineWidth: 1.5)
                    )
                    .shadow(
                        color: .black.opacity(palette.isLight ? 0.16 : 0.35),
                        radius: 8, y: 3
                    )
                Image(systemName: isOpen ? "xmark" : "command")
                    .font(.system(size: size == .compact ? 19 : 22, weight: .semibold))
                    .foregroundStyle(palette.primaryAccent)
            }
            .frame(width: dimension, height: dimension)
            .contentShape(Circle())
            .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .contentShape(Circle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 10, coordinateSpace: .global)
                .updating($isDragActive) { _, state, _ in
                    state = true
                }
                .onChanged { value in
                    triggerGate.beginDrag()
                    if !isOpen {
                        isOpen = true
                        onOpen()
                    }
                    onDrag(
                        DialPointerEvent(
                            location: value.location, startLocation: value.startLocation,
                            ended: false))
                }
                .onEnded { value in
                    onDrag(
                        DialPointerEvent(
                            location: value.location, startLocation: value.startLocation,
                            ended: true))
                    scheduleTriggerGateClear()
                }
        )
        .onChange(of: isDragActive) { _, active in
            // Reset didDrag even when the drag is cancelled without onEnded.
            guard !active else { return }
            scheduleTriggerGateClear()
        }
        .keyboardShortcut("k", modifiers: [.command, .shift])
        .accessibilityLabel(isOpen ? "Close command dial" : "Open command dial")
        .accessibilityHint(
            "Shows Input, Session, Saved, and Share actions from the \(placement.title.lowercased()) side"
        )
        .accessibilityIdentifier("command-dial-trigger")
    }

    private func scheduleTriggerGateClear() {
        let token = triggerGate.endDragToken()
        DispatchQueue.main.async {
            triggerGate.clearDrag(token: token)
        }
    }
}

struct CommandDialSurface: View {
    let model: CommandDialModel
    @Binding var navigation: CommandDialNavigation
    let triggerDrag: DialPointerEvent?
    let placement: CommandDialPlacement
    let size: CommandDialSize
    let hostLabel: String
    let paneLabel: String
    let connectionStatus: String
    let terminalTheme: TerminalThemePreset
    let onAction: (DialActionIdentifier) -> Void
    let onDismiss: () -> Void
    let haptics: any DialHaptics
    let surfaceLocalSafeAreaInsets: EdgeInsets

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var pullSession = CommandDialPullSession()

    private var palette: ShhDialPalette { ShhDialPalette(theme: terminalTheme) }

    private var accentColor: TerminalColor {
        navigation.path.first?.contains("session") == true
            ? palette.sessionAccentColor : palette.primaryAccentColor
    }

    private var accent: Color {
        navigation.path.first?.contains("session") == true
            ? palette.sessionAccent : palette.primaryAccent
    }

    /// The parent supplies `surfaceLocalSafeAreaInsets` in this surface's coordinate space.
    /// Standalone and preview callers use zero when their bounds already exclude parent
    /// safe-area or occlusion constraints.
    init(
        model: CommandDialModel, navigation: Binding<CommandDialNavigation>,
        triggerDrag: DialPointerEvent? = nil, placement: CommandDialPlacement,
        size: CommandDialSize, hostLabel: String, paneLabel: String,
        connectionStatus: String = "Disconnected",
        terminalTheme: TerminalThemePreset = .default,
        onAction: @escaping (DialActionIdentifier) -> Void,
        onDismiss: @escaping () -> Void, haptics: any DialHaptics = NoopDialHaptics(),
        surfaceLocalSafeAreaInsets: EdgeInsets = EdgeInsets()
    ) {
        self.model = model
        self._navigation = navigation
        self.triggerDrag = triggerDrag
        self.placement = placement
        self.size = size
        self.hostLabel = hostLabel
        self.paneLabel = paneLabel
        self.connectionStatus = connectionStatus
        self.terminalTheme = terminalTheme
        self.onAction = onAction
        self.onDismiss = onDismiss
        self.haptics = haptics
        self.surfaceLocalSafeAreaInsets = surfaceLocalSafeAreaInsets
    }

    private var currentNodes: [DialNode] {
        guard !navigation.path.isEmpty else { return model.roots }
        var nodes = model.roots
        for parentID in navigation.path {
            guard let parent = nodes.first(where: { $0.id == parentID }) else { return [] }
            nodes = parent.children
        }
        return nodes
    }

    private var breadcrumb: String {
        var titles = ["Commands"]
        var nodes = model.roots
        for id in navigation.path {
            guard let node = nodes.first(where: { $0.id == id }) else { break }
            titles.append(node.title)
            nodes = node.children
        }
        return titles.joined(separator: " / ")
    }

    var body: some View {
        GeometryReader { proxy in
            // The parent owns the coordinate-space conversion. This value is already
            // local to the dial surface and is shared by every geometry calculation.
            let surfaceSafeAreaInsets = surfaceLocalSafeAreaInsets
            let isListLayout = Self.usesListLayout(
                dynamicTypeSize: dynamicTypeSize, size: size,
                containerSize: proxy.size, safeAreaInsets: surfaceSafeAreaInsets)
            let layout = radialLayout(
                containerSize: proxy.size,
                safeAreaInsets: surfaceSafeAreaInsets)
            ZStack {
                palette.mantle
                    .opacity(contrast == .increased ? 0.88 : 0.72)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { onDismiss() }
                    .accessibilityHidden(true)

                dialHeader(proxy: proxy)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, max(surfaceSafeAreaInsets.top, 8) + 8)
                    .padding(.horizontal, 14)
                    .zIndex(3)

                connectorLines(layout: layout)
                    .allowsHitTesting(false)
                    .zIndex(1)

                if isListLayout {
                    accessibilityLayout(safeAreaInsets: surfaceSafeAreaInsets)
                        .zIndex(4)
                } else {
                    wheel(
                        layout: layout,
                        containerSize: proxy.size,
                        safeAreaInsets: surfaceSafeAreaInsets
                    )
                    .zIndex(2)
                }
            }
            .animation(
                reduceMotion ? nil : .interactiveSpring(response: 0.28, dampingFraction: 0.86),
                value: proxy.size
            )
            .animation(
                reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.84),
                value: navigation.path
            )
            .onAppear {
                guard let event = triggerDrag, !event.ended, !isListLayout else { return }
                let frame = proxy.frame(in: .global)
                let point = CGPoint(
                    x: event.location.x - frame.minX, y: event.location.y - frame.minY)
                let start = event.startLocation.map {
                    CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY)
                }
                handlePointer(
                    at: point, ended: false, containerSize: proxy.size,
                    safeAreaInsets: surfaceSafeAreaInsets, startPoint: start)
            }
            .onChange(of: triggerDrag) { _, event in
                guard let event, !isListLayout else { return }
                let frame = proxy.frame(in: .global)
                let point = CGPoint(
                    x: event.location.x - frame.minX, y: event.location.y - frame.minY)
                let start = event.startLocation.map {
                    CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY)
                }
                handlePointer(
                    at: point, ended: event.ended, containerSize: proxy.size,
                    safeAreaInsets: surfaceSafeAreaInsets, startPoint: start)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("command-dial-surface")
        .accessibilityAction(.escape) {
            if navigation.path.isEmpty { onDismiss() } else { goBack() }
        }
    }

}

extension CommandDialSurface {
    /// Compact keyboard changes only the available geometry. It never swaps
    /// the dial for a linear command list. Large Dynamic Type gets a genuine
    /// button-based alternative so VoiceOver users do not depend on gestures.
    static func usesListLayout(
        dynamicTypeSize: DynamicTypeSize, size: CommandDialSize = .compact,
        containerSize: CGSize? = nil, safeAreaInsets: EdgeInsets = EdgeInsets()
    ) -> Bool {
        _ = size
        _ = containerSize
        _ = safeAreaInsets
        return dynamicTypeSize.isAccessibilitySize
    }

    private static func baseCenter(
        size: CommandDialSize, placement: CommandDialPlacement,
        containerSize: CGSize, safeAreaInsets: EdgeInsets
    ) -> CGPoint {
        let hub: CGFloat = size == .compact ? 70 : 80
        let horizontalInset = max(safeAreaInsets.leading, safeAreaInsets.trailing) + hub / 2 + 12
        let centerX =
            placement == .leading
            ? horizontalInset : containerSize.width - horizontalInset
        let preferredCenterY = containerSize.height - safeAreaInsets.bottom - hub / 2 - 16
        let minimumCenterY = safeAreaInsets.top + hub / 2
        let maximumCenterY = containerSize.height - safeAreaInsets.bottom - hub / 2
        let centerY = min(maximumCenterY, max(minimumCenterY, preferredCenterY))
        return CGPoint(x: centerX, y: centerY)
    }

    private static let headerHeight: CGFloat = 34
    private static let headerTopSpacing: CGFloat = 8
    private static let headerSafeAreaSpacing: CGFloat = 8

    /// Matches the header's actual SwiftUI padding and frame, so cards never
    /// use a guessed clearance that becomes stale when the safe area changes.
    static func headerBottomForLayout(safeAreaTop: CGFloat) -> CGFloat {
        max(safeAreaTop, headerSafeAreaSpacing) + headerTopSpacing + headerHeight
    }

    private static func layoutInsets(for safeAreaInsets: EdgeInsets) -> DialLayoutInsets {
        DialLayoutInsets(
            top: headerBottomForLayout(safeAreaTop: safeAreaInsets.top),
            leading: safeAreaInsets.leading,
            bottom: safeAreaInsets.bottom, trailing: safeAreaInsets.trailing)
    }

    private static func preferredRadius(size: CommandDialSize, height: CGFloat) -> CGFloat {
        size == .compact ? min(254, max(112, height * 0.27)) : 330
    }

    private static func standardItemSize(for size: CommandDialSize) -> CGSize {
        CGSize(
            width: size == .compact ? 76 : 88,
            height: size == .compact ? 64 : 72)
    }

    private static func hubRadius(for size: CommandDialSize) -> CGFloat {
        size == .compact ? 35 : 40
    }

    private static func compactItemSizes(base: CGSize) -> [CGSize] {
        stride(from: 1.0, through: 0.44, by: -0.02).map {
            CGSize(
                width: max(DialRadialLayout.minimumTargetDimension, base.width * $0),
                height: max(DialRadialLayout.minimumTargetDimension, base.height * $0))
        }
    }

    static func computeRadialLayout(
        size: CommandDialSize, placement: CommandDialPlacement, nodeCount: Int,
        containerSize: CGSize, safeAreaInsets: EdgeInsets
    ) -> DialRadialLayout {
        let center = baseCenter(
            size: size, placement: placement,
            containerSize: containerSize, safeAreaInsets: safeAreaInsets)
        let itemRadius = hubRadius(for: size)
        let baseSize = standardItemSize(for: size)
        let insets = layoutInsets(for: safeAreaInsets)
        let candidates = compactItemSizes(base: baseSize)
        var firstFittingCandidate: DialRadialLayout?
        for itemSize in candidates {
            let candidate = DialRadialLayout.cornerFitting(
                center: center,
                preferredRadius: preferredRadius(size: size, height: containerSize.height),
                minimumRadius: 0,
                itemRadius: itemRadius, itemSize: itemSize, count: nodeCount,
                placement: placement, bounds: containerSize, safeAreaInsets: insets,
                requireSeparatedTargets: true)
            guard candidate.fits(in: containerSize, safeAreaInsets: insets, hubRadius: itemRadius)
            else { continue }
            firstFittingCandidate = firstFittingCandidate ?? candidate
            if isAngularLayout(candidate) { return candidate }
        }
        if let firstFittingCandidate { return firstFittingCandidate }
        return DialRadialLayout.cornerFitting(
            center: center,
            preferredRadius: preferredRadius(size: size, height: containerSize.height),
            minimumRadius: 0,
            itemRadius: itemRadius, itemSize: candidates.last ?? baseSize, count: nodeCount,
            placement: placement, bounds: containerSize, safeAreaInsets: insets,
            requireSeparatedTargets: true)
    }

    /// Resolves every selected parent from layouts recomputed for the current
    /// viewport. This keeps a child anchored to its visible ancestor when the
    /// keyboard, safe area, or device orientation changes.
    static func computeCurrentAncestorCenter(
        model: CommandDialModel, path: [String], size: CommandDialSize,
        placement: CommandDialPlacement, containerSize: CGSize, safeAreaInsets: EdgeInsets
    ) -> CGPoint {
        let rootCenter = baseCenter(
            size: size, placement: placement,
            containerSize: containerSize, safeAreaInsets: safeAreaInsets)
        guard !path.isEmpty else { return rootCenter }

        var nodes = model.roots
        var center = rootCenter
        var layout = computeRadialLayout(
            size: size, placement: placement, nodeCount: nodes.count,
            containerSize: containerSize, safeAreaInsets: safeAreaInsets)

        for parentID in path {
            guard let index = nodes.firstIndex(where: { $0.id == parentID }),
                let parentCenter = layout.point(at: index)
            else { return center }
            center = parentCenter
            let parent = nodes[index]
            nodes = parent.children
            guard !nodes.isEmpty else { return center }
            layout = computeChildRadialLayout(
                size: size, placement: placement, nodeCount: nodes.count,
                center: center, containerSize: containerSize, safeAreaInsets: safeAreaInsets,
                targetsBecomeHubs: nodes.contains { !$0.children.isEmpty })
        }
        return center
    }

    static func computeChildRadialLayout(
        size: CommandDialSize, placement: CommandDialPlacement, nodeCount: Int,
        center: CGPoint, containerSize: CGSize, safeAreaInsets: EdgeInsets,
        targetsBecomeHubs: Bool = true
    ) -> DialRadialLayout {
        let itemRadius = hubRadius(for: size)
        let baseSize = standardItemSize(for: size)
        let insets = layoutInsets(for: safeAreaInsets)
        let candidates = compactItemSizes(base: baseSize)
        var firstFittingCandidate: DialRadialLayout?
        for itemSize in candidates {
            let candidate = DialRadialLayout.inwardFan(
                center: center, preferredRadius: min(142, max(78, containerSize.height * 0.2)),
                itemRadius: itemRadius, itemSize: itemSize, count: nodeCount,
                placement: placement, bounds: containerSize, safeAreaInsets: insets,
                requireSeparatedTargets: true,
                targetsBecomeHubs: targetsBecomeHubs)
            guard
                candidate.fits(
                    in: containerSize, safeAreaInsets: insets, hubRadius: itemRadius,
                    targetsBecomeHubs: targetsBecomeHubs)
            else { continue }
            firstFittingCandidate = firstFittingCandidate ?? candidate
            if isAngularLayout(candidate) { return candidate }
        }
        if let angularFallback = inwardAngularFallback(
            center: center, itemSizes: candidates, itemRadius: itemRadius, count: nodeCount,
            placement: placement, containerSize: containerSize, safeAreaInsets: insets,
            targetsBecomeHubs: targetsBecomeHubs)
        {
            return angularFallback
        }
        if let firstFittingCandidate { return firstFittingCandidate }
        return DialRadialLayout.inwardFan(
            center: center, preferredRadius: min(142, max(78, containerSize.height * 0.2)),
            itemRadius: itemRadius, itemSize: candidates.last ?? baseSize, count: nodeCount,
            placement: placement, bounds: containerSize, safeAreaInsets: insets,
            requireSeparatedTargets: true,
            targetsBecomeHubs: targetsBecomeHubs)
    }

    /// Finds a bounded uniform-polar fan when Core's fitting fallback is nonangular.
    /// Candidate headings point toward the usable interior or its inward axes; the fan
    /// midpoint, not every ray, is inward so broad existing Core spans remain available.
    private static func inwardAngularFallback(
        center: CGPoint, itemSizes: [CGSize], itemRadius: CGFloat, count: Int,
        placement: CommandDialPlacement, containerSize: CGSize,
        safeAreaInsets: DialLayoutInsets,
        targetsBecomeHubs: Bool = true
    ) -> DialRadialLayout? {
        guard count > 0, containerSize.width.isFinite, containerSize.height.isFinite,
            containerSize.width > 0, containerSize.height > 0,
            center.x.isFinite, center.y.isFinite, itemRadius.isFinite, itemRadius > 0,
            safeAreaInsets.leading.isFinite, safeAreaInsets.trailing.isFinite,
            safeAreaInsets.top.isFinite, safeAreaInsets.bottom.isFinite,
            safeAreaInsets.leading >= 0, safeAreaInsets.trailing >= 0,
            safeAreaInsets.top >= 0, safeAreaInsets.bottom >= 0
        else { return nil }
        let usableCenter = CGPoint(
            x: (safeAreaInsets.leading + containerSize.width - safeAreaInsets.trailing) / 2,
            y: (safeAreaInsets.top + containerSize.height - safeAreaInsets.bottom) / 2)
        let dx = usableCenter.x - center.x
        let dy = usableCenter.y - center.y
        guard usableCenter.x.isFinite, usableCenter.y.isFinite else { return nil }
        let epsilon: CGFloat = 0.001
        var headings: [CGFloat] = []
        if hypot(dx, dy) >= epsilon {
            headings.append(atan2(dy, dx))
        }
        if abs(dx) >= epsilon { headings.append(dx > 0 ? 0 : .pi) }
        if abs(dy) >= epsilon { headings.append(dy > 0 ? .pi / 2 : -.pi / 2) }
        if headings.isEmpty {
            headings.append(placement == .leading ? 0 : .pi)
        }
        var uniqueHeadings: [CGFloat] = []
        for heading in headings where heading.isFinite {
            if !uniqueHeadings.contains(where: {
                abs(atan2(sin(heading - $0), cos(heading - $0))) < epsilon
            }) {
                uniqueHeadings.append(heading)
            }
        }
        guard !uniqueHeadings.isEmpty else { return nil }

        var seenSizes: [CGSize] = []
        for requestedSize in itemSizes {
            guard requestedSize.width.isFinite, requestedSize.height.isFinite,
                requestedSize.width > 0, requestedSize.height > 0
            else { continue }
            let itemSize = CGSize(
                width: max(DialRadialLayout.minimumTargetDimension, requestedSize.width),
                height: max(DialRadialLayout.minimumTargetDimension, requestedSize.height))
            guard !seenSizes.contains(itemSize) else { continue }
            seenSizes.append(itemSize)
            let baseSpan = min(1.45, max(0.68, CGFloat(count - 1) * 0.34))
            let spans: [CGFloat] = [baseSpan, max(baseSpan, 1.9), 2.5, .pi]
            for heading in uniqueHeadings {
                for span in spans {
                    let start = heading - span / 2
                    let end = heading + span / 2
                    guard
                        let minimumRadius = requiredInwardOrbitRadius(
                            center: center, itemSize: itemSize, itemRadius: itemRadius,
                            startAngle: start, endAngle: end, count: count),
                        let maximumRadius = maximumInwardOrbitRadius(
                            center: center, itemSize: itemSize, itemRadius: itemRadius,
                            startAngle: start, endAngle: end, count: count,
                            bounds: containerSize, safeAreaInsets: safeAreaInsets,
                            targetsBecomeHubs: targetsBecomeHubs),
                        minimumRadius <= maximumRadius
                    else { continue }
                    // Use the interior of a real feasible interval to avoid relying on
                    // floating-point contact at either containment/separation boundary.
                    let orbitRadius =
                        maximumRadius > minimumRadius
                        ? minimumRadius + (maximumRadius - minimumRadius) / 2
                        : minimumRadius
                    let candidate = DialRadialLayout(
                        center: center, orbitRadius: orbitRadius, itemRadius: itemRadius,
                        itemSize: itemSize, startAngle: start, endAngle: end, count: count)
                    guard
                        candidate.fits(
                            in: containerSize, safeAreaInsets: safeAreaInsets,
                            hubRadius: itemRadius, targetsBecomeHubs: targetsBecomeHubs),
                        candidate.itemSize.width >= DialRadialLayout.minimumTargetDimension,
                        candidate.itemSize.height >= DialRadialLayout.minimumTargetDimension
                    else { continue }
                    return candidate
                }
            }
        }
        return nil
    }

    private static func requiredInwardOrbitRadius(
        center: CGPoint, itemSize: CGSize, itemRadius: CGFloat,
        startAngle: CGFloat, endAngle: CGFloat, count: Int
    ) -> CGFloat? {
        guard count > 0, startAngle.isFinite, endAngle.isFinite else { return nil }
        var required = itemRadius + 1 + hypot(itemSize.width / 2, itemSize.height / 2)
        let angles = (0..<count).map { index in
            count > 1
                ? startAngle + CGFloat(index) * (endAngle - startAngle) / CGFloat(count - 1)
                : (startAngle + endAngle) / 2
        }
        for first in angles.indices {
            for second in angles.indices where second > first {
                let dx = cos(angles[second]) - cos(angles[first])
                let dy = sin(angles[second]) - sin(angles[first])
                let xRadius = abs(dx) > 0.000001 ? (itemSize.width + 1) / abs(dx) : .infinity
                let yRadius = abs(dy) > 0.000001 ? (itemSize.height + 1) / abs(dy) : .infinity
                required = max(required, min(xRadius, yRadius))
            }
        }
        return required.isFinite ? required : nil
    }

    private static func maximumInwardOrbitRadius(
        center: CGPoint, itemSize: CGSize, itemRadius: CGFloat,
        startAngle: CGFloat, endAngle: CGFloat, count: Int, bounds: CGSize,
        safeAreaInsets: DialLayoutInsets,
        targetsBecomeHubs: Bool = true
    ) -> CGFloat? {
        let centerEdgeX =
            targetsBecomeHubs ? max(itemSize.width / 2, itemRadius) : itemSize.width / 2
        let centerEdgeY =
            targetsBecomeHubs ? max(itemSize.height / 2, itemRadius) : itemSize.height / 2
        let minimumX = safeAreaInsets.leading + centerEdgeX
        let maximumX = bounds.width - safeAreaInsets.trailing - centerEdgeX
        let minimumY = safeAreaInsets.top + centerEdgeY
        let maximumY = bounds.height - safeAreaInsets.bottom - centerEdgeY
        guard center.x >= safeAreaInsets.leading + itemRadius,
            center.x <= bounds.width - safeAreaInsets.trailing - itemRadius,
            center.y >= safeAreaInsets.top + itemRadius,
            center.y <= bounds.height - safeAreaInsets.bottom - itemRadius,
            minimumX <= maximumX, minimumY <= maximumY
        else { return nil }
        var maximumRadius = CGFloat.greatestFiniteMagnitude
        for index in 0..<count {
            let angle =
                count > 1
                ? startAngle + CGFloat(index) * (endAngle - startAngle) / CGFloat(count - 1)
                : (startAngle + endAngle) / 2
            let xDirection = cos(angle)
            let yDirection = sin(angle)
            if xDirection > 0.000001 {
                maximumRadius = min(maximumRadius, (maximumX - center.x) / xDirection)
            } else if xDirection < -0.000001 {
                maximumRadius = min(maximumRadius, (minimumX - center.x) / xDirection)
            }
            if yDirection > 0.000001 {
                maximumRadius = min(maximumRadius, (maximumY - center.y) / yDirection)
            } else if yDirection < -0.000001 {
                maximumRadius = min(maximumRadius, (minimumY - center.y) / yDirection)
            }
        }
        guard maximumRadius.isFinite else { return nil }
        return max(0, maximumRadius)
    }

    /// Identifies the current Core angularFan and mirrored angular producers without
    /// expanding Core's policy API. This private check intentionally relies on their
    /// uniform polar representation and matching metadata; a future nonuniform producer
    /// must receive a local test/update rather than silently changing candidate choice.
    private static func isAngularLayout(_ layout: DialRadialLayout) -> Bool {
        guard layout.count > 1 else { return true }
        let step = (layout.endAngle - layout.startAngle) / CGFloat(layout.count - 1)
        let tolerance = CGFloat.ulpOfOne * max(1, abs(layout.orbitRadius)) * 64
        return layout.positions.enumerated().allSatisfy { index, position in
            let angle = layout.startAngle + CGFloat(index) * step
            let expected = CGPoint(
                x: layout.center.x + cos(angle) * layout.orbitRadius,
                y: layout.center.y + sin(angle) * layout.orbitRadius)
            return hypot(position.x - expected.x, position.y - expected.y) <= tolerance
        }
    }

    private func radialLayout(
        containerSize: CGSize, safeAreaInsets: EdgeInsets
    ) -> DialRadialLayout {
        if navigation.path.isEmpty {
            return Self.computeRadialLayout(
                size: size, placement: placement, nodeCount: currentNodes.count,
                containerSize: containerSize, safeAreaInsets: safeAreaInsets)
        }
        let activeCenter = Self.computeCurrentAncestorCenter(
            model: model, path: navigation.path, size: size, placement: placement,
            containerSize: containerSize, safeAreaInsets: safeAreaInsets)
        return Self.computeChildRadialLayout(
            size: size, placement: placement, nodeCount: currentNodes.count,
            center: activeCenter, containerSize: containerSize, safeAreaInsets: safeAreaInsets,
            targetsBecomeHubs: currentNodes.contains { !$0.children.isEmpty })
    }

    private func dialHeader(proxy: GeometryProxy) -> some View {
        HStack(spacing: 7) {
            Image(systemName: navigation.path.isEmpty ? "command" : "chevron.forward")
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)
            Text(breadcrumb)
                .font(.system(.caption, design: .monospaced).weight(.semibold))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Spacer(minLength: 6)
            Circle()
                .fill(connectionStatus == "Connected" ? palette.connected : .orange)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(connectionStatus)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.quiet)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 34)
        .background(palette.base.opacity(0.9), in: Capsule())
        .overlay(Capsule().stroke(accent.opacity(0.26), lineWidth: 1))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(hostLabel), \(paneLabel), \(breadcrumb), \(connectionStatus), \(currentNodes.count) actions"
        )
        .accessibilityIdentifier("command-dial-breadcrumb")
        .padding(.horizontal, max(0, (proxy.size.width - 520) / 2))
    }

    private func connectorLines(layout: DialRadialLayout) -> some View {
        Canvas { context, _ in
            for (index, point) in layout.positions.enumerated() {
                let dx = point.x - layout.center.x
                let dy = point.y - layout.center.y
                let distance = hypot(dx, dy)
                guard distance > layout.itemRadius else { continue }
                let ux = dx / distance
                let uy = dy / distance
                let start = CGPoint(
                    x: layout.center.x + ux * layout.itemRadius,
                    y: layout.center.y + uy * layout.itemRadius)
                let halfWidth = layout.itemSize.width / 2
                let halfHeight = layout.itemSize.height / 2
                let tx = abs(ux) > 0.0001 ? halfWidth / abs(ux) : .greatestFiniteMagnitude
                let ty = abs(uy) > 0.0001 ? halfHeight / abs(uy) : .greatestFiniteMagnitude
                let cardEdgeDistance = min(tx, ty)
                let spokeEndDistance = max(layout.itemRadius, distance - cardEdgeDistance)
                let end = CGPoint(
                    x: layout.center.x + ux * spokeEndDistance,
                    y: layout.center.y + uy * spokeEndDistance)
                let isHighlighted =
                    currentNodes.indices.contains(index)
                    && pullSession.highlightedNodeID == currentNodes[index].id
                var path = Path()
                path.move(to: start)
                path.addLine(to: end)
                context.stroke(
                    path,
                    with: .color(accent.opacity(isHighlighted ? 0.9 : 0.3)),
                    style: isHighlighted
                        ? StrokeStyle(lineWidth: 2.5, lineCap: .round)
                        : StrokeStyle(lineWidth: 1.25, lineCap: .round, dash: [3, 5]))
            }
            if let pointer = pullSession.pointerLocation {
                let dx = pointer.x - layout.center.x
                let dy = pointer.y - layout.center.y
                let distance = hypot(dx, dy)
                if distance > layout.itemRadius {
                    let ux = dx / distance
                    let uy = dy / distance
                    var pullPath = Path()
                    pullPath.move(
                        to: CGPoint(
                            x: layout.center.x + ux * layout.itemRadius,
                            y: layout.center.y + uy * layout.itemRadius))
                    pullPath.addLine(to: pointer)
                    context.stroke(
                        pullPath,
                        with: .color(accent.opacity(0.45)),
                        style: StrokeStyle(lineWidth: 2, lineCap: .round))
                }
            }
        }
    }

    private func accessibilityLayout(safeAreaInsets: EdgeInsets) -> some View {
        VStack(spacing: 12) {
            Spacer().frame(height: max(safeAreaInsets.top, 8) + 45)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(currentNodes) { node in accessibilityNodeButton(node) }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 4)
            }
            backButton
                .padding(.horizontal, 14)
                .padding(.bottom, max(safeAreaInsets.bottom, 12))
        }
    }

    private func accessibilityNodeButton(_ node: DialNode) -> some View {
        Button {
            activate(node)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: node.systemImage ?? "circle")
                    .font(.title3.weight(.semibold))
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text(node.title).font(.headline).multilineTextAlignment(.leading)
                    if let subtitle = node.subtitle {
                        Text(subtitle).font(.subheadline).foregroundStyle(palette.quiet)
                    }
                }
                Spacer(minLength: 8)
                if node.availability == .reviewRequired {
                    Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.orange)
                } else if !node.children.isEmpty {
                    Image(systemName: "chevron.forward").foregroundStyle(accent)
                }
            }
            .foregroundStyle(
                node.isEnabled ? palette.text : palette.quiet.opacity(0.5)
            )
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!node.isEnabled)
        .accessibilityLabel(node.accessibilityLabel)
        .accessibilityHint(node.children.isEmpty ? "Activates this action" : "Opens this group")
        .accessibilityIdentifier(
            "command-dial-node-\(node.id.replacingOccurrences(of: ".", with: "-"))")
    }

    private var backButton: some View {
        Button {
            if navigation.path.isEmpty { onDismiss() } else { goBack() }
        } label: {
            Label(
                navigation.path.isEmpty ? "Close" : "Back",
                systemImage: navigation.path.isEmpty ? "xmark" : "chevron.backward"
            )
            .font(.headline)
            .foregroundStyle(accent)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(palette.base, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.5), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("command-dial-home")
    }

    private func wheel(
        layout: DialRadialLayout, containerSize: CGSize, safeAreaInsets: EdgeInsets
    ) -> some View {
        ZStack {
            ForEach(Array(currentNodes.enumerated()), id: \.element.id) { index, node in
                if let point = layout.point(at: index) {
                    radialNodeButton(node, point: point, layout: layout)
                }
            }
            centralPuck(at: layout.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .highPriorityGesture(
            radialGesture(containerSize: containerSize, safeAreaInsets: safeAreaInsets)
        )
        .accessibilityAddTraits(.isModal)
        .accessibilityHint(
            "Swipe over an action and lift to choose it. Move outward through a group to open it."
        )
    }

    private func centralPuck(at point: CGPoint) -> some View {
        Button {
            if navigation.path.isEmpty {
                haptics.emit(.commit)
                onDismiss()
            } else {
                goBack()
            }
        } label: {
            ZStack {
                Circle().fill(palette.surface)
                    .overlay(Circle().stroke(accent, lineWidth: 1.8))
                    .shadow(color: accent.opacity(0.2), radius: 14, y: 4)
                VStack(spacing: 2) {
                    Image(systemName: navigation.path.isEmpty ? "xmark" : "chevron.backward")
                        .font(.system(size: size == .compact ? 21 : 25, weight: .bold))
                    Text(navigation.path.isEmpty ? "Close" : "Back")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(accent)
            }
            .frame(width: size == .compact ? 70 : 80, height: size == .compact ? 70 : 80)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .position(point)
        .accessibilityLabel(navigation.path.isEmpty ? "Close command dial" : "Back one level")
        .accessibilityHint(
            navigation.path.isEmpty
                ? "Dismisses the command dial" : "Restores the previous dial layer and focus"
        )
        .accessibilityIdentifier("command-dial-home")
    }

    private func radialNodeButton(
        _ node: DialNode, point: CGPoint, layout: DialRadialLayout
    ) -> some View {
        let highlighted =
            pullSession.highlightedNodeID == node.id || navigation.selectedNodeID == node.id
        let width = layout.itemSize.width
        let height = layout.itemSize.height
        return Button {
            activate(node)
        } label: {
            VStack(spacing: height < 54 ? 2 : 4) {
                Image(systemName: node.systemImage ?? "circle")
                    .font(
                        width < 56 ? .callout.weight(.semibold) : .title3.weight(.semibold)
                    )
                    .frame(height: height < 54 ? 18 : 22)
                Text(node.title)
                    .font(
                        width < 56 ? .caption.weight(.semibold) : .subheadline.weight(.semibold)
                    )
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.62)
            }
            .foregroundStyle(
                highlighted ? palette.highlightedForeground(on: accentColor) : palette.text
            )
            .padding(.horizontal, width < 56 ? 4 : 6)
            .frame(width: width, height: height)
            .background(
                RoundedRectangle(cornerRadius: width < 56 ? 14 : 18, style: .continuous)
                    .fill(highlighted ? accent : palette.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: width < 56 ? 14 : 18, style: .continuous)
                    .strokeBorder(
                        highlighted ? accent : accent.opacity(0.42), lineWidth: highlighted ? 2 : 1)
            )
            .shadow(color: .black.opacity(palette.isLight ? 0.16 : 0.32), radius: 8, y: 4)
            .contentShape(RoundedRectangle(cornerRadius: width < 56 ? 14 : 18))
        }
        .buttonStyle(.plain)
        .position(point)
        .disabled(!node.isEnabled)
        .opacity(node.isEnabled ? 1 : 0.5)
        .accessibilityLabel(node.accessibilityLabel)
        .accessibilityHint(node.children.isEmpty ? "Activates this action" : "Opens this group")
        .accessibilityIdentifier(
            "command-dial-node-\(node.id.replacingOccurrences(of: ".", with: "-"))")
    }

    private func radialGesture(
        containerSize: CGSize, safeAreaInsets: EdgeInsets
    ) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                handlePointer(
                    at: value.location, ended: false, containerSize: containerSize,
                    safeAreaInsets: safeAreaInsets, startPoint: value.startLocation)
            }
            .onEnded { value in
                handlePointer(
                    at: value.location, ended: true, containerSize: containerSize,
                    safeAreaInsets: safeAreaInsets, startPoint: value.startLocation)
            }
    }

    private func handlePointer(
        at point: CGPoint, ended: Bool, containerSize: CGSize, safeAreaInsets: EdgeInsets,
        startPoint: CGPoint? = nil
    ) {
        let layout = radialLayout(containerSize: containerSize, safeAreaInsets: safeAreaInsets)
        let outcome = pullSession.process(
            point: point, ended: ended, layout: layout, nodes: currentNodes,
            navigation: &navigation, startPoint: startPoint)
        switch outcome {
        case .none:
            break
        case .highlighted:
            haptics.emit(.selection)
        case .boundary:
            haptics.emit(.boundary)
        case .navigated:
            haptics.emit(.commit)
        case .backed:
            haptics.emit(.selection)
        case .dispatched(let node):
            activate(node)
        }
    }

    private func activate(_ node: DialNode) {
        switch navigation.activate(node) {
        case .ignored:
            haptics.emit(.boundary)
        case .navigated:
            pullSession.syncHighlight(to: nil)
            haptics.emit(.commit)
        case .dispatch:
            haptics.emit(.commit)
            onAction(node.action)
        }
    }

    private func goBack() {
        guard !navigation.path.isEmpty else {
            onDismiss()
            return
        }
        let restoredID = navigation.path.last
        navigation.back()
        pullSession.syncHighlight(to: restoredID)
        haptics.emit(.selection)
    }
}
