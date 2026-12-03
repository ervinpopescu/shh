import ActivityKit
import Foundation
import ShhCore

/// Coordinates the ActivityKit Live Activity presentation for active SSH sessions on `@MainActor`.
///
/// Invariants & Safety Constraints:
/// - Single-activity policy: Only one active SSH session Live Activity is displayed at any time.
///   Starting a new session or encountering stale activities from prior runs terminates previous activities.
/// - Background execution: Live Activities serve solely as ambient visual status indicators; they do not
///   extend background socket execution or keep network sockets alive when the app is suspended.
/// - Privacy: Only high-level connection lifecycle status and sanitized labels are displayed; commands,
///   terminal buffers, and credentials are never exposed.
@MainActor
final class SSHSessionLiveActivityManager {
  typealias Attributes = ShhSSHSessionActivityAttributes
  typealias Status = Attributes.ContentState.Status

  private final class TargetSessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var sessionID: UUID?

    func set(_ sessionID: UUID?) {
      lock.withLock { self.sessionID = sessionID }
    }

    func setIfNil(_ sessionID: UUID) -> Bool {
      lock.withLock {
        if self.sessionID == nil {
          self.sessionID = sessionID
        }
        return self.sessionID == sessionID
      }
    }

    func clearIfMatches(_ sessionID: UUID) {
      lock.withLock {
        if self.sessionID == sessionID {
          self.sessionID = nil
        }
      }
    }

    func clearAndReturn() -> UUID? {
      lock.withLock {
        let current = self.sessionID
        self.sessionID = nil
        return current
      }
    }

