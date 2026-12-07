import XCTest

@testable import ShhCore

// swiftlint:disable:next type_body_length
final class CommandDialTests: XCTestCase {
    func testHierarchyUsesSparseIntentOrientedRootsAndStableLeafIDs() throws {
        let model = CommandDialModel()
        XCTAssertEqual(
            model.roots.map(\.id), ["root.input", "root.session", "root.saved", "root.share"])

        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        XCTAssertEqual(
            input.children.map(\.id), ["input.navigate", "input.keyboard", "input.dictate"])

        let navigation = try XCTUnwrap(input.children.first { $0.id == "input.navigate" })
        XCTAssertEqual(
            navigation.children.map(\.id),
            [
                "input.navigate.cursor", "input.navigate.complete", "input.navigate.control",
            ])
        XCTAssertEqual(
            descendants(of: navigation).first { $0.id == "key.escape" }?.action, .commonKey(.escape)
        )
        XCTAssertEqual(
            descendants(of: navigation).first { $0.id == "key.enter" }?.action, .commonKey(.enter))
    }

    func testNavigationBackDismissAndDisabledNodes() throws {
        let disconnected = CommandDialModel(connected: false)
        var state = CommandDialNavigation()
        state.open()

        let session = try XCTUnwrap(disconnected.roots.first { $0.id == "root.session" })
        XCTAssertFalse(session.isEnabled)
        state.enter(session)
        XCTAssertTrue(state.path.isEmpty)

        let input = try XCTUnwrap(disconnected.roots.first { $0.id == "root.input" })
        XCTAssertTrue(
            input.isEnabled, "The local keyboard action remains useful while disconnected")
        state.enter(input)
        XCTAssertEqual(state.path, ["root.input"])
        state.back()
        XCTAssertTrue(state.path.isEmpty)
        state.dismiss()
        XCTAssertFalse(state.isOpen)
    }

    func testActivationDistinguishesNavigationDispatchAndIgnoredActions() throws {
        let model = CommandDialModel(connected: false)
        var state = CommandDialNavigation(isOpen: true)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let keyboard = try XCTUnwrap(input.children.first { $0.id == "input.keyboard" })
        let navigate = try XCTUnwrap(input.children.first { $0.id == "input.navigate" })

        XCTAssertEqual(state.activate(input), .navigated(nodeID: "root.input"))
        XCTAssertEqual(state.path, ["root.input"])
        XCTAssertEqual(state.activate(keyboard), .dispatch(.keyboard))
        XCTAssertEqual(state.activate(navigate), .ignored)
        XCTAssertEqual(state.path, ["root.input"])
    }

    func testSavedRootAvailabilityFollowsEnabledChildrenAcrossConnectionState() throws {
        let emptySaved = try XCTUnwrap(
            CommandDialModel(connected: true).roots.first { $0.id == "root.saved" })
        XCTAssertEqual(emptySaved.availability, .unavailable(reason: "No saved commands"))

        let snippet = DialSnippetDescriptor(
            id: UUID(), name: "Saved command", preview: "echo hello")
        let disconnected = CommandDialModel(snippets: [snippet], connected: false)
        let unavailableSaved = try XCTUnwrap(
            disconnected.roots.first { $0.id == "root.saved" })

        XCTAssertFalse(unavailableSaved.children.contains(where: \.isEnabled))
        XCTAssertEqual(
            unavailableSaved.availability, .unavailable(reason: "Connect to a host"))
        var disconnectedNavigation = CommandDialNavigation(isOpen: true)
        XCTAssertEqual(disconnectedNavigation.activate(unavailableSaved), .ignored)
        XCTAssertTrue(disconnectedNavigation.path.isEmpty)

        let connected = CommandDialModel(snippets: [snippet], connected: true)
        let availableSaved = try XCTUnwrap(connected.roots.first { $0.id == "root.saved" })
        XCTAssertTrue(availableSaved.children.contains(where: \.isEnabled))
        XCTAssertTrue(availableSaved.isEnabled)
        var connectedNavigation = CommandDialNavigation(isOpen: true)
        XCTAssertEqual(
            connectedNavigation.activate(availableSaved), .navigated(nodeID: "root.saved"))
        XCTAssertEqual(connectedNavigation.path, ["root.saved"])
    }

    func testRadialLayoutPlacesItemsOnOneOrbitAndMapsPolarSectors() throws {
        let layout = DialRadialLayout(
            center: CGPoint(x: 180, y: 420), orbitRadius: 140, itemRadius: 30,
            startAngle: 0, endAngle: -.pi, count: 5
        )
        XCTAssertEqual(layout.positions.count, 5)
        XCTAssertEqual(layout.positions[0].x, 320, accuracy: 0.001)
        XCTAssertEqual(layout.positions[0].y, 420, accuracy: 0.001)
        XCTAssertEqual(layout.positions[2].x, 180, accuracy: 0.001)
        XCTAssertEqual(layout.positions[2].y, 280, accuracy: 0.001)
        XCTAssertEqual(layout.index(at: layout.positions[3]), 3)
        XCTAssertNil(layout.index(at: layout.center))
        XCTAssertNil(layout.index(at: CGPoint(x: 180, y: 500)))
    }

