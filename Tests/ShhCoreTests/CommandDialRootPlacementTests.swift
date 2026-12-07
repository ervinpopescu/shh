import XCTest

@testable import ShhCore

final class CommandDialRootPlacementTests: XCTestCase {
    func testNavigableRootsReserveFutureBackHubFootprint() throws {
        let model = CommandDialModel(connected: true)
        let navigableCounts = descendants(of: model.roots)
            .filter { !$0.children.isEmpty }
            .map { $0.children.count }
            .sorted()
        XCTAssertEqual(navigableCounts, [1, 1, 2, 3, 3, 4, 4])

        let cases: [(CGSize, DialLayoutInsets, CGPoint)] = [
            (
                CGSize(width: 393, height: 500), DialLayoutInsets(top: 50, bottom: 8),
                CGPoint(x: 346, y: 454)
            ),
            (
                CGSize(width: 568, height: 212), DialLayoutInsets(top: 101),
                CGPoint(x: 521, y: 174)
            ),
            (
                CGSize(width: 1024, height: 768), DialLayoutInsets(top: 50, bottom: 20),
                CGPoint(x: 977, y: 710)
            ),
        ]

        for placement in CommandDialPlacement.allCases {
            for (bounds, insets, center) in cases {
                let root = DialRadialLayout.cornerFitting(
                    center: mirroredCenter(center, for: placement, in: bounds),
                    preferredRadius: 112, minimumRadius: 0, itemRadius: 35,
                    itemSize: CGSize(width: 44, height: 44), count: model.roots.count,
                    placement: placement, bounds: bounds, safeAreaInsets: insets,
                    requireSeparatedTargets: false)
                XCTAssertTrue(
                    root.fits(
                        in: bounds, safeAreaInsets: insets, hubRadius: 35,
                        requireSeparatedTargets: false),
                    "root targets must reserve the future Back hub: \(placement) \(bounds) \(insets)"
                )
                XCTAssertTrue(
                    root.positions.allSatisfy { point in
                        point.x >= insets.leading + 35
                            && point.x <= bounds.width - insets.trailing - 35
                            && point.y >= insets.top + 35
                            && point.y <= bounds.height - insets.bottom - 35
                    })
                XCTAssertTrue(
                    root.positions.allSatisfy { point in
                        let rectangle = CGRect(
                            x: point.x - 22, y: point.y - 22, width: 44, height: 44)
                        return rectangle.minX >= insets.leading
                            && rectangle.maxX <= bounds.width - insets.trailing
                            && rectangle.minY >= insets.top
                            && rectangle.maxY <= bounds.height - insets.bottom
                    })
            }
        }
    }

    func testNavigableNestedGroupCountsReserveBackHubSpaceOnPad() throws {
        let model = CommandDialModel(connected: true)
        let nestedCounts = descendants(of: model.roots)
            .filter { !$0.children.isEmpty }
            .map { $0.children.count }
            .sorted()
        let bounds = CGSize(width: 1024, height: 768)
        let insets = DialLayoutInsets(top: 50, bottom: 20)
        let parent = CGPoint(x: 700, y: 620)

        for placement in CommandDialPlacement.allCases {
            for count in nestedCounts {
                let child = DialRadialLayout.inwardFan(
                    center: mirroredCenter(parent, for: placement, in: bounds),
                    preferredRadius: 142, itemRadius: 35,
                    itemSize: CGSize(width: 44, height: 44), count: count,
                    placement: placement, bounds: bounds, safeAreaInsets: insets,
                    requireSeparatedTargets: false)
                XCTAssertTrue(
                    child.fits(
                        in: bounds, safeAreaInsets: insets, hubRadius: 35,
                        requireSeparatedTargets: false),
                    "nested targets must reserve the future Back hub: count \(count)")
            }
        }
    }

