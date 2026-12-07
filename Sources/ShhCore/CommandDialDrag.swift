import CoreGraphics

/// Selection for a single uninterrupted drag. Navigation and dispatch happen only
/// after release; touching the center cancels the pending selection.
public struct CommandDialDrag: Equatable, Sendable {
    public private(set) var parentID: String?
    public private(set) var childID: String?
    public private(set) var returnedToCenter = false

    public init() {}

    public mutating func update(
        at point: CGPoint, inner: DialRadialLayout, outer: DialRadialLayout,
        nodes: [DialNode]
    ) {
        let dx = point.x - inner.center.x
        let dy = point.y - inner.center.y
        let distance = hypot(dx, dy)
        if distance < inner.itemRadius * 1.5 {
            returnedToCenter = returnedToCenter || parentID != nil || childID != nil
            parentID = nil
            childID = nil
            return
        }
        returnedToCenter = false
        let boundary = (inner.orbitRadius + outer.orbitRadius) / 2
        if distance < boundary || parentID == nil {
            let projected = CGPoint(
                x: inner.center.x + dx / distance * inner.orbitRadius,
                y: inner.center.y + dy / distance * inner.orbitRadius)
            if let index = inner.index(at: projected), nodes.indices.contains(index),
                nodes[index].isEnabled
            {
                parentID = nodes[index].id
            } else {
                parentID = nil
            }
            childID = nil
        }
        guard distance >= boundary,
            let parent = nodes.first(where: { $0.id == parentID }),
            !parent.children.isEmpty
        else { return }
        let childRing = DialRadialLayout(
            center: outer.center,
            orbitRadius: outer.orbitRadius,
            itemRadius: outer.itemRadius,
            itemSize: outer.itemSize,
            startAngle: outer.startAngle,
            endAngle: outer.endAngle,
            count: parent.children.count)
        let projected = CGPoint(
            x: outer.center.x + dx / distance * outer.orbitRadius,
            y: outer.center.y + dy / distance * outer.orbitRadius)
        if let index = childRing.index(at: projected), parent.children.indices.contains(index),
            parent.children[index].isEnabled
        {
            childID = parent.children[index].id
        } else {
            childID = nil
        }
    }

    /// The release must still be near the selected ring. A group is returned
    /// as a node so the existing navigation.activate keeps it non-dispatching.
    public func releasedNode(
        at point: CGPoint, inner: DialRadialLayout, outer: DialRadialLayout,
        nodes: [DialNode]
    ) -> DialNode? {
        let distance = hypot(point.x - inner.center.x, point.y - inner.center.y)
        let boundary = (inner.orbitRadius + outer.orbitRadius) / 2
        guard let parent = nodes.first(where: { $0.id == parentID }), parent.isEnabled else {
            return nil
        }
        if distance >= boundary {
            guard let childIndex = outer.index(at: point),
                parent.children.indices.contains(childIndex)
            else { return nil }
            let child = parent.children[childIndex]
            guard child.isEnabled else { return nil }
            return child
        }
        guard let parentIndex = inner.index(at: point), nodes.indices.contains(parentIndex),
            nodes[parentIndex].id == parent.id
        else { return nil }
        return parent
    }
}

public enum CommandDialPullOutcome: Equatable, Sendable {
    case none
    case highlighted(nodeID: String?)
    case boundary
    case navigated(nodeID: String)
    case backed(restoredNodeID: String?)
    case dispatched(DialNode)
}

/// Shared continuous pull-into-action state machine for the radial dial.
/// Supports dragging from the closed trigger or open hub through multiple
/// submenu levels and releasing on a highlighted action in one motion.
public struct CommandDialPullSession: Equatable, Sendable {
    public private(set) var highlightedNodeID: String?
    public private(set) var lastHighlightedNodeID: String?
    public private(set) var previousLocation: CGPoint?
    public private(set) var pointerLocation: CGPoint?
    public private(set) var isBackArmed = false
    private var backedGroupID: String?
    private var backedHubCenter: CGPoint?

    public init() {}

    public mutating func reset() {
        highlightedNodeID = nil
        lastHighlightedNodeID = nil
        previousLocation = nil
        pointerLocation = nil
        isBackArmed = false
        backedGroupID = nil
        backedHubCenter = nil
    }

    public mutating func syncHighlight(to nodeID: String?) {
        backedGroupID = nil
        backedHubCenter = nil
        highlightedNodeID = nodeID
        lastHighlightedNodeID = nodeID
        isBackArmed = false
    }