    func testRadialSwipeCrossingsNavigateOnlyAtLevelBoundaries() throws {
        for placement in CommandDialPlacement.allCases {
            let layout = DialRadialLayout.corner(
                center: CGPoint(x: 200, y: 500), radius: 150, itemRadius: 38,
                count: 3, placement: placement)
            let group = try XCTUnwrap(layout.point(at: 1))
            let dx = group.x - layout.center.x
            let dy = group.y - layout.center.y
            let outside = CGPoint(
                x: layout.center.x + dx * 1.4,
                y: layout.center.y + dy * 1.4)
            let inside = CGPoint(
                x: layout.center.x + dx * 0.2,
                y: layout.center.y + dy * 0.2)
            XCTAssertEqual(
                layout.levelTransition(
                    from: group, to: outside, selectedGroup: true, hasParent: false), .enter)
            XCTAssertNil(
                layout.levelTransition(
                    from: group, to: outside, selectedGroup: false, hasParent: false))
            XCTAssertEqual(
                layout.levelTransition(
                    from: group, to: inside, selectedGroup: false, hasParent: true), .back)
            XCTAssertNil(
                layout.levelTransition(
                    from: group, to: inside, selectedGroup: false, hasParent: false))
            XCTAssertNil(
                layout.levelTransition(
                    from: group, to: layout.center, selectedGroup: true, hasParent: false))
        }
    }

    func testContinuousDragSelectsParentThenChildAndDispatchesOnlyOnRelease() throws {
        let model = CommandDialModel(connected: true)
        let inner = DialRadialLayout.corner(
            center: CGPoint(x: 320, y: 720), radius: 145, itemRadius: 38,
            count: model.roots.count, placement: .trailing)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let outer = DialRadialLayout.corner(
            center: inner.center, radius: 245, itemRadius: 38,
            count: input.children.count, placement: .trailing)
        var drag = CommandDialDrag()
        let parentPoint = try XCTUnwrap(inner.point(at: 0))
        drag.update(at: parentPoint, inner: inner, outer: outer, nodes: model.roots)
        XCTAssertEqual(drag.parentID, input.id)
        XCTAssertNil(drag.childID)
        XCTAssertEqual(
            drag.releasedNode(at: parentPoint, inner: inner, outer: outer, nodes: model.roots)?.id,
            input.id)

        let childPoint = try XCTUnwrap(outer.point(at: 1))
        drag.update(at: childPoint, inner: inner, outer: outer, nodes: model.roots)
        XCTAssertEqual(drag.childID, "input.keyboard")
        let child = try XCTUnwrap(
            drag.releasedNode(
                at: childPoint, inner: inner, outer: outer, nodes: model.roots))
        var navigation = CommandDialNavigation(isOpen: true)
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertEqual(navigation.activate(child), .dispatch(.keyboard))
        XCTAssertTrue(navigation.path.isEmpty)
    }

    func testContinuousDragLeafOvershootAndInwardCancel() throws {
        let model = CommandDialModel()
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let inner = DialRadialLayout.corner(
            center: CGPoint(x: 320, y: 720), radius: 145, itemRadius: 38,
            count: input.children.count, placement: .trailing)
        let outer = DialRadialLayout.corner(
            center: inner.center, radius: 245, itemRadius: 38,
            count: 0, placement: .trailing)
        let leafPoint = try XCTUnwrap(inner.point(at: 1))
        var drag = CommandDialDrag()
        drag.update(at: leafPoint, inner: inner, outer: outer, nodes: input.children)
        XCTAssertEqual(drag.parentID, "input.keyboard")
        XCTAssertNil(drag.childID)
        let beyond = CGPoint(x: inner.center.x - 245, y: inner.center.y)
        drag.update(at: beyond, inner: inner, outer: outer, nodes: input.children)
        XCTAssertNil(
            drag.releasedNode(at: beyond, inner: inner, outer: outer, nodes: input.children))
        drag.update(at: inner.center, inner: inner, outer: outer, nodes: input.children)
        XCTAssertTrue(drag.returnedToCenter)
        XCTAssertNil(
            drag.releasedNode(at: inner.center, inner: inner, outer: outer, nodes: input.children))
        var navigation = CommandDialNavigation(isOpen: true)
        navigation.enter(input)
        navigation.back()
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertNil(
            CommandDialDrag().releasedNode(
                at: leafPoint, inner: inner, outer: outer, nodes: input.children)?.id)
    }

    func testSwipeNavigationKeepsParentsAndBackAtEachDepth() throws {
        let model = CommandDialModel()
        var navigation = CommandDialNavigation(isOpen: true)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let navigate = try XCTUnwrap(input.children.first { $0.id == "input.navigate" })
        navigation.enter(input)
        navigation.enter(navigate)
        XCTAssertEqual(navigation.path, ["root.input", "input.navigate"])
        navigation.back()
        XCTAssertEqual(navigation.path, ["root.input"])
        navigation.back()
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertTrue(navigation.isOpen)
    }

    func testNestedGroupActivationKeepsParentBeforeSiblingNavigation() throws {
        let model = CommandDialModel()
        var navigation = CommandDialNavigation(isOpen: true)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let navigate = try XCTUnwrap(input.children.first { $0.id == "input.navigate" })
        let keyboard = try XCTUnwrap(input.children.first { $0.id == "input.keyboard" })

        XCTAssertEqual(navigation.activate(input), .navigated(nodeID: input.id))
        XCTAssertEqual(navigation.activate(navigate), .navigated(nodeID: navigate.id))
        XCTAssertEqual(navigation.path, [input.id, navigate.id])

        navigation.back()
        XCTAssertEqual(navigation.path, [input.id])
        XCTAssertEqual(navigation.activate(keyboard), .dispatch(.keyboard))
        XCTAssertEqual(navigation.path, [input.id])
    }