    func testEveryNavigablePathUsesSeparatedHeightAwareFans() throws {
        let model = CommandDialModel(connected: true)
        let cases = [
            LayoutCase(
                bounds: CGSize(width: 393, height: 500),
                insets: DialLayoutInsets(top: 50, bottom: 8),
                center: CGPoint(x: 346, y: 454), itemSize: CGSize(width: 44, height: 44)),
            LayoutCase(
                bounds: CGSize(width: 568, height: 212), insets: DialLayoutInsets(top: 101),
                center: CGPoint(x: 521, y: 174), itemSize: CGSize(width: 44, height: 44)),
            LayoutCase(
                bounds: CGSize(width: 1024, height: 768),
                insets: DialLayoutInsets(top: 50, bottom: 20),
                center: CGPoint(x: 977, y: 710), itemSize: CGSize(width: 124, height: 80)),
            LayoutCase(
                bounds: CGSize(width: 1024, height: 768),
                insets: DialLayoutInsets(top: 101, bottom: 20),
                center: CGPoint(x: 977, y: 710), itemSize: CGSize(width: 124, height: 80)),
        ]

        for placement in CommandDialPlacement.allCases {
            for layoutCase in cases {
                let root = DialRadialLayout.cornerFitting(
                    center: mirroredCenter(
                        layoutCase.center, for: placement, in: layoutCase.bounds),
                    preferredRadius: 142, minimumRadius: 0, itemRadius: 35,
                    itemSize: layoutCase.itemSize, count: model.roots.count,
                    placement: placement, bounds: layoutCase.bounds,
                    safeAreaInsets: layoutCase.insets,
                    requireSeparatedTargets: true)
                try assertValidHierarchy(
                    nodes: model.roots, layout: root, itemSize: layoutCase.itemSize,
                    placement: placement, bounds: layoutCase.bounds, insets: layoutCase.insets)
            }
        }
    }