    func matches(_ sessionID: UUID) -> Bool {
      lock.withLock { self.sessionID == sessionID }
    }
  }

  private final class QueueBox: @unchecked Sendable {
    enum Operation: @unchecked Sendable {
      case startOrUpdate(
        sessionID: UUID,
        displayName: String,
        hostLabel: String,
        state: Attributes.ContentState
      )
      case update(sessionID: UUID, state: Attributes.ContentState)
      case end(sessionID: UUID?)
      case endOwned(sessionID: UUID)
    }

    private let lock = NSLock()
    private var pending: [Operation] = []
    private var isDraining = false
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []

    /// Enqueues an operation while coalescing superseded tail updates.
    /// Returns `true` when the caller must start the single drain loop.
    func enqueue(_ operation: Operation) -> Bool {
      lock.withLock {
        switch operation {
        case .startOrUpdate(let sessionID, _, _, _):
          if let last = pending.last {
            switch last {
            case .startOrUpdate(let lastID, _, _, _) where lastID == sessionID,
              .update(let lastID, _) where lastID == sessionID:
              pending[pending.count - 1] = operation
            default:
              pending.append(operation)
            }
          } else {
            pending.append(operation)
          }

        case .update(let sessionID, _):
          if case .update(let lastID, _) = pending.last, lastID == sessionID {
            pending[pending.count - 1] = operation
          } else {
            pending.append(operation)
          }

        case .end(let sessionID):
          if let sessionID {
            pending.removeAll { op in
              switch op {
              case .startOrUpdate(let id, _, _, _), .update(let id, _):
                return id == sessionID
              case .end, .endOwned:
                return false
              }
            }
            if case .end(let lastID) = pending.last, lastID == nil || lastID == sessionID {
              break
            }
            pending.append(operation)
          } else {
            pending.removeAll()
            pending.append(operation)
          }

        case .endOwned:
          pending.append(operation)
        }

        if isDraining {
          return false
        }
        isDraining = true
        return true
      }
    }

    /// Strips unstarted start/update operations on deinit while preserving
    /// queued end cleanup and ending an orphaned session if still active.
    func prepareDeinit(orphanedSessionID: UUID?) -> Bool {
      lock.withLock {
        pending.removeAll { op in
          switch op {
          case .startOrUpdate, .update:
            return true
          case .end, .endOwned:
            return false
          }
        }
        if let orphanedSessionID {
          let alreadyEnding = pending.contains { op in
            switch op {
            case .end(let id):
              return id == nil || id == orphanedSessionID
            case .endOwned(let id):
              return id == orphanedSessionID
            case .startOrUpdate, .update:
              return false
            }
          }
          if !alreadyEnding {
            pending.append(.endOwned(sessionID: orphanedSessionID))
          }
        }
        guard !pending.isEmpty, !isDraining else { return false }
        isDraining = true
        return true
      }
    }

    func popNext() -> Operation? {
      let result: (Operation?, [CheckedContinuation<Void, Never>]) = lock.withLock {
        if !pending.isEmpty {
          return (pending.removeFirst(), [])
        }
        isDraining = false
        let waiters = drainWaiters
        drainWaiters.removeAll()
        return (nil, waiters)
      }
      for waiter in result.1 {
        waiter.resume()
      }
      return result.0
    }

    func waitUntilIdle() async {
      let alreadyIdle = lock.withLock { !isDraining && pending.isEmpty }
      if alreadyIdle { return }
      await withCheckedContinuation { continuation in
        let shouldResumeImmediately: Bool = lock.withLock {
          if !isDraining && pending.isEmpty {
            return true
          }
          drainWaiters.append(continuation)
          return false
        }
        if shouldResumeImmediately {
          continuation.resume()
        }
      }
    }
  }

  /// Runs ActivityKit XPC calls off `@MainActor` so `liveactivitiesd` throttling
  /// cannot stall session lifecycle or UI work.
  private actor Worker {
    private struct AppliedSnapshot {
      let sessionID: UUID
      let status: Status
      let reconnectAttempt: Int?
      let appliedAt: ContinuousClock.Instant
    }

    private var activity: Activity<Attributes>?
    private var lastApplied: AppliedSnapshot?
    private let targetSession: TargetSessionBox

    init(targetSession: TargetSessionBox) {
      self.targetSession = targetSession
    }

    private static func isAlive(_ activity: Activity<Attributes>) -> Bool {
      activity.activityState != .ended && activity.activityState != .dismissed
    }

    private func isDuplicateSnapshot(
      sessionID: UUID,
      state: Attributes.ContentState
    ) -> Bool {
      guard let lastApplied,
        lastApplied.sessionID == sessionID,
        lastApplied.status == state.status,
        lastApplied.reconnectAttempt == state.reconnectAttempt
      else { return false }
      // shortcut: skips identical state <5s (<=5s staleDate lag), upgrade if tighter TTL needed
      return (ContinuousClock.now - lastApplied.appliedAt) < .seconds(5)
    }

    private func recordApplied(sessionID: UUID, state: Attributes.ContentState) {
      lastApplied = AppliedSnapshot(
        sessionID: sessionID,
        status: state.status,
        reconnectAttempt: state.reconnectAttempt,
        appliedAt: ContinuousClock.now
      )
    }

    func performStartOrUpdate(
      sessionID: UUID,
      displayName: String,
      hostLabel: String,
      state: Attributes.ContentState
    ) async {
      guard targetSession.matches(sessionID),
        ActivityAuthorizationInfo().areActivitiesEnabled
      else { return }

      if let existing = activity,
        existing.attributes.sessionID != sessionID || !Self.isAlive(existing)
      {
        if Self.isAlive(existing) {
          await existing.end(nil, dismissalPolicy: .immediate)
        }
        self.activity = nil
        self.lastApplied = nil
      }

      if let activity, activity.attributes.sessionID == sessionID, Self.isAlive(activity) {
        if isDuplicateSnapshot(sessionID: sessionID, state: state) {
          return
        }
        await activity.update(
          ActivityContent(
            state: state,
            staleDate: SSHSessionLiveActivityManager.staleDate(for: state)
          )
        )
        recordApplied(sessionID: sessionID, state: state)
        return
      }

      for existing in Activity<Attributes>.activities where existing.attributes.sessionID != sessionID
      {
        if Self.isAlive(existing) {
          await existing.end(nil, dismissalPolicy: .immediate)
        }
      }

      if activity == nil {
        activity = Activity<Attributes>.activities.first(where: {
          $0.attributes.sessionID == sessionID && Self.isAlive($0)
        })
      }

      if let activity, activity.attributes.sessionID == sessionID, Self.isAlive(activity) {
        if isDuplicateSnapshot(sessionID: sessionID, state: state) {
          return
        }
        await activity.update(
          ActivityContent(
            state: state,
            staleDate: SSHSessionLiveActivityManager.staleDate(for: state)
          )
        )
        recordApplied(sessionID: sessionID, state: state)
        return
      }

      let attributes = Attributes(
        sessionID: sessionID,
        displayName: displayName,
        hostLabel: hostLabel
      )
      do {
        activity = try Activity.request(
          attributes: attributes,
          content: ActivityContent(
            state: state,
            staleDate: SSHSessionLiveActivityManager.staleDate(for: state)
          ),
          pushType: nil
        )
        recordApplied(sessionID: sessionID, state: state)
      } catch {
        // Live Activity availability is optional and must never affect SSH.
      }
    }

    func performUpdate(sessionID: UUID, state: Attributes.ContentState) async {
      guard targetSession.matches(sessionID) else { return }

      if let existing = activity, !Self.isAlive(existing) {
        self.activity = nil
        self.lastApplied = nil
      }

      if activity == nil || activity?.attributes.sessionID != sessionID {
        activity = Activity<Attributes>.activities.first(where: {
          $0.attributes.sessionID == sessionID && Self.isAlive($0)
        })
      }

      guard let activity, activity.attributes.sessionID == sessionID, Self.isAlive(activity) else {
        return
      }
      if isDuplicateSnapshot(sessionID: sessionID, state: state) {
        return
      }
      await activity.update(
        ActivityContent(
          state: state,
          staleDate: SSHSessionLiveActivityManager.staleDate(for: state)
        )
      )
      recordApplied(sessionID: sessionID, state: state)
    }

    func performEnd(sessionID: UUID?) async {
      if let sessionID {
        if let activity, activity.attributes.sessionID == sessionID {
          self.activity = nil
          if lastApplied?.sessionID == sessionID {
            lastApplied = nil
          }
          if Self.isAlive(activity) {
            await activity.end(nil, dismissalPolicy: .immediate)
          }
        }
        for existing in Activity<Attributes>.activities
        where existing.attributes.sessionID == sessionID {
          if Self.isAlive(existing) {
            await existing.end(nil, dismissalPolicy: .immediate)
          }
        }
      } else {
        if let activity {
          self.activity = nil
          if Self.isAlive(activity) {
            await activity.end(nil, dismissalPolicy: .immediate)
          }
        }
        lastApplied = nil
        for existing in Activity<Attributes>.activities {
          if Self.isAlive(existing) {
            await existing.end(nil, dismissalPolicy: .immediate)
          }
        }
      }
    }

    func performEndOwned(sessionID: UUID) async {
      if let activity {
        self.activity = nil
        lastApplied = nil
        if Self.isAlive(activity) {
          await activity.end(nil, dismissalPolicy: .immediate)
        }
      }
      for existing in Activity<Attributes>.activities
      where existing.attributes.sessionID == sessionID {
        if Self.isAlive(existing) {
          await existing.end(nil, dismissalPolicy: .immediate)
        }
      }
    }
  }

  private let targetSession: TargetSessionBox
  private let queue: QueueBox
  private let worker: Worker

  init() {
    let targetSession = TargetSessionBox()
    self.targetSession = targetSession
    self.queue = QueueBox()
    self.worker = Worker(targetSession: targetSession)
  }

  deinit {
    let orphanedSessionID = targetSession.clearAndReturn()
    if queue.prepareDeinit(orphanedSessionID: orphanedSessionID) {
      let queue = self.queue
      let worker = self.worker
      Task.detached(priority: .userInitiated) {
        await Self.drain(queue: queue, worker: worker)
      }
    }
  }

  func startOrUpdate(session: TerminalSession, host: Host) {
    guard session.state == .connected else { return }
    targetSession.set(session.id)
    let state = Attributes.ContentState(status: .connected)
    let displayName = Self.safeDisplayName(host.name)
    let hostLabel = Self.safeHostLabel(host.hostname)
    let shouldStart = queue.enqueue(
      .startOrUpdate(
        sessionID: session.id,
        displayName: displayName,
        hostLabel: hostLabel,
        state: state
      )
    )
    scheduleDrainIfNeeded(shouldStart)
  }

  func update(sessionID: UUID, status: Status, reconnectAttempt: Int? = nil) {
    guard targetSession.setIfNil(sessionID) else { return }
    let state = Attributes.ContentState(
      status: status,
      reconnectAttempt: reconnectAttempt
    )
    let shouldStart = queue.enqueue(.update(sessionID: sessionID, state: state))
    scheduleDrainIfNeeded(shouldStart)
  }

  func end(sessionID: UUID) {
    targetSession.clearIfMatches(sessionID)
    let shouldStart = queue.enqueue(.end(sessionID: sessionID))
    scheduleDrainIfNeeded(shouldStart)
  }

  func endAll() {
    targetSession.set(nil)
    let shouldStart = queue.enqueue(.end(sessionID: nil))
    scheduleDrainIfNeeded(shouldStart)
  }

  func waitForPendingOperations() async {
    await queue.waitUntilIdle()
  }

  private func scheduleDrainIfNeeded(_ shouldStart: Bool) {
    guard shouldStart else { return }
    let queue = self.queue
    let worker = self.worker
    Task.detached(priority: .userInitiated) {
      await Self.drain(queue: queue, worker: worker)
    }
  }

  private nonisolated static func drain(queue: QueueBox, worker: Worker) async {
    while let operation = queue.popNext() {
      switch operation {
      case .startOrUpdate(let sessionID, let displayName, let hostLabel, let state):
        await worker.performStartOrUpdate(
          sessionID: sessionID,
          displayName: displayName,
          hostLabel: hostLabel,
          state: state
        )
      case .update(let sessionID, let state):
        await worker.performUpdate(sessionID: sessionID, state: state)
      case .end(let sessionID):
        await worker.performEnd(sessionID: sessionID)
      case .endOwned(let sessionID):
        await worker.performEndOwned(sessionID: sessionID)
      }
    }
  }

  /// Connected snapshots are bounded to one minute. Transport events and the
  /// foreground probe update the activity promptly while the app runs; we do not
  /// add a continuous heartbeat because iOS suspension cannot make it reliable.
  /// A healthy foreground session may become conservatively unverified after the
  /// TTL, while opening or foregrounding the app refreshes the state.
  nonisolated static let connectedStatusFreshness: TimeInterval = 60
  nonisolated static let otherStatusFreshness: TimeInterval = 5 * 60

  nonisolated static func staleDate(for state: Attributes.ContentState) -> Date {
    state.updatedAt.addingTimeInterval(
      state.status == .connected ? connectedStatusFreshness : otherStatusFreshness
    )
  }

  nonisolated static func safeDisplayName(_ name: String) -> String {
    let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? "SSH session" : String(value.prefix(80))
  }

  nonisolated static func safeHostLabel(_ hostname: String) -> String {
    let value = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
    return value.isEmpty ? "Remote host" : String(value.prefix(253))
  }
}

/// Maps terminal session state and reconnection coordinator state to Live Activity status.
enum SSHLiveActivityStatusMapper {
  typealias Status = ShhSSHSessionActivityAttributes.ContentState.Status

  static func map(
    sessionState: TerminalSessionState,
    reconnectState: ReconnectState
  ) -> (status: Status, reconnectAttempt: Int?) {
    switch reconnectState {
    case .waiting(let attempt, _), .connecting(let attempt):
      return (.reconnecting, attempt)
    case .exhausted:
      return (.failed, nil)
    case .failed:
      return (.failed, nil)
    case .cancelled:
      return (.disconnected, nil)
    case .connected:
      return sessionState == .connected ? (.connected, nil) : (.reconnecting, nil)
    case .idle:
      switch sessionState {
      case .connected: return (.connected, nil)
      case .failed: return (.failed, nil)
      case .disconnected, .connecting: return (.disconnected, nil)
      }
    }
  }
}