    func testCornerGeometryMirrorsPlacementAndInsetsSparsePages() throws {
        let leading = DialRadialLayout.corner(
            center: CGPoint(x: 70, y: 700), radius: 240, itemRadius: 38,
            count: 4, placement: .leading
        )
        let trailing = DialRadialLayout.corner(
            center: CGPoint(x: 323, y: 700), radius: 240, itemRadius: 38,
            count: 4, placement: .trailing
        )
        XCTAssertEqual(leading.positions.count, 4)
        XCTAssertEqual(trailing.positions.count, 4)
        for (left, right) in zip(leading.positions, trailing.positions) {
            XCTAssertEqual(
                left.x - leading.center.x, -(right.x - trailing.center.x), accuracy: 0.001)
            XCTAssertEqual(left.y, right.y, accuracy: 0.001)
            XCTAssertEqual(
                hypot(left.x - leading.center.x, left.y - leading.center.y), 240, accuracy: 0.001)
            XCTAssertEqual(leading.index(at: left), leading.positions.firstIndex(of: left))
        }

        let sparse = DialRadialLayout.corner(
            center: CGPoint(x: 323, y: 700), radius: 240, itemRadius: 38,
            count: 2, placement: .trailing
        )
        XCTAssertLessThan(sparse.positions[0].y, sparse.center.y)
        XCTAssertLessThan(sparse.positions[1].y, sparse.center.y)
    }

    func testAccessibilityLabelsExposeSafetyAndConnectionState() throws {
        let model = CommandDialModel(pinnedLiterals: ["sudo reboot", "rm -rf /"])
        XCTAssertEqual(
            node(id: "literal.sudo reboot", in: model)?.accessibilityLabel,
            "sudo reboot, approval required")
        XCTAssertEqual(
            node(id: "literal.rm -rf /", in: model)?.accessibilityLabel,
            "rm -rf /, blocked: Safety policy")

        let disconnected = CommandDialModel(connected: false)
        let session = try XCTUnwrap(disconnected.roots.first { $0.id == "root.session" })
        XCTAssertEqual(session.accessibilityLabel, "Session, unavailable: Connect to a host")
    }

    func testPinnedLiteralsAreBoundedDeduplicatedAndPaged() throws {
        let values =
            (0..<12).map { "echo \($0)" } + [" echo 0 ", "", String(repeating: "x", count: 65)]
        let model = CommandDialModel(pinnedLiterals: values)
        let literalNodes = descendants(of: model.roots).filter { $0.id.hasPrefix("literal.") }
        XCTAssertEqual(literalNodes.map(\.title), (0..<12).map { "echo \($0)" })

        let quickText = try XCTUnwrap(node(id: "saved.quick-text", in: model))
        XCTAssertLessThanOrEqual(quickText.children.count, 4)
        XCTAssertTrue(
            descendants(of: quickText.children).contains {
                $0.id == "saved.quick-text.more.1"
            }
        )
    }

    func testPinnedLiteralsAreInsertOnlyAndPolicyGated() {
        XCTAssertFalse(CommandDialModel.isInsertOnlyTerminalText("ls\n"))
        XCTAssertFalse(CommandDialModel.isInsertOnlyTerminalText("ls\u{03}"))
        let model = CommandDialModel(pinnedLiterals: ["sudo reboot", "rm -rf /", "echo hello"])
        XCTAssertEqual(
            node(id: "literal.rm -rf /", in: model)?.availability, .blocked(reason: "Safety policy")
        )
        XCTAssertEqual(node(id: "literal.sudo reboot", in: model)?.availability, .reviewRequired)
        XCTAssertEqual(
            node(id: "literal.echo hello", in: model)?.action, .pinnedLiteral("echo hello"))
    }

    func testMultiplexerControlsAreGroupedByUserIntentAndRemainTyped() throws {
        let sessionID = try TmuxSessionID("$1")
        let windowID = try TmuxWindowID("@2")
        let paneID = try TmuxPaneID("%3")
        let windowTarget = TmuxWindowTarget(sessionID: sessionID, windowID: windowID)
        let paneTarget = TmuxPaneTarget(sessionID: sessionID, windowID: windowID, paneID: paneID)
        let controls = CommandDialMultiplexerMenu.nodes(
            tmuxSessionID: sessionID, tmuxPaneTarget: paneTarget, tmuxWindowTarget: windowTarget,
            capabilities: .tmux
        )
        let model = CommandDialModel(multiplexerChildren: controls)
        let current = try XCTUnwrap(node(id: "session.current", in: model))
        XCTAssertEqual(
            current.children.map(\.id),
            [
                "session.current.windows", "session.current.focus", "session.current.layout",
                "session.current.actions",
            ])

        let actions = descendants(of: current).compactMap { item -> MultiplexerControlAction? in
            guard case .multiplexerControl(let action) = item.action else { return nil }
            return action
        }
        XCTAssertEqual(actions.count, controls.count)
        XCTAssertTrue(actions.allSatisfy(\.requiresConfirmation))
        XCTAssertEqual(node(id: "session.browser", in: model)?.action, .multiplexer)
    }

    func testReviewAndBlockedSnippetsKeepAvailabilityThroughPagination() throws {
        let reviewID = UUID()
        let blockedID = UUID()
        let filler = (0..<4).map {
            DialSnippetDescriptor(id: UUID(), name: "Safe \($0)", preview: "echo \($0)")
        }
        let model = CommandDialModel(
            snippets: filler + [
                DialSnippetDescriptor(
                    id: reviewID, name: "Review", preview: "sudo", availability: .reviewRequired),
                DialSnippetDescriptor(
                    id: blockedID, name: "Blocked", preview: "fork",
                    availability: .blocked(reason: "Safety policy")),
            ])
        let review = try XCTUnwrap(node(id: "snippet.\(reviewID.uuidString)", in: model))
        let blocked = try XCTUnwrap(node(id: "snippet.\(blockedID.uuidString)", in: model))
        XCTAssertTrue(review.isEnabled)
        XCTAssertFalse(blocked.isEnabled)
        XCTAssertEqual(review.action, .snippet(reviewID))
    }

    func testPreferencesRoundTripAndNoTransientState() throws {
        let preferences = CommandDialPreferences(
            placement: .leading, size: .regular, hapticsEnabled: false,
            pinnedCategories: [.commonKeys], pinnedLiterals: ["~/"])
        let data = try JSONEncoder().encode(preferences)
        let decoded = try JSONDecoder().decode(CommandDialPreferences.self, from: data)
        XCTAssertEqual(decoded, preferences)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret"))
    }