    public mutating func process(
        point: CGPoint, ended: Bool, layout: DialRadialLayout,
        nodes: [DialNode], navigation: inout CommandDialNavigation, startPoint: CGPoint? = nil
    ) -> CommandDialPullOutcome {
        let previous = previousLocation ?? startPoint ?? point
        let previousDistance = hypot(previous.x - layout.center.x, previous.y - layout.center.y)
        if previousLocation == nil, startPoint != nil, previousDistance > layout.itemRadius * 1.5 {
            isBackArmed = true
        }
        previousLocation = point
        pointerLocation = ended ? nil : point

        var selectedGroup = nodes.first { $0.id == highlightedNodeID }
        if selectedGroup == nil,
            hypot(previous.x - layout.center.x, previous.y - layout.center.y)
                > layout.itemRadius * 1.15,
            let priorIndex = layout.spokeIndex(for: previous),
            nodes.indices.contains(priorIndex),
            nodes[priorIndex].isEnabled
        {
            selectedGroup = nodes[priorIndex]
        }

        let distance = hypot(point.x - layout.center.x, point.y - layout.center.y)
        let inBackedHubZone: Bool
        if let backedHubCenter {
            let stillNearBackedHub =
                hypot(point.x - backedHubCenter.x, point.y - backedHubCenter.y)
                <= layout.itemRadius * 1.15
            if !stillNearBackedHub {
                self.backedHubCenter = nil
            }
            inBackedHubZone = stillNearBackedHub
        } else {
            inBackedHubZone = false
        }

        let transition = layout.levelTransition(
            from: previous, to: point,
            selectedGroup: !inBackedHubZone
                && selectedGroup?.isEnabled == true
                && selectedGroup?.id != backedGroupID
                && !(selectedGroup?.children.isEmpty ?? true),
            hasParent: !navigation.path.isEmpty,
            isBackArmed: isBackArmed)
        // Ray projection previews a choice. Reaching the visible group card
        // (within the new child hub's deadzone so releasing there cannot fire
        // a child leaf) opens it without requiring overshoot.
        if transition != .back, !inBackedHubZone,
            distance > previousDistance + 1,
            let index = layout.spokeIndex(for: point), nodes.indices.contains(index),
            nodes[index].isEnabled, !nodes[index].children.isEmpty,
            nodes[index].id != backedGroupID,
            layout.targetRect(at: index)?.contains(point) == true,
            let cardCenter = layout.point(at: index),
            hypot(point.x - cardCenter.x, point.y - cardCenter.y) <= layout.itemRadius * 1.15
        {
            defer { if ended { reset() } }
            return enterGroup(nodes[index], navigation: &navigation)
        }
        switch transition {
        case .enter:
            defer { if ended { reset() } }
            guard let selectedGroup else { return .none }
            return enterGroup(selectedGroup, navigation: &navigation)
        case .back:
            let restoredID = navigation.path.last
            navigation.back()
            // The old hub is now the parent card. Do not reopen it (or a nearby
            // sibling) as the inward stroke finishes.
            backedGroupID = restoredID
            backedHubCenter = layout.center
            highlightedNodeID = restoredID
            lastHighlightedNodeID = restoredID
            isBackArmed = false
            if ended { reset() }
            return .backed(restoredNodeID: restoredID)
        case nil:
            break
        }

        if distance > layout.itemRadius * 1.5 {
            isBackArmed = true
        }

        if !inBackedHubZone, distance <= layout.itemRadius * 1.15 { backedGroupID = nil }
        if let index = layout.spokeIndex(for: point), nodes.indices.contains(index) {
            let node = nodes[index]
            if !inBackedHubZone, node.id != backedGroupID { backedGroupID = nil }
            if node.isEnabled {
                let changed = lastHighlightedNodeID != node.id
                highlightedNodeID = node.id
                lastHighlightedNodeID = node.id
                if !ended {
                    return changed ? .highlighted(nodeID: node.id) : .none
                }
            } else {
                highlightedNodeID = nil
                if !ended { return .boundary }
            }
        } else {
            highlightedNodeID = nil
            if !ended { return .none }
        }

        defer { reset() }
        guard let index = layout.spokeIndex(for: point),
            nodes.indices.contains(index),
            highlightedNodeID == nodes[index].id,
            nodes[index].children.isEmpty
        else { return .none }
        return .dispatched(nodes[index])
    }

    private mutating func enterGroup(
        _ node: DialNode, navigation: inout CommandDialNavigation
    ) -> CommandDialPullOutcome {
        guard case .navigated(let nodeID) = navigation.activate(node) else { return .none }
        syncHighlight(to: nil)
        return .navigated(nodeID: nodeID)
    }
}

/// Guards the trigger button action against firing on the same touch that
/// drove a simultaneous `DragGesture`, while leaving taps and keyboard
/// shortcuts intact.
public struct CommandDialTriggerGate: Equatable, Sendable {
    public private(set) var didDrag = false
    private var generation: UInt64 = 0

    public init() {}

    public mutating func beginDrag() {
        generation &+= 1
        didDrag = true
    }

    public func endDragToken() -> UInt64 { generation }

    public mutating func clearDrag(token: UInt64) {
        if generation == token {
            didDrag = false
        }
    }

    public func shouldHandleButtonTap() -> Bool { !didDrag }
}