    func testRegularMirroredFansReflectRectanglesAndAnchors() throws {
        let bounds = CGSize(width: 1024, height: 1366)
        let insets = DialLayoutInsets(top: 66, bottom: 20)
        let leading = DialRadialLayout.cornerFitting(
            center: CGPoint(x: 52, y: 1290), preferredRadius: 330, minimumRadius: 0,
            itemRadius: 40, itemSize: CGSize(width: 124, height: 80), count: 4,
            placement: .leading, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        let trailing = DialRadialLayout.cornerFitting(
            center: CGPoint(x: 972, y: 1290), preferredRadius: 330, minimumRadius: 0,
            itemRadius: 40, itemSize: CGSize(width: 124, height: 80), count: 4,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)

        XCTAssertEqual(leading.center.x + trailing.center.x, bounds.width, accuracy: 0.000001)
        XCTAssertEqual(leading.center.y, trailing.center.y, accuracy: 0.000001)
        XCTAssertEqual(leading.orbitRadius, trailing.orbitRadius, accuracy: 0.000001)
        XCTAssertTrue(leading.fits(in: bounds, safeAreaInsets: insets, hubRadius: 40))
        XCTAssertTrue(trailing.fits(in: bounds, safeAreaInsets: insets, hubRadius: 40))
        XCTAssertTrue(leading.hasSeparatedTargets(hubRadius: 40))
        XCTAssertTrue(trailing.hasSeparatedTargets(hubRadius: 40))
        for (leadingPoint, trailingPoint) in zip(leading.positions, trailing.positions) {
            XCTAssertEqual(leadingPoint.x + trailingPoint.x, bounds.width, accuracy: 0.000001)
            XCTAssertEqual(leadingPoint.y, trailingPoint.y, accuracy: 0.000001)
        }
        for index in leading.positions.indices {
            let leadingRect = try XCTUnwrap(leading.targetRect(at: index))
            let trailingRect = try XCTUnwrap(trailing.targetRect(at: index))
            XCTAssertEqual(leadingRect.minX + trailingRect.maxX, bounds.width, accuracy: 0.000001)
            XCTAssertEqual(leadingRect.minY, trailingRect.minY, accuracy: 0.000001)
        }
    }

    func testRoomyFansKeepCurvedAngularSilhouetteWhileTightFansStayBounded() {
        let roomyBounds = CGSize(width: 1024, height: 768)
        let roomyInsets = DialLayoutInsets(top: 50, bottom: 20)
        let roomyCenters = [
            CGPoint(x: 700, y: 620), CGPoint(x: roomyBounds.width - 700, y: 620),
        ]
        for center in roomyCenters {
            let layout = DialRadialLayout.inwardFan(
                center: center, preferredRadius: 142, itemRadius: 35,
                itemSize: CGSize(width: 44, height: 44), count: 4,
                placement: center.x > roomyBounds.width / 2 ? .trailing : .leading,
                bounds: roomyBounds, safeAreaInsets: roomyInsets,
                requireSeparatedTargets: true)
            let verticalSpread = layout.positions.map(\.y).max()! - layout.positions.map(\.y).min()!
            XCTAssertGreaterThan(verticalSpread, 22)
            XCTAssertTrue(
                layout.fits(in: roomyBounds, safeAreaInsets: roomyInsets, hubRadius: 35))
        }

        let tightBounds = CGSize(width: 568, height: 212)
        let tight = DialRadialLayout.cornerFitting(
            center: CGPoint(x: 521, y: 174), preferredRadius: 142, minimumRadius: 0,
            itemRadius: 35, itemSize: CGSize(width: 44, height: 44), count: 4,
            placement: .trailing, bounds: tightBounds,
            safeAreaInsets: DialLayoutInsets(top: 101), requireSeparatedTargets: true)
        XCTAssertTrue(
            tight.fits(
                in: tightBounds, safeAreaInsets: DialLayoutInsets(top: 101), hubRadius: 35))
        XCTAssertTrue(tight.hasSeparatedTargets(hubRadius: 35))
    }

    func testUniformRadialOrbitAcrossPortraitLandscapePadAndCompactKeyboardViewports() throws {
        let model = CommandDialModel(connected: true)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let navigate = try XCTUnwrap(input.children.first { $0.id == "input.navigate" })
        let cursor = try XCTUnwrap(navigate.children.first { $0.id == "input.navigate.cursor" })

        let cornerCases: [(String, CGSize, DialLayoutInsets, CGFloat, CGSize)] = [
            (
                "iPhone portrait", CGSize(width: 393, height: 653),
                DialLayoutInsets(top: 50), 35, CGSize(width: 76, height: 64)
            ),
            (
                "iPhone portrait keyboard", CGSize(width: 402, height: 379),
                DialLayoutInsets(top: 50, bottom: 7), 35, CGSize(width: 76, height: 64)
            ),
            (
                "iPhone landscape", CGSize(width: 852, height: 393),
                DialLayoutInsets(top: 50, bottom: 21), 35, CGSize(width: 76, height: 64)
            ),
            (
                "iPad landscape", CGSize(width: 1024, height: 768),
                DialLayoutInsets(top: 50, bottom: 20), 40, CGSize(width: 88, height: 72)
            ),
            (
                "iPad portrait", CGSize(width: 1024, height: 1366),
                DialLayoutInsets(top: 66, bottom: 20), 40, CGSize(width: 88, height: 72)
            ),
        ]

        for (label, bounds, insets, hubRadius, itemSize) in cornerCases {
            for placement in CommandDialPlacement.allCases {
                let centerX =
                    placement == .leading
                    ? insets.leading + hubRadius + 12
                    : bounds.width - insets.trailing - hubRadius - 12
                let center = CGPoint(
                    x: centerX, y: bounds.height - insets.bottom - hubRadius - 16)
                let root = DialRadialLayout.cornerFitting(
                    center: center,
                    preferredRadius: hubRadius == 40
                        ? 330 : min(254, max(112, bounds.height * 0.27)),
                    minimumRadius: 0, itemRadius: hubRadius, itemSize: itemSize,
                    count: model.roots.count, placement: placement, bounds: bounds,
                    safeAreaInsets: insets, requireSeparatedTargets: true)
                try assertUniformRadialOrbit(
                    root, bounds: bounds, insets: insets, hubRadius: hubRadius,
                    named: "\(label) \(placement) root")

                let inputPoint = try XCTUnwrap(root.point(at: 0))
                let inputLayout = DialRadialLayout.inwardFan(
                    center: inputPoint,
                    preferredRadius: min(142, max(78, bounds.height * 0.2)),
                    itemRadius: hubRadius, itemSize: itemSize,
                    count: input.children.count, placement: placement, bounds: bounds,
                    safeAreaInsets: insets, requireSeparatedTargets: true)
                try assertUniformRadialOrbit(
                    inputLayout, bounds: bounds, insets: insets, hubRadius: hubRadius,
                    named: "\(label) \(placement) Input")

                let navPoint = try XCTUnwrap(inputLayout.point(at: 0))
                let navLayout = DialRadialLayout.inwardFan(
                    center: navPoint,
                    preferredRadius: min(142, max(78, bounds.height * 0.2)),
                    itemRadius: hubRadius, itemSize: itemSize,
                    count: navigate.children.count, placement: placement, bounds: bounds,
                    safeAreaInsets: insets, requireSeparatedTargets: true)
                try assertUniformRadialOrbit(
                    navLayout, bounds: bounds, insets: insets, hubRadius: hubRadius,
                    named: "\(label) \(placement) Navigate")

                let cursorPoint = try XCTUnwrap(navLayout.point(at: 0))
                let cursorLayout = DialRadialLayout.inwardFan(
                    center: cursorPoint,
                    preferredRadius: min(142, max(78, bounds.height * 0.2)),
                    itemRadius: hubRadius, itemSize: itemSize,
                    count: cursor.children.count, placement: placement, bounds: bounds,
                    safeAreaInsets: insets, requireSeparatedTargets: true)
                try assertUniformRadialOrbit(
                    cursorLayout, bounds: bounds, insets: insets, hubRadius: hubRadius,
                    named: "\(label) \(placement) Cursor")
            }
        }

        // Native landscape layout: 852x393pt surface, 50pt header clearance,
        // 21pt bottom safe area, and the production compact hub center (805, 321).
        let landscapeBounds = CGSize(width: 852, height: 393)
        let landscapeInsets = DialLayoutInsets(top: 50, bottom: 21)
        let landscapeCenter = CGPoint(x: 805, y: 321)
        let landscapeRoot = DialRadialLayout.cornerFitting(
            center: landscapeCenter, preferredRadius: 112, minimumRadius: 0, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: model.roots.count,
            placement: .trailing, bounds: landscapeBounds, safeAreaInsets: landscapeInsets,
            requireSeparatedTargets: true)
        try assertUniformRadialOrbit(
            landscapeRoot, bounds: landscapeBounds, insets: landscapeInsets,
            hubRadius: 35, named: "native landscape root")
        let landscapeInputIndex = try XCTUnwrap(model.roots.firstIndex { $0.id == input.id })
        let landscapeInputCenter = try XCTUnwrap(landscapeRoot.point(at: landscapeInputIndex))
        let landscapeInput = DialRadialLayout.inwardFan(
            center: landscapeInputCenter, preferredRadius: 78, itemRadius: 35,
            itemSize: CGSize(width: 64, height: 54), count: input.children.count,
            placement: .trailing, bounds: landscapeBounds, safeAreaInsets: landscapeInsets,
            requireSeparatedTargets: true)
        try assertUniformRadialOrbit(
            landscapeInput, bounds: landscapeBounds, insets: landscapeInsets,
            hubRadius: 35, named: "native landscape Input")
        let landscapeNavigateCenter = try XCTUnwrap(landscapeInput.point(at: 0))
        let landscapeNavigate = DialRadialLayout.inwardFan(
            center: landscapeNavigateCenter, preferredRadius: 78, itemRadius: 35,
            itemSize: CGSize(width: 64, height: 54), count: navigate.children.count,
            placement: .trailing, bounds: landscapeBounds, safeAreaInsets: landscapeInsets,
            requireSeparatedTargets: true)
        try assertUniformRadialOrbit(
            landscapeNavigate, bounds: landscapeBounds, insets: landscapeInsets,
            hubRadius: 35, named: "native landscape Navigate")
        let landscapeCursorCenter = try XCTUnwrap(landscapeNavigate.point(at: 0))
        let landscapeCursor = DialRadialLayout.inwardFan(
            center: landscapeCursorCenter, preferredRadius: 78, itemRadius: 35,
            itemSize: CGSize(width: 44, height: 44), count: cursor.children.count,
            placement: .trailing, bounds: landscapeBounds, safeAreaInsets: landscapeInsets,
            requireSeparatedTargets: true)
        try assertUniformRadialOrbit(
            landscapeCursor, bounds: landscapeBounds, insets: landscapeInsets,
            hubRadius: 35, named: "native landscape Cursor")
    }

    func testLandscapeLeafFanFormsUniformNonCollinearArcWhileGroupFanReservesHubMargin() throws {
        let bounds = CGSize(width: 750, height: 177)
        let insets = DialLayoutInsets(top: 50)
        let center = CGPoint(x: 471, y: 96)
        let itemRadius: CGFloat = 35
        let itemSize = CGSize(width: 44, height: 44)

        let leafLayout = DialRadialLayout.inwardFan(
            center: center, preferredRadius: 78, itemRadius: itemRadius,
            itemSize: itemSize, count: 4, placement: .trailing,
            bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true, targetsBecomeHubs: false)
        XCTAssertTrue(
            leafLayout.fits(
                in: bounds, safeAreaInsets: insets, hubRadius: itemRadius,
                requireSeparatedTargets: true, targetsBecomeHubs: false))
        XCTAssertTrue(leafLayout.hasSeparatedTargets(hubRadius: itemRadius))
        XCTAssertEqual(leafLayout.positions.count, 4)

        let distances = leafLayout.positions.map {
            hypot($0.x - center.x, $0.y - center.y)
        }
        let maxDistance = try XCTUnwrap(distances.max())
        let minDistance = try XCTUnwrap(distances.min())
        XCTAssertLessThanOrEqual(maxDistance - minDistance, 0.5)

        let first = leafLayout.positions[0]
        let last = leafLayout.positions[3]
        let chordLength = hypot(last.x - first.x, last.y - first.y)
        XCTAssertGreaterThan(chordLength, 1)
        var maxLineDeviation: CGFloat = 0
        for point in leafLayout.positions.dropFirst().dropLast() {
            let area = abs(
                (last.x - first.x) * (point.y - first.y)
                    - (last.y - first.y) * (point.x - first.x))
            maxLineDeviation = max(maxLineDeviation, area / chordLength)
        }
        XCTAssertGreaterThan(maxLineDeviation, 10)

        let groupLayout = DialRadialLayout.inwardFan(
            center: center, preferredRadius: 78, itemRadius: itemRadius,
            itemSize: itemSize, count: 4, placement: .trailing,
            bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true, targetsBecomeHubs: true)
        XCTAssertTrue(
            groupLayout.fits(
                in: bounds, safeAreaInsets: insets, hubRadius: itemRadius,
                requireSeparatedTargets: true, targetsBecomeHubs: true))
        XCTAssertTrue(groupLayout.hasSeparatedTargets(hubRadius: itemRadius))
        XCTAssertTrue(
            groupLayout.positions.allSatisfy { point in
                point.x >= insets.leading + itemRadius
                    && point.x <= bounds.width - insets.trailing - itemRadius
                    && point.y >= insets.top + itemRadius
                    && point.y <= bounds.height - insets.bottom - itemRadius
            })
    }

    private func assertUniformRadialOrbit(
        _ layout: DialRadialLayout, bounds: CGSize, insets: DialLayoutInsets,
        hubRadius: CGFloat, named: String
    ) throws {
        XCTAssertGreaterThanOrEqual(layout.itemSize.width, 44, named)
        XCTAssertGreaterThanOrEqual(layout.itemSize.height, 44, named)
        XCTAssertTrue(
            layout.fits(in: bounds, safeAreaInsets: insets, hubRadius: hubRadius),
            "must fit inside bounds without overlap: \(named) \(layout)")
        XCTAssertTrue(
            layout.hasSeparatedTargets(hubRadius: hubRadius),
            "targets must not overlap each other or hub: \(named) \(layout)")
        let radii = layout.positions.map {
            hypot($0.x - layout.center.x, $0.y - layout.center.y)
        }
        let spread = (radii.max() ?? 0) - (radii.min() ?? 0)
        XCTAssertLessThanOrEqual(
            spread, 1.5,
            "spokes must share one uniform radial orbit for \(named): radii=\(radii)")
    }

    private func assertValidHierarchy(
        nodes: [DialNode], layout: DialRadialLayout, itemSize: CGSize,
        placement: CommandDialPlacement, bounds: CGSize, insets: DialLayoutInsets
    ) throws {
        XCTAssertEqual(layout.positions.count, nodes.count)
        XCTAssertTrue(
            layout.fits(
                in: bounds, safeAreaInsets: insets, hubRadius: 35,
                requireSeparatedTargets: true),
            "invalid fan center \(layout.center), count \(nodes.count), bounds \(bounds), top \(insets.top), points \(layout.positions)"
        )
        XCTAssertTrue(
            layout.hasSeparatedTargets(hubRadius: 35),
            "overlapping fan center \(layout.center), count \(nodes.count), points \(layout.positions)"
        )
        let hub = CGRect(
            x: layout.center.x - 35, y: layout.center.y - 35, width: 70, height: 70)
        XCTAssertTrue(
            layout.positions.indices.allSatisfy { index in
                guard let rectangle = layout.targetRect(at: index) else { return false }
                return !rectangle.intersects(hub)
            },
            "card intersects the future 70x70 Back hub at \(layout.center)"
        )
        for (index, node) in nodes.enumerated() where !node.children.isEmpty {
            let parent = try XCTUnwrap(layout.point(at: index))
            let child = DialRadialLayout.inwardFan(
                center: parent, preferredRadius: 142, itemRadius: 35,
                itemSize: itemSize, count: node.children.count,
                placement: placement, bounds: bounds, safeAreaInsets: insets,
                requireSeparatedTargets: true)
            try assertValidHierarchy(
                nodes: node.children, layout: child, itemSize: itemSize,
                placement: placement, bounds: bounds, insets: insets)
        }
    }

    private struct LayoutCase {
        let bounds: CGSize
        let insets: DialLayoutInsets
        let center: CGPoint
        let itemSize: CGSize
    }

    private func mirroredCenter(
        _ center: CGPoint,
        for placement: CommandDialPlacement,
        in bounds: CGSize
    ) -> CGPoint {
        placement == .trailing ? center : CGPoint(x: bounds.width - center.x, y: center.y)
    }

    private func descendants(of nodes: [DialNode]) -> [DialNode] {
        nodes.flatMap { [$0] + descendants(of: $0.children) }
    }
}