    func testDialCategoriesPlacementsAndSizes() {
        for category in DialCategory.allCases {
            XCTAssertEqual(category.id, category.rawValue)
            XCTAssertFalse(category.title.isEmpty)
        }
        for placement in CommandDialPlacement.allCases {
            XCTAssertEqual(placement.id, placement.rawValue)
            XCTAssertEqual(placement.title, placement.rawValue.capitalized)
        }
        for size in CommandDialSize.allCases {
            XCTAssertEqual(size.id, size.rawValue)
            XCTAssertEqual(size.title, size.rawValue.capitalized)
        }
    }

    func testNavigationSelectionAndBreadcrumb() {
        var state = CommandDialNavigation(isOpen: true)
        XCTAssertEqual(state.breadcrumb, "Shh")
        state.highlight("test-node")
        XCTAssertEqual(state.selectedNodeID, "test-node")
        state.clearSelection()
        XCTAssertNil(state.selectedNodeID)

        let node = DialNode(
            id: "sub-category",
            title: "Sub",
            action: .category(.commonKeys),
            children: [
                DialNode(id: "leaf", title: "Leaf", action: .category(.commonKeys))
            ]
        )
        state.enter(node)
        XCTAssertEqual(state.breadcrumb, "Shh / sub-category")

        let haptics = NoopDialHaptics()
        haptics.emit(.open)
    }

    func testRadialHitTestingMatchesVisibleCardExtents() throws {
        let layout = DialRadialLayout.corner(
            center: CGPoint(x: 200, y: 500),
            radius: 140,
            itemRadius: 38,
            itemSize: CGSize(width: 112, height: 74),
            count: 3,
            placement: .trailing
        )
        let card = try XCTUnwrap(layout.point(at: 1))
        XCTAssertEqual(layout.index(at: CGPoint(x: card.x + 54, y: card.y + 32)), 1)
        XCTAssertNil(layout.index(at: CGPoint(x: card.x + 70, y: card.y + 50)))
    }

    func testLeadingDragUsesTheSameChildArcAsTheVisibleLayout() throws {
        let model = CommandDialModel(connected: true)
        let inner = DialRadialLayout.corner(
            center: CGPoint(x: 72, y: 700), radius: 145, itemRadius: 38,
            count: model.roots.count, placement: .leading)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let outer = DialRadialLayout.corner(
            center: inner.center, radius: 245, itemRadius: 38,
            count: input.children.count, placement: .leading)
        var drag = CommandDialDrag()
        drag.update(
            at: try XCTUnwrap(inner.point(at: 0)), inner: inner, outer: outer, nodes: model.roots)
        let childPoint = try XCTUnwrap(outer.point(at: 1))
        drag.update(at: childPoint, inner: inner, outer: outer, nodes: model.roots)
        XCTAssertEqual(drag.childID, "input.keyboard")
        XCTAssertEqual(
            drag.releasedNode(at: childPoint, inner: inner, outer: outer, nodes: model.roots)?.id,
            "input.keyboard")
    }

    func testRadialLayoutDefaultsAndCornerCardSize() {
        let defaultSize = DialRadialLayout(
            center: .zero,
            orbitRadius: 50,
            itemRadius: 10,
            startAngle: 0,
            endAngle: .pi,
            count: 1
        )
        XCTAssertEqual(defaultSize.itemSize, CGSize(width: 20, height: 20))

        let customSize = CGSize(width: 112, height: 74)
        let corner = DialRadialLayout.corner(
            center: CGPoint(x: 200, y: 500),
            radius: 140,
            itemRadius: 38,
            itemSize: customSize,
            count: 3,
            placement: .trailing
        )
        XCTAssertEqual(corner.itemSize, customSize)
    }

    func testRadialLayoutEdgeCases() {
        let layout = DialRadialLayout(
            center: CGPoint(x: 100, y: 100),
            orbitRadius: 50,
            itemRadius: 10,
            startAngle: 0,
            endAngle: .pi,
            count: 3
        )
        XCTAssertNotNil(layout.point(at: 0))
        XCTAssertNil(layout.point(at: -1))
        XCTAssertNil(layout.point(at: 10))

        let single = DialRadialLayout(
            center: CGPoint(x: 100, y: 100),
            orbitRadius: 50,
            itemRadius: 10,
            startAngle: 0,
            endAngle: 0,
            count: 1
        )
        XCTAssertEqual(single.positions.count, 1)
        XCTAssertEqual(single.index(at: CGPoint(x: 150, y: 100)), 0)
        XCTAssertNil(single.index(at: CGPoint(x: 50, y: 100)))

        let empty = DialRadialLayout(
            center: .zero,
            orbitRadius: 50,
            itemRadius: 10,
            startAngle: 0,
            endAngle: .pi,
            count: 0
        )
        XCTAssertTrue(empty.positions.isEmpty)
        XCTAssertNil(empty.index(at: .zero))
    }

    func testInwardFanKeepsSelectedHubAndCardsInsideCompactViewport() throws {
        let selected = CGPoint(x: 330, y: 380)
        let layout = DialRadialLayout.inwardFan(
            center: selected,
            preferredRadius: 132,
            itemRadius: 35,
            itemSize: CGSize(width: 108, height: 70),
            count: 4,
            placement: .trailing,
            bounds: CGSize(width: 393, height: 520),
            safeAreaInsets: DialLayoutInsets(top: 12, bottom: 8))

        XCTAssertEqual(layout.center, selected)
        XCTAssertEqual(layout.positions.count, 4)
        for point in layout.positions {
            XCTAssertGreaterThanOrEqual(point.x, 54)
            XCTAssertLessThanOrEqual(point.x, 339)
            XCTAssertGreaterThanOrEqual(point.y, 47)
            XCTAssertLessThanOrEqual(point.y, 477)
        }
    }

