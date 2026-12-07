import SwiftUI

/// Shared semantic styles for content rows and section headers that scale adaptively
/// based on horizontal size class without opting out of Dynamic Type.
enum AppTypography {
    enum Style: Equatable {
        case rowTitle
        case rowSubtitle
        case rowMetadata
        case sectionHeader
    }

    static func dynamicTypeRange(
        for horizontalSizeClass: UserInterfaceSizeClass?
    ) -> PartialRangeThrough<DynamicTypeSize> {
        horizontalSizeClass == .compact ? ...DynamicTypeSize.accessibility1 : ...DynamicTypeSize.accessibility3
    }

    static func textStyle(
        for style: Style,
        horizontalSizeClass: UserInterfaceSizeClass?
    ) -> Font.TextStyle {
        let isCompact = horizontalSizeClass == .compact
        switch style {
        case .rowTitle:
            return isCompact ? .subheadline : .body
        case .rowSubtitle:
            return isCompact ? .caption : .footnote
        case .rowMetadata:
            return isCompact ? .caption2 : .caption
        case .sectionHeader:
            return .subheadline
        }
    }

    static func font(
        for style: Style,
        horizontalSizeClass: UserInterfaceSizeClass?
    ) -> Font {
        let font = Font.system(
            textStyle(for: style, horizontalSizeClass: horizontalSizeClass)
        )
        switch style {
        case .rowTitle, .sectionHeader:
            return font.weight(.semibold)
        case .rowSubtitle, .rowMetadata:
            return font
        }
    }
}

/// Adaptive control sizing and spacing helpers so `.compact` screens (iPhone)
/// fit more content comfortably while `.regular` (iPad) and unspecified size
/// classes keep their existing dimensions unchanged.
enum AppControlSizing {
    static func isCompact(_ horizontalSizeClass: UserInterfaceSizeClass?) -> Bool {
        horizontalSizeClass == .compact
    }

    static func accessoryKeyMinHeight(
        for horizontalSizeClass: UserInterfaceSizeClass?
    ) -> CGFloat {
        36
    }

    static func accessoryKeyHorizontalPadding(
        for horizontalSizeClass: UserInterfaceSizeClass?
    ) -> CGFloat {
        isCompact(horizontalSizeClass) ? 7 : 10
    }
}

private struct AdaptiveControlSizeModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.controlSize) private var controlSize

    func body(content: Content) -> some View {
        content.controlSize(AppControlSizing.isCompact(horizontalSizeClass) ? .small : controlSize)
    }
}

private struct AppTypographyModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let style: AppTypography.Style

    func body(content: Content) -> some View {
        content.font(
            AppTypography.font(for: style, horizontalSizeClass: horizontalSizeClass)
        )
    }
}

private struct AppDynamicTypeRangeModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        content.dynamicTypeSize(AppTypography.dynamicTypeRange(for: horizontalSizeClass))
    }
}

extension View {
    func appDynamicTypeRange() -> some View {
        modifier(AppDynamicTypeRangeModifier())
    }

    func appRowTitle() -> some View {
        modifier(AppTypographyModifier(style: .rowTitle))
    }

    func appRowSubtitle() -> some View {
        modifier(AppTypographyModifier(style: .rowSubtitle))
    }

    func appRowMetadata() -> some View {
        modifier(AppTypographyModifier(style: .rowMetadata))
    }

    func appSectionHeader() -> some View {
        modifier(AppTypographyModifier(style: .sectionHeader))
            .textCase(nil)
    }

    func appCompactControlSize() -> some View {
        modifier(AdaptiveControlSizeModifier())
    }

    @ViewBuilder
    func appCompactHitTarget(
        isCompact: Bool,
        minWidth: CGFloat? = nil,
        minHeight: CGFloat = 44,
        bordered: Bool = false
    ) -> some View {
        if isCompact {
            // shortcut: 13pt inset assumes .controlSize(.regular) bordered chrome (14pt vertical / ~24pt horizontal, 1pt buffer); testCompactHitTargetHeightsStayCompactWithoutBorderedBloat flags SDK drift.
            let chromeInset: CGFloat = bordered ? 13 : 0
            self
                .frame(
                    minWidth: minWidth.map { max(0, $0 - chromeInset) },
                    minHeight: max(0, minHeight - chromeInset)
                )
                .contentShape(Rectangle())
        } else {
            self
        }
    }
}
