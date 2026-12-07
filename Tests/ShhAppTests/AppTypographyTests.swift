import ShhCore
import SwiftUI
import UIKit
import XCTest

@testable import Shh

@MainActor
private final class VoiceRecoveryActionFrameCapture {
    var frames: [String: CGRect] = [:]
}

final class AppTypographyTests: XCTestCase {
    func testCompactWidthUsesDenserRowStyles() {
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowTitle, horizontalSizeClass: .compact),
            .subheadline
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowSubtitle, horizontalSizeClass: .compact),
            .caption
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowMetadata, horizontalSizeClass: .compact),
            .caption2
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .sectionHeader, horizontalSizeClass: .compact),
            .subheadline
        )
    }

    func testRegularWidthKeepsStandardRowStyles() {
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowTitle, horizontalSizeClass: .regular),
            .body
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowSubtitle, horizontalSizeClass: .regular),
            .footnote
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowMetadata, horizontalSizeClass: .regular),
            .caption
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .sectionHeader, horizontalSizeClass: .regular),
            .subheadline
        )
    }

    func testUnspecifiedWidthUsesRegularStyles() {
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowTitle, horizontalSizeClass: nil),
            .body
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowSubtitle, horizontalSizeClass: nil),
            .footnote
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .rowMetadata, horizontalSizeClass: nil),
            .caption
        )
        XCTAssertEqual(
            AppTypography.textStyle(for: .sectionHeader, horizontalSizeClass: nil),
            .subheadline
        )
    }

    func testDynamicTypeRangesForSizeClasses() {
        XCTAssertEqual(
            AppTypography.dynamicTypeRange(for: .compact).upperBound,
            DynamicTypeSize.accessibility1
        )
        XCTAssertEqual(
            AppTypography.dynamicTypeRange(for: .regular).upperBound,
            DynamicTypeSize.accessibility3
        )
        XCTAssertEqual(
            AppTypography.dynamicTypeRange(for: nil).upperBound,
            DynamicTypeSize.accessibility3
        )
    }

    func testFontConstructionForCompactAndRegular() {
        // rowTitle uses semibold weight
        let compactTitleFont = AppTypography.font(
            for: .rowTitle,
            horizontalSizeClass: .compact
        )
        XCTAssertEqual(
            compactTitleFont,
            Font.system(.subheadline).weight(.semibold)
        )

        let regularTitleFont = AppTypography.font(
            for: .rowTitle,
            horizontalSizeClass: .regular
        )
        XCTAssertEqual(
            regularTitleFont,
            Font.system(.body).weight(.semibold)
        )

        let unspecifiedTitleFont = AppTypography.font(
            for: .rowTitle,
            horizontalSizeClass: nil
        )
        XCTAssertEqual(
            unspecifiedTitleFont,
            Font.system(.body).weight(.semibold)
        )

        // rowSubtitle
        let compactSubtitleFont = AppTypography.font(
            for: .rowSubtitle,
            horizontalSizeClass: .compact
        )
        XCTAssertEqual(compactSubtitleFont, Font.system(.caption))

        let regularSubtitleFont = AppTypography.font(
            for: .rowSubtitle,
            horizontalSizeClass: .regular
        )
        XCTAssertEqual(regularSubtitleFont, Font.system(.footnote))

        // rowMetadata
        let compactMetadataFont = AppTypography.font(
            for: .rowMetadata,
            horizontalSizeClass: .compact
        )
        XCTAssertEqual(compactMetadataFont, Font.system(.caption2))

        let regularMetadataFont = AppTypography.font(
            for: .rowMetadata,
            horizontalSizeClass: .regular
        )
        XCTAssertEqual(regularMetadataFont, Font.system(.caption))

        // sectionHeader
        let compactHeaderFont = AppTypography.font(
            for: .sectionHeader,
            horizontalSizeClass: .compact
        )
        XCTAssertEqual(
            compactHeaderFont,
            Font.system(.subheadline).weight(.semibold)
        )

        let regularHeaderFont = AppTypography.font(
            for: .sectionHeader,
            horizontalSizeClass: .regular
        )
        XCTAssertEqual(
            regularHeaderFont,
            Font.system(.subheadline).weight(.semibold)
        )

        let unspecifiedHeaderFont = AppTypography.font(
            for: .sectionHeader,
            horizontalSizeClass: nil
        )
        XCTAssertEqual(
            unspecifiedHeaderFont,
            Font.system(.subheadline).weight(.semibold)
        )
    }

    @MainActor
    func testAppTypographyViewModifiersRenderInHostingController() {
        let sampleView = VStack {
            Text("Header").appSectionHeader()
            Text("Title").appRowTitle()
            Text("Subtitle").appRowSubtitle()
            Text("Metadata").appRowMetadata()
        }
        .appDynamicTypeRange()

        // Compact environment
        assertViewLoads(
            sampleView.environment(
                \.horizontalSizeClass,
                Optional(UserInterfaceSizeClass.compact)
            )
        )

        // Regular environment
        assertViewLoads(
            sampleView.environment(
                \.horizontalSizeClass,
                Optional(UserInterfaceSizeClass.regular)
            )
        )
    }

    @MainActor
    func testHostRowExpandsForAccessibilityText() throws {
        let host = try Host(
            id: UUID(),
            name: "A host name that needs multiple lines at accessibility sizes",
            hostname: "host.example.com",
            port: 22,
            username: "admin"
        )
        let controller = UIHostingController(
            rootView: HostRow(host: host)
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .dynamicTypeSize(.accessibility5)
        )
        controller.view.bounds = CGRect(x: 0, y: 0, width: 320, height: 600)
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()

        let fittedSize = controller.sizeThatFits(in: CGSize(width: 320, height: 600))
        XCTAssertGreaterThan(fittedSize.height, 44)
    }

    @MainActor
    func testHostRowBoundedByCompactDynamicTypeRange() throws {
        let host = try Host(
            id: UUID(),
            name: "A host name that needs multiple lines at accessibility sizes",
            hostname: "host.example.com",
            port: 22,
            username: "admin"
        )
        let unconstrainedController = UIHostingController(
            rootView: HostRow(host: host)
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .dynamicTypeSize(.accessibility5)
        )
        unconstrainedController.view.bounds = CGRect(x: 0, y: 0, width: 320, height: 600)
        unconstrainedController.loadViewIfNeeded()
        unconstrainedController.view.layoutIfNeeded()
        let unconstrainedHeight = unconstrainedController.sizeThatFits(
            in: CGSize(width: 320, height: 600)
        ).height

        let clampedController = UIHostingController(
            rootView: HostRow(host: host)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
        )
        clampedController.view.bounds = CGRect(x: 0, y: 0, width: 320, height: 600)
        clampedController.loadViewIfNeeded()
        clampedController.view.layoutIfNeeded()
        let clampedHeight = clampedController.sizeThatFits(in: CGSize(width: 320, height: 600))
            .height

        XCTAssertGreaterThan(clampedHeight, 44)
        XCTAssertLessThanOrEqual(clampedHeight, unconstrainedHeight)
    }

    @MainActor
    func testHostRowRendersWithStandardAndAdversarialLongAddress() throws {
        let normalHost = try Host(
            id: UUID(),
            name: "Bastion",
            hostname: "bastion.example.com",
            port: 22,
            username: "admin"
        )
        let longAddressHost = try Host(
            id: UUID(),
            name: "Extreme Node",
            hostname:
                "very-long-subdomain-name-exceeding-compact-screen-width.infrastructure.internal.example.org",
            port: 2222,
            username: "cluster-admin-service-account"
        )

        for host in [normalHost, longAddressHost] {
            let rowView = HostRow(host: host)

            assertViewLoads(
                rowView.environment(
                    \.horizontalSizeClass,
                    Optional(UserInterfaceSizeClass.compact)
                ),
                size: CGSize(width: 320, height: 60)
            )

            assertViewLoads(
                rowView.environment(
                    \.horizontalSizeClass,
                    Optional(UserInterfaceSizeClass.regular)
                ),
                size: CGSize(width: 768, height: 60)
            )
        }
    }

    func testAppControlSizingCompactVsRegularAndUnspecified() {
        XCTAssertTrue(AppControlSizing.isCompact(.compact))
        XCTAssertFalse(AppControlSizing.isCompact(.regular))
        XCTAssertFalse(AppControlSizing.isCompact(nil))

        XCTAssertEqual(AppControlSizing.accessoryKeyMinHeight(for: .compact), 36)
        XCTAssertEqual(AppControlSizing.accessoryKeyMinHeight(for: .regular), 36)
        XCTAssertEqual(AppControlSizing.accessoryKeyMinHeight(for: nil), 36)

        XCTAssertEqual(AppControlSizing.accessoryKeyHorizontalPadding(for: .compact), 7)
        XCTAssertEqual(AppControlSizing.accessoryKeyHorizontalPadding(for: .regular), 10)
        XCTAssertEqual(AppControlSizing.accessoryKeyHorizontalPadding(for: nil), 10)
    }

    @MainActor
    func testAdaptiveControlSizeModifiersRenderInHostingController() {
        let sampleButtons = HStack {
            Button("Primary") {}
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            Button("Secondary") {}
                .buttonStyle(.bordered)
                .appCompactControlSize()
        }

        assertViewLoads(
            sampleButtons.environment(
                \.horizontalSizeClass,
                Optional(UserInterfaceSizeClass.compact)
            ),
            size: CGSize(width: 393, height: 80)
        )
        assertViewLoads(
            sampleButtons.environment(
                \.horizontalSizeClass,
                Optional(UserInterfaceSizeClass.regular)
            ),
            size: CGSize(width: 768, height: 80)
        )

        let inheritedControl = Button("Action") {}
            .buttonStyle(.borderedProminent)
            .appCompactControlSize()
            .controlSize(.large)

        let regularController = assertViewLoads(
            inheritedControl.environment(
                \.horizontalSizeClass,
                Optional(UserInterfaceSizeClass.regular)
            ),
            size: CGSize(width: 300, height: 80)
        )
        let compactController = assertViewLoads(
            inheritedControl.environment(
                \.horizontalSizeClass,
                Optional(UserInterfaceSizeClass.compact)
            ),
            size: CGSize(width: 300, height: 80)
        )

        let regularHeight = regularController.sizeThatFits(
            in: CGSize(width: 300, height: 80)
        ).height
        let compactHeight = compactController.sizeThatFits(
            in: CGSize(width: 300, height: 80)
        ).height
        XCTAssertGreaterThanOrEqual(regularHeight, 44)
        XCTAssertLessThan(compactHeight, regularHeight)
    }

    @MainActor
    func testCompactAccessoryKeycapsScaleAndBreadcrumbsPreserveHitTargets() {
        let escDefault = assertViewLoads(
            AccessoryKeyButton(title: "Esc") {}
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 200, height: 120)
        )
        let escDefaultSize = escDefault.sizeThatFits(in: CGSize(width: 200, height: 120))
        XCTAssertGreaterThanOrEqual(escDefaultSize.width, 44)
        XCTAssertGreaterThanOrEqual(escDefaultSize.height, 36)

        let escAccessible = assertViewLoads(
            AccessoryKeyButton(title: "Esc") {}
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .accessibility3),
            size: CGSize(width: 200, height: 160)
        )
        let escAccessibleSize = escAccessible.sizeThatFits(in: CGSize(width: 200, height: 160))
        XCTAssertGreaterThan(escAccessibleSize.height, escDefaultSize.height)

        let toggleAccessible = assertViewLoads(
            AccessoryToggleKeyButton(title: "Ctrl", isActive: false) {}
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .accessibility3),
            size: CGSize(width: 200, height: 160)
        )
        let toggleAccessibleSize = toggleAccessible.sizeThatFits(
            in: CGSize(width: 200, height: 160)
        )
        XCTAssertGreaterThan(toggleAccessibleSize.height, 36)

        let iconDefault = assertViewLoads(
            AccessoryIconButton(systemImage: "arrow.left") {}
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 200, height: 120)
        )
        let iconDefaultSize = iconDefault.sizeThatFits(in: CGSize(width: 200, height: 120))
        XCTAssertGreaterThanOrEqual(iconDefaultSize.width, 36)
        XCTAssertGreaterThanOrEqual(iconDefaultSize.height, 36)

        let iconAccessible = assertViewLoads(
            AccessoryIconButton(systemImage: "arrow.left") {}
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .accessibility3),
            size: CGSize(width: 200, height: 160)
        )
        let iconAccessibleSize = iconAccessible.sizeThatFits(in: CGSize(width: 200, height: 160))
        XCTAssertGreaterThan(iconAccessibleSize.height, iconDefaultSize.height)

        let breadcrumbs = assertViewLoads(
            BreadcrumbsBarView()
                .environmentObject(AppContainer())
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 393, height: 120)
        )
        let breadcrumbsSize = breadcrumbs.sizeThatFits(in: CGSize(width: 393, height: 120))
        XCTAssertGreaterThanOrEqual(breadcrumbsSize.height, 44)
        XCTAssertLessThanOrEqual(breadcrumbsSize.height, 48)

        let regularBreadcrumbs = assertViewLoads(
            BreadcrumbsBarView()
                .environmentObject(AppContainer())
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.regular))
                .environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 820, height: 120)
        )
        let regularBreadcrumbsSize = regularBreadcrumbs.sizeThatFits(
            in: CGSize(width: 820, height: 120)
        )
        XCTAssertLessThan(breadcrumbsSize.height, regularBreadcrumbsSize.height)
    }

    @MainActor
    func testVoiceRecoveryActionsUseRealStackedButtonGeometryAtAccessibilitySize() throws {
        let container = AppContainer()
        container.selectVoiceProvider(id: AppContainer.appleSpeechProviderID)
        container.voiceErrorMessage = "Voice provider unavailable"
        let compactFrames = VoiceRecoveryActionFrameCapture()
        let compactHosting = hostInWindow(
            VoiceComposer()
                .environmentObject(container)
                .onPreferenceChange(VoiceRecoveryActionFramesKey.self) {
                    compactFrames.frames = $0
                }
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .accessibility1),
            size: CGSize(width: 393, height: 852)
        )
        compactHosting.controller.view.layoutIfNeeded()

        let compactButtons = try voiceRecoveryButtonFrames(from: compactFrames.frames)
        for frame in compactButtons {
            XCTAssertGreaterThanOrEqual(frame.height, 44)
        }
        XCTAssertGreaterThanOrEqual(compactButtons[1].minY, compactButtons[0].maxY - 1)
        XCTAssertGreaterThan(
            min(compactButtons[0].maxX, compactButtons[1].maxX)
                - max(compactButtons[0].minX, compactButtons[1].minX),
            0
        )

        let regularFrames = VoiceRecoveryActionFrameCapture()
        let regularHosting = hostInWindow(
            VoiceComposer()
                .environmentObject(container)
                .onPreferenceChange(VoiceRecoveryActionFramesKey.self) {
                    regularFrames.frames = $0
                }
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.regular))
                .environment(\.dynamicTypeSize, .accessibility3),
            size: CGSize(width: 820, height: 1180)
        )
        regularHosting.controller.view.layoutIfNeeded()

        let regularButtons = try voiceRecoveryButtonFrames(from: regularFrames.frames)
        for frame in regularButtons {
            XCTAssertGreaterThanOrEqual(frame.height, 44)
        }
        XCTAssertGreaterThanOrEqual(regularButtons[1].minX, regularButtons[0].maxX)
        XCTAssertGreaterThan(
            min(regularButtons[0].maxY, regularButtons[1].maxY)
                - max(regularButtons[0].minY, regularButtons[1].minY),
            0
        )
    }

    @MainActor
    func testCompactHitTargetHeightsStayCompactWithoutBorderedBloat() throws {
        func measureButtonFrame<V: View>(
            _ name: String,
            @ViewBuilder _ view: () -> V
        ) -> CGSize {
            let capture = VoiceRecoveryActionFrameCapture()
            let hosting = hostInWindow(
                view()
                    .background {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: VoiceRecoveryActionFramesKey.self,
                                value: [name: proxy.frame(in: .global)]
                            )
                        }
                    }
                    .onPreferenceChange(VoiceRecoveryActionFramesKey.self) {
                        capture.frames = $0
                    },
                size: CGSize(width: 393, height: 200)
            )
            hosting.controller.view.layoutIfNeeded()
            return capture.frames[name]?.size ?? .zero
        }

        // Standard compact bordered / borderedProminent / borderless buttons land in 44...50pt.
        let standardTargets: [(String, CGSize)] = [
            (
                "Send",
                measureButtonFrame("Send") {
                    Button {
                    } label: {
                        Text("Send").appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "Speak",
                measureButtonFrame("Speak") {
                    Button {
                    } label: {
                        Label("Speak", systemImage: "mic").appCompactHitTarget(isCompact: true)
                    }
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "CopyPublicKey",
                measureButtonFrame("CopyPublicKey") {
                    Button {
                    } label: {
                        HStack {
                            Image(systemName: "doc.on.doc")
                            Text("Copy Public Key")
                        }
                        .frame(maxWidth: .infinity)
                        .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "VoiceDone",
                measureButtonFrame("VoiceDone") {
                    Button {
                    } label: {
                        Text("Done").appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "VoiceCancelDownload",
                measureButtonFrame("VoiceCancelDownload") {
                    Button {
                    } label: {
                        Text("Cancel Download")
                            .font(.caption.bold())
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.bordered)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "VoiceDownloadTiny",
                measureButtonFrame("VoiceDownloadTiny") {
                    Button {
                    } label: {
                        Label("Download Whisper Tiny (~75 MB)", systemImage: "arrow.down.circle")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "VoiceUseApple",
                measureButtonFrame("VoiceUseApple") {
                    Button {
                    } label: {
                        Text("Use Apple Speech (On-Device)")
                            .font(.subheadline)
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.bordered)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "VoiceCancelTranscription",
                measureButtonFrame("VoiceCancelTranscription") {
                    Button(role: .cancel) {
                    } label: {
                        Text("Cancel Transcription")
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.bordered)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "VoicePreviewSendCommand",
                measureButtonFrame("VoicePreviewSendCommand") {
                    Button {
                    } label: {
                        Label("Send Command", systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "EmptyStateAddIdentity",
                measureButtonFrame("EmptyStateAddIdentity") {
                    Button {
                    } label: {
                        Label("Add Identity", systemImage: "plus")
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "HerdrOutputErrorRetry",
                measureButtonFrame("HerdrOutputErrorRetry") {
                    Button {
                    } label: {
                        Text("Retry")
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.bordered)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "HerdrCardActionOutput",
                measureButtonFrame("HerdrCardActionOutput") {
                    Button {
                    } label: {
                        Label("Output", systemImage: "text.alignleft")
                            .font(Font.caption2.weight(.medium))
                            .lineLimit(1)
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.bordered)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "RetryableTransferRetry",
                measureButtonFrame("RetryableTransferRetry") {
                    Button {
                    } label: {
                        Text("Retry")
                            .font(.caption)
                            .appCompactHitTarget(isCompact: true, bordered: true)
                    }
                    .buttonStyle(.bordered)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
        ]

        for (name, size) in standardTargets {
            XCTAssertGreaterThanOrEqual(size.height, 44, "\(name) fell below 44pt")
            XCTAssertLessThanOrEqual(size.height, 50, "\(name) exceeded 50pt bloat cap")
        }

        // Borderless/plain compact standalone controls hit 44pt without bordered chrome bloat.
        let borderlessTargets: [(String, CGSize)] = [
            (
                "VoicePreviewRerecord",
                measureButtonFrame("VoicePreviewRerecord") {
                    Button {
                    } label: {
                        Label("Re-record", systemImage: "arrow.counterclockwise")
                            .font(.caption)
                            .appCompactHitTarget(isCompact: true)
                    }
                    .buttonStyle(.plain)
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
            (
                "ReconnectBannerRetry",
                measureButtonFrame("ReconnectBannerRetry") {
                    Button {
                    } label: {
                        Text("Retry")
                            .appCompactHitTarget(isCompact: true)
                    }
                    .font(.caption.bold())
                    .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                    .environment(\.dynamicTypeSize, .large)
                }
            ),
        ]

        for (name, size) in borderlessTargets {
            XCTAssertEqual(size.height, 44, accuracy: 0.5, "\(name) did not hit 44pt")
        }

        // Breadcrumb bordered / borderless buttons land in 36...42pt.
        let arrowUpSize = measureButtonFrame("BreadcrumbArrowUp") {
            Button {
            } label: {
                Image(systemName: "arrow.up")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .appCompactHitTarget(
                        isCompact: true,
                        minWidth: 36,
                        minHeight: 36,
                        bordered: true
                    )
            }
            .buttonStyle(.bordered)
            .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
            .environment(\.dynamicTypeSize, .large)
        }
        XCTAssertGreaterThanOrEqual(arrowUpSize.width, 44)
        XCTAssertGreaterThanOrEqual(arrowUpSize.height, 36)
        XCTAssertLessThanOrEqual(arrowUpSize.height, 42)

        let activeBreadcrumbSize = measureButtonFrame("BreadcrumbActive") {
            Button {
            } label: {
                Text("subdir")
                    .font(.footnote)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .appCompactHitTarget(isCompact: true, minHeight: 36, bordered: true)
            }
            .buttonStyle(.borderedProminent)
            .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
            .environment(\.dynamicTypeSize, .large)
        }
        XCTAssertGreaterThanOrEqual(activeBreadcrumbSize.height, 36)
        XCTAssertLessThanOrEqual(activeBreadcrumbSize.height, 42)

        let inactiveBreadcrumbSize = measureButtonFrame("BreadcrumbInactive") {
            Button {
            } label: {
                Text("subdir")
                    .font(.footnote)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .appCompactHitTarget(isCompact: true, minHeight: 36, bordered: false)
            }
            .buttonStyle(.borderless)
            .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
            .environment(\.dynamicTypeSize, .large)
        }
        XCTAssertGreaterThanOrEqual(inactiveBreadcrumbSize.height, 36)
        XCTAssertLessThanOrEqual(inactiveBreadcrumbSize.height, 42)

        // Regular layout remains unchanged when isCompact is false.
        let regularSendSize = measureButtonFrame("RegularSend") {
            Button {
            } label: {
                Text("Send").appCompactHitTarget(isCompact: false, bordered: true)
            }
            .buttonStyle(.borderedProminent)
            .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.regular))
            .environment(\.dynamicTypeSize, .large)
        }
        XCTAssertLessThan(regularSendSize.height, 40)

        let regularRerecordSize = measureButtonFrame("RegularRerecord") {
            Button {
            } label: {
                Label("Re-record", systemImage: "arrow.counterclockwise")
                    .font(.caption)
                    .appCompactHitTarget(isCompact: false)
            }
            .buttonStyle(.plain)
            .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.regular))
            .environment(\.dynamicTypeSize, .large)
        }
        XCTAssertLessThan(regularRerecordSize.height, 25)

        // Real VoiceComposer recovery buttons at default Dynamic Type:
        // compact stays in 44...50pt; regular stays identical to main (< 44pt).
        let container = AppContainer()
        container.selectVoiceProvider(id: AppContainer.appleSpeechProviderID)
        container.voiceErrorMessage = "Voice provider unavailable"

        let compactDefaultFrames = VoiceRecoveryActionFrameCapture()
        let compactDefaultHosting = hostInWindow(
            VoiceComposer()
                .environmentObject(container)
                .onPreferenceChange(VoiceRecoveryActionFramesKey.self) {
                    compactDefaultFrames.frames = $0
                }
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.compact))
                .environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 393, height: 852)
        )
        compactDefaultHosting.controller.view.layoutIfNeeded()
        for frame in try voiceRecoveryButtonFrames(from: compactDefaultFrames.frames) {
            XCTAssertGreaterThanOrEqual(frame.height, 44)
            XCTAssertLessThanOrEqual(frame.height, 50)
        }

        let regularDefaultFrames = VoiceRecoveryActionFrameCapture()
        let regularDefaultHosting = hostInWindow(
            VoiceComposer()
                .environmentObject(container)
                .onPreferenceChange(VoiceRecoveryActionFramesKey.self) {
                    regularDefaultFrames.frames = $0
                }
                .environment(\.horizontalSizeClass, Optional(UserInterfaceSizeClass.regular))
                .environment(\.dynamicTypeSize, .large),
            size: CGSize(width: 820, height: 1180)
        )
        regularDefaultHosting.controller.view.layoutIfNeeded()
        for frame in try voiceRecoveryButtonFrames(from: regularDefaultFrames.frames) {
            XCTAssertLessThan(frame.height, 44)
        }
    }

    private func voiceRecoveryButtonFrames(from frames: [String: CGRect]) throws -> [CGRect] {
        try [
            "switch-to-apple-speech-error-button",
            "open-voice-settings-button",
        ].map { identifier in
            try XCTUnwrap(frames[identifier], "Missing real Voice recovery button: \(identifier)")
        }
    }
}