    func testCornerFittingKeepsRootTargetsInsideNarrowPhone() {
        let layout = DialRadialLayout.cornerFitting(
            center: CGPoint(x: 346, y: 485), preferredRadius: 190, minimumRadius: 84,
            itemRadius: 35, itemSize: CGSize(width: 108, height: 70), count: 4,
            placement: .trailing, bounds: CGSize(width: 393, height: 520))
        XCTAssertTrue(
            layout.positions.allSatisfy { point in
                point.x >= 54 && point.x <= 339 && point.y >= 35 && point.y <= 485
            })
        XCTAssertLessThanOrEqual(layout.orbitRadius, 190)
    }

    func testCompactRadialOverlapUsesActualRectanglesForMeasuredPhone() throws {
        let viewport = CGSize(width: 568, height: 212)
        let insets = DialLayoutInsets(top: 50)
        let root = DialRadialLayout.cornerFitting(
            center: CGPoint(x: 521, y: 161), preferredRadius: 112, minimumRadius: 0,
            itemRadius: 35, itemSize: CGSize(width: 108, height: 70), count: 4,
            placement: .trailing, bounds: viewport, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        let parent = try XCTUnwrap(root.point(at: 0))
        XCTAssertEqual(parent.x, 431.80943021034443, accuracy: 0.000001)
        XCTAssertEqual(parent.y, 161, accuracy: 0.000001)

        let child = DialRadialLayout.inwardFan(
            center: parent, preferredRadius: 78, itemRadius: 35,
            itemSize: CGSize(width: 44, height: 44), count: 4, placement: .trailing,
            bounds: viewport, safeAreaInsets: insets, requireSeparatedTargets: true)

        XCTAssertGreaterThanOrEqual(child.itemSize.width, 44)
        XCTAssertGreaterThanOrEqual(child.itemSize.height, 44)
        XCTAssertTrue(child.fits(in: viewport, safeAreaInsets: insets, hubRadius: 35))
        XCTAssertTrue(child.hasSeparatedTargets(hubRadius: 35))
        for first in child.positions.indices {
            for second in child.positions.indices where second > first {
                let firstRect = try XCTUnwrap(child.targetRect(at: first))
                let secondRect = try XCTUnwrap(child.targetRect(at: second))
                XCTAssertFalse(firstRect.intersects(secondRect))
            }
        }
    }

    func testBoundedRadialGeometryCoversCompactAndPadViewports() throws {
        XCTAssertEqual(DialRadialLayout.maximumGeometryCandidates, 12)
        let viewports: [(CGSize, CGFloat)] = [
            (CGSize(width: 393, height: 500), 0),
            (CGSize(width: 393, height: 500), 59),
            (CGSize(width: 568, height: 212), 0),
            (CGSize(width: 568, height: 212), 59),
            (CGSize(width: 1024, height: 768), 0),
        ]

        for (bounds, topInset) in viewports {
            let insets = DialLayoutInsets(top: topInset, bottom: 8)
            let root = DialRadialLayout.cornerFitting(
                center: CGPoint(x: bounds.width - 47, y: bounds.height - 51),
                preferredRadius: min(190, bounds.height * 0.27), minimumRadius: 0,
                itemRadius: 35, itemSize: CGSize(width: 44, height: 44), count: 4,
                placement: .trailing, bounds: bounds, safeAreaInsets: insets,
                requireSeparatedTargets: true)
            let child = DialRadialLayout.inwardFan(
                center: root.center, preferredRadius: min(142, bounds.height * 0.2),
                itemRadius: 35, itemSize: CGSize(width: 44, height: 44), count: 3,
                placement: .trailing, bounds: bounds, safeAreaInsets: insets,
                requireSeparatedTargets: true)

            for layout in [root, child] {
                XCTAssertGreaterThanOrEqual(layout.itemSize.width, 44)
                XCTAssertGreaterThanOrEqual(layout.itemSize.height, 44)
                XCTAssertTrue(
                    layout.fits(
                        in: bounds, safeAreaInsets: insets, hubRadius: 35,
                        requireSeparatedTargets: false),
                    "targets must stay in the measured viewport: \(bounds), top \(topInset)")
            }
        }
    }

    func testSessionFocusHierarchyUsesTypedMultiplexerActions() throws {
        let sessionID = try TmuxSessionID("$5")
        let controls = CommandDialMultiplexerMenu.nodes(
            tmuxSessionID: sessionID, capabilities: .tmux)
        let model = CommandDialModel(multiplexerChildren: controls)
        let session = try XCTUnwrap(model.roots.first { $0.id == "root.session" })
        let current = try XCTUnwrap(session.children.first { $0.id == "session.current" })
        let focus = try XCTUnwrap(current.children.first { $0.id == "session.current.focus" })
        XCTAssertEqual(focus.title, "Focus")
        XCTAssertTrue(
            focus.children.allSatisfy { node in
                if case .multiplexerControl = node.action { return true }
                return false
            })
    }

    func testPullSessionMagneticRayEnterChildWithoutBackBounceAndDispatchOnRelease() throws {
        let model = CommandDialModel(connected: true)
        let bounds = CGSize(width: 393, height: 653)
        let insets = DialLayoutInsets(top: 50)
        let rootCenter = CGPoint(x: 346, y: 602)
        let rootLayout = DialRadialLayout.cornerFitting(
            center: rootCenter, preferredRadius: 176, minimumRadius: 0, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: model.roots.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)

        let inputIndex = try XCTUnwrap(model.roots.firstIndex { $0.id == "root.input" })
        let input = model.roots[inputIndex]
        let inputPoint = try XCTUnwrap(rootLayout.point(at: inputIndex))

        var navigation = CommandDialNavigation(isOpen: true)
        var pull = CommandDialPullSession()

        // 1. Inside hub deadzone: no spoke highlight.
        let insideHub = CGPoint(x: rootCenter.x - 18, y: rootCenter.y)
        XCTAssertNil(rootLayout.spokeIndex(for: insideHub))
        XCTAssertEqual(
            pull.process(
                point: insideHub, ended: false, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .none)
        XCTAssertNil(pull.highlightedNodeID)

        // 2. Pull past deadzone along spoke direction (before reaching card radius):
        // ray projection magnetically highlights Input.
        let spokeUnit = CGPoint(
            x: (inputPoint.x - rootCenter.x) / rootLayout.orbitRadius,
            y: (inputPoint.y - rootCenter.y) / rootLayout.orbitRadius)
        let midSpoke = CGPoint(
            x: rootCenter.x + spokeUnit.x * 72,
            y: rootCenter.y + spokeUnit.y * 72)
        XCTAssertEqual(rootLayout.spokeIndex(for: midSpoke), inputIndex)
        XCTAssertEqual(
            pull.process(
                point: midSpoke, ended: false, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .highlighted(nodeID: input.id))
        XCTAssertEqual(pull.highlightedNodeID, input.id)

        // 3. Pull past outer boundary of Input -> enters Input submenu.
        let beyondInput = CGPoint(
            x: rootCenter.x + spokeUnit.x * (rootLayout.orbitRadius + 40),
            y: rootCenter.y + spokeUnit.y * (rootLayout.orbitRadius + 40))
        XCTAssertEqual(
            pull.process(
                point: beyondInput, ended: false, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .navigated(nodeID: input.id))
        XCTAssertEqual(navigation.path, [input.id])
        XCTAssertFalse(pull.isBackArmed)

        // 4. Immediately after center jumps to Input, small movement near the new hub
        // must NOT trigger .back bounce.
        let inputLayout = DialRadialLayout.inwardFan(
            center: inputPoint, preferredRadius: 130, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: input.children.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        let jitterNearNewHub = CGPoint(x: inputPoint.x - 20, y: inputPoint.y)
        XCTAssertEqual(
            pull.process(
                point: jitterNearNewHub, ended: false, layout: inputLayout,
                nodes: input.children, navigation: &navigation),
            .none)
        XCTAssertEqual(navigation.path, [input.id], "must not bounce back on enter")

        // 5. Pull outward toward Keyboard child and release -> commits child action!
        let keyboardIndex = try XCTUnwrap(
            input.children.firstIndex { $0.id == "input.keyboard" })
        let keyboard = input.children[keyboardIndex]
        let keyboardPoint = try XCTUnwrap(inputLayout.point(at: keyboardIndex))
        let childMidSpoke = CGPoint(
            x: inputPoint.x + (keyboardPoint.x - inputPoint.x) * 0.55,
            y: inputPoint.y + (keyboardPoint.y - inputPoint.y) * 0.55)
        XCTAssertEqual(
            pull.process(
                point: childMidSpoke, ended: false, layout: inputLayout,
                nodes: input.children, navigation: &navigation),
            .highlighted(nodeID: keyboard.id))
        XCTAssertTrue(pull.isBackArmed)

        XCTAssertEqual(
            pull.process(
                point: keyboardPoint, ended: true, layout: inputLayout,
                nodes: input.children, navigation: &navigation),
            .dispatched(keyboard))
        XCTAssertEqual(navigation.activate(keyboard), .dispatch(.keyboard))
    }

    func testPullThroughSessionAndNestedGroupsWithoutReleasing() throws {
        let leaf = DialNode(
            id: "test.window", title: "Window 1", systemImage: "rectangle", action: .keyboard)
        let model = CommandDialModel(connected: true, multiplexerChildren: [leaf])
        var navigation = CommandDialNavigation(isOpen: true)
        var pull = CommandDialPullSession()
        var center = CGPoint(x: 350, y: 600)
        var nodes = model.roots

        for groupID in ["root.session", "session.current", "session.current.windows"] {
            let layout = DialRadialLayout.inwardFan(
                center: center, preferredRadius: 110, itemRadius: 24,
                itemSize: CGSize(width: 56, height: 48), count: nodes.count,
                placement: .trailing, bounds: CGSize(width: 402, height: 700),
                safeAreaInsets: DialLayoutInsets(), requireSeparatedTargets: true)
            let index = try XCTUnwrap(nodes.firstIndex { $0.id == groupID })
            if navigation.path.isEmpty {
                _ = pull.process(
                    point: center, ended: false, layout: layout, nodes: nodes,
                    navigation: &navigation)
            }
            center = try XCTUnwrap(layout.point(at: index))
            XCTAssertEqual(
                pull.process(
                    point: center, ended: false, layout: layout, nodes: nodes,
                    navigation: &navigation),
                .navigated(nodeID: groupID))
            nodes = nodes[index].children
        }

        let layout = DialRadialLayout.inwardFan(
            center: center, preferredRadius: 85, itemRadius: 24,
            itemSize: CGSize(width: 56, height: 48), count: nodes.count,
            placement: .trailing, bounds: CGSize(width: 402, height: 700),
            safeAreaInsets: DialLayoutInsets(), requireSeparatedTargets: true)
        let point = try XCTUnwrap(layout.point(at: 0))
        XCTAssertEqual(
            navigation.path, ["root.session", "session.current", "session.current.windows"])
        XCTAssertEqual(
            pull.process(
                point: point, ended: false, layout: layout, nodes: nodes, navigation: &navigation),
            .highlighted(nodeID: leaf.id))
        XCTAssertEqual(
            pull.process(
                point: point, ended: true, layout: layout, nodes: nodes, navigation: &navigation),
            .dispatched(leaf))
    }

    func testPullSessionArmedBackAndDisabledBoundary() throws {
        let model = CommandDialModel(connected: false)
        let bounds = CGSize(width: 393, height: 653)
        let insets = DialLayoutInsets(top: 50)
        let rootCenter = CGPoint(x: 346, y: 602)
        let rootLayout = DialRadialLayout.cornerFitting(
            center: rootCenter, preferredRadius: 176, minimumRadius: 0, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: model.roots.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)

        let sessionIndex = try XCTUnwrap(model.roots.firstIndex { $0.id == "root.session" })
        let sessionPoint = try XCTUnwrap(rootLayout.point(at: sessionIndex))
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let inputPoint = try XCTUnwrap(rootLayout.point(at: 0))

        var navigation = CommandDialNavigation(isOpen: true)
        var pull = CommandDialPullSession()

        // Disabled root node emits .boundary and does not dispatch on release.
        XCTAssertEqual(
            pull.process(
                point: sessionPoint, ended: false, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .boundary)
        XCTAssertEqual(
            pull.process(
                point: sessionPoint, ended: true, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .none)

        // Enter Input, pull out far enough to arm Back, then drag back into Input hub.
        navigation.enter(input)
        let inputLayout = DialRadialLayout.inwardFan(
            center: inputPoint, preferredRadius: 130, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: input.children.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        let keyboardPoint = try XCTUnwrap(inputLayout.point(at: 1))
        _ = pull.process(
            point: keyboardPoint, ended: false, layout: inputLayout, nodes: input.children,
            navigation: &navigation)
        XCTAssertTrue(pull.isBackArmed)

        XCTAssertEqual(
            pull.process(
                point: inputPoint, ended: false, layout: inputLayout, nodes: input.children,
                navigation: &navigation),
            .backed(restoredNodeID: input.id))
        XCTAssertTrue(navigation.path.isEmpty)

        let jitter = CGPoint(x: inputPoint.x - 2, y: inputPoint.y)
        _ = pull.process(
            point: jitter, ended: false, layout: rootLayout, nodes: model.roots,
            navigation: &navigation)
        XCTAssertTrue(navigation.path.isEmpty, "Moving within the restored card must not re-enter it")

        // Releasing at the restored group's hub after backing up must not re-enter it.
        XCTAssertEqual(
            pull.process(
                point: inputPoint, ended: true, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .none)
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertTrue(navigation.isOpen)

        // A fast inward drag may first report movement after reaching the hub.
        navigation.enter(input)
        XCTAssertEqual(
            pull.process(
                point: inputPoint, ended: true, layout: inputLayout, nodes: input.children,
                navigation: &navigation, startPoint: keyboardPoint),
            .backed(restoredNodeID: input.id))
        XCTAssertTrue(navigation.path.isEmpty)
    }

    func testOffCenterCornerGroupHitDoesNotDispatchChildOnImmediateRelease() throws {
        let model = CommandDialModel(connected: true)
        let bounds = CGSize(width: 393, height: 653)
        let insets = DialLayoutInsets(top: 50)
        let rootCenter = CGPoint(x: 346, y: 602)
        let rootLayout = DialRadialLayout.cornerFitting(
            center: rootCenter, preferredRadius: 176, minimumRadius: 0, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: model.roots.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let inputPoint = try XCTUnwrap(rootLayout.point(at: 0))

        var navigation = CommandDialNavigation(isOpen: true)
        var pull = CommandDialPullSession()
        _ = pull.process(
            point: rootCenter, ended: false, layout: rootLayout, nodes: model.roots,
            navigation: &navigation)

        // Corner of input's 76x64 card is > 40.25pt from inputPoint; must not enter
        // and immediately dispatch a child leaf on release.
        let corner = CGPoint(x: inputPoint.x + 36, y: inputPoint.y - 19)
        let outcome = pull.process(
            point: corner, ended: false, layout: rootLayout, nodes: model.roots,
            navigation: &navigation)
        XCTAssertEqual(outcome, .highlighted(nodeID: input.id))
        XCTAssertTrue(navigation.path.isEmpty)

        // Entering inside the deadzone and releasing stays open in Input without dispatching.
        let insideDeadzone = CGPoint(x: inputPoint.x + 20, y: inputPoint.y - 10)
        XCTAssertEqual(
            pull.process(
                point: insideDeadzone, ended: false, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .navigated(nodeID: input.id))
        let inputLayout = DialRadialLayout.inwardFan(
            center: inputPoint, preferredRadius: 130, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: input.children.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        XCTAssertEqual(
            pull.process(
                point: insideDeadzone, ended: true, layout: inputLayout, nodes: input.children,
                navigation: &navigation),
            .none)
        XCTAssertEqual(navigation.path, [input.id])
    }

    func testCompactBackStrokeCrossingSiblingSpokeDoesNotEnterSiblingOrReenter() throws {
        let model = CommandDialModel(connected: true)
        let bounds = CGSize(width: 393, height: 350)
        let insets = DialLayoutInsets(top: 10)
        let rootCenter = CGPoint(x: 346, y: 299)
        let rootLayout = DialRadialLayout.cornerFitting(
            center: rootCenter, preferredRadius: 112, minimumRadius: 0, itemRadius: 35,
            itemSize: CGSize(width: 51, height: 44), count: model.roots.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let inputPoint = try XCTUnwrap(rootLayout.point(at: 0))

        var navigation = CommandDialNavigation(isOpen: true)
        navigation.enter(input)
        let inputLayout = DialRadialLayout.inwardFan(
            center: inputPoint, preferredRadius: 95, itemRadius: 35,
            itemSize: CGSize(width: 51, height: 44), count: input.children.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)
        let childPoint = try XCTUnwrap(inputLayout.point(at: 0))

        var pull = CommandDialPullSession()
        _ = pull.process(
            point: childPoint, ended: false, layout: inputLayout, nodes: input.children,
            navigation: &navigation)
        XCTAssertTrue(pull.isBackArmed)

        // Trigger .back at the edge of inputPoint's hub deadzone, then continue toward inputPoint
        // through a point that is still inside the restored hub's deadzone (<= 40.25pt)
        // while overlapping the adjacent session sibling card.
        let backEdge = CGPoint(x: inputPoint.x + 19, y: inputPoint.y - 34)
        XCTAssertEqual(
            pull.process(
                point: backEdge, ended: false, layout: inputLayout, nodes: input.children,
                navigation: &navigation),
            .backed(restoredNodeID: input.id))
        let continuingInward = CGPoint(x: inputPoint.x + 17, y: inputPoint.y - 30)
        XCTAssertEqual(
            rootLayout.spokeIndex(for: continuingInward), 1,
            "Test point should hit the adjacent session spoke while continuing back to inputPoint")
        _ = pull.process(
            point: continuingInward, ended: false, layout: rootLayout, nodes: model.roots,
            navigation: &navigation)
        XCTAssertTrue(
            navigation.path.isEmpty,
            "Continuing a back stroke near the restored hub must not enter a sibling group")
    }

    func testTriggerGateSuppressesButtonActionDuringDragUntilAsyncClear() {
        var gate = CommandDialTriggerGate()
        XCTAssertTrue(gate.shouldHandleButtonTap(), "pure tap or Cmd+Shift+K is allowed")

        gate.beginDrag()
        XCTAssertFalse(gate.shouldHandleButtonTap(), "button firing before onEnded is suppressed")

        let firstToken = gate.endDragToken()
        XCTAssertFalse(
            gate.shouldHandleButtonTap(),
            "button firing after onEnded in the same turn stays suppressed")

        // A new drag started before the prior async clear runs must not be cleared by the stale token.
        gate.beginDrag()
        gate.clearDrag(token: firstToken)
        XCTAssertFalse(gate.shouldHandleButtonTap())

        let secondToken = gate.endDragToken()
        gate.clearDrag(token: secondToken)
        XCTAssertTrue(gate.shouldHandleButtonTap())
    }

    func testTriggerGateClearsAfterCancelledDragAndRepeatedUpdates() {
        var gate = CommandDialTriggerGate()

        // Multiple onChanged ticks advance the token; only the final token on cancel clears it.
        gate.beginDrag()
        let midDragToken = gate.endDragToken()
        gate.beginDrag()
        XCTAssertFalse(gate.shouldHandleButtonTap())

        let cancelToken = gate.endDragToken()
        gate.clearDrag(token: midDragToken)
        XCTAssertFalse(gate.shouldHandleButtonTap(), "stale mid-drag token must not clear")

        // Cancellation clears didDrag asynchronously without requiring onEnded.
        gate.clearDrag(token: cancelToken)
        XCTAssertTrue(
            gate.shouldHandleButtonTap(),
            "tap and Cmd+Shift+K must recover after cancelled drag")

        // If a new drag begins before the prior cancellation clear executes, the stale token loses.
        gate.beginDrag()
        let firstCancelToken = gate.endDragToken()
        gate.beginDrag()
        gate.clearDrag(token: firstCancelToken)
        XCTAssertFalse(gate.shouldHandleButtonTap())

        let finalToken = gate.endDragToken()
        gate.clearDrag(token: finalToken)
        XCTAssertTrue(gate.shouldHandleButtonTap())
    }

    func testPullSessionCancelAtRootClearsHighlightWithoutDismissOrNavigate() throws {
        let model = CommandDialModel(connected: true)
        let bounds = CGSize(width: 393, height: 653)
        let insets = DialLayoutInsets(top: 50)
        let rootCenter = CGPoint(x: 346, y: 602)
        let rootLayout = DialRadialLayout.cornerFitting(
            center: rootCenter, preferredRadius: 176, minimumRadius: 0, itemRadius: 35,
            itemSize: CGSize(width: 76, height: 64), count: model.roots.count,
            placement: .trailing, bounds: bounds, safeAreaInsets: insets,
            requireSeparatedTargets: true)

        let input = try XCTUnwrap(model.roots.first { $0.id == "root.input" })
        let inputPoint = try XCTUnwrap(rootLayout.point(at: 0))
        let previewPoint = CGPoint(
            x: (rootCenter.x + inputPoint.x) / 2, y: (rootCenter.y + inputPoint.y) / 2)

        var navigation = CommandDialNavigation(isOpen: true)
        var pull = CommandDialPullSession()

        XCTAssertEqual(
            pull.process(
                point: previewPoint, ended: false, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .highlighted(nodeID: input.id))
        XCTAssertEqual(pull.highlightedNodeID, input.id)

        // Dragging back onto the root hub clears the highlight; release returns .none without navigating.
        XCTAssertEqual(
            pull.process(
                point: rootCenter, ended: false, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .none)
        XCTAssertNil(pull.highlightedNodeID)

        XCTAssertEqual(
            pull.process(
                point: rootCenter, ended: true, layout: rootLayout, nodes: model.roots,
                navigation: &navigation),
            .none)
        XCTAssertTrue(navigation.path.isEmpty)
        XCTAssertTrue(navigation.isOpen)
    }

    private func node(id: String, in model: CommandDialModel) -> DialNode? {
        descendants(of: model.roots).first { $0.id == id }
    }

    private func descendants(of nodes: [DialNode]) -> [DialNode] {
        nodes.flatMap { [$0] + descendants(of: $0.children) }
    }

    private func descendants(of node: DialNode) -> [DialNode] {
        descendants(of: node.children)
    }
}
