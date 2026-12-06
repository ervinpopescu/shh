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

    public init() {}

    public mutating func reset() {
        highlightedNodeID = nil
        lastHighlightedNodeID = nil
        previousLocation = nil
        pointerLocation = nil
        isBackArmed = false
    }

    public mutating func syncHighlight(to nodeID: String?) {
        highlightedNodeID = nodeID
        lastHighlightedNodeID = nodeID
        isBackArmed = false
    }

    public mutating func process(
        point: CGPoint, ended: Bool, layout: DialRadialLayout,
        nodes: [DialNode], navigation: inout CommandDialNavigation
    ) -> CommandDialPullOutcome {
        let previous = previousLocation ?? point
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

        let transition = layout.levelTransition(
            from: previous, to: point,
            selectedGroup: selectedGroup?.isEnabled == true
                && !(selectedGroup?.children.isEmpty ?? true),
            hasParent: !navigation.path.isEmpty,
            isBackArmed: isBackArmed)
        switch transition {
        case .enter:
            guard let selectedGroup,
                nodes.contains(where: { $0.id == selectedGroup.id }),
                case .navigated(let nodeID) = navigation.activate(selectedGroup)
            else {
                if ended { reset() }
                return .none
            }
            highlightedNodeID = nil
            lastHighlightedNodeID = nil
            isBackArmed = false
            if ended { reset() }
            return .navigated(nodeID: nodeID)
        case .back:
            let restoredID = navigation.path.last
            navigation.back()
            highlightedNodeID = restoredID
            lastHighlightedNodeID = restoredID
            isBackArmed = false
            if ended { reset() }
            return .backed(restoredNodeID: restoredID)
        case nil:
            break
        }

        let distance = hypot(point.x - layout.center.x, point.y - layout.center.y)
        if distance > layout.itemRadius * 1.5 {
            isBackArmed = true
        }

        if let index = layout.spokeIndex(for: point), nodes.indices.contains(index) {
            let node = nodes[index]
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
