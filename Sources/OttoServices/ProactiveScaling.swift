import Darwin
import Foundation
import OttoModels

// Proactive at 50–100 connected tools: a shared cap on MCP sessions, a cached MCP discovery,
// an async mutex for policy mutations, deadlines that never wait on a straggler, the Mac's
// power state, and per-watcher schedule jitter. Nothing here talks to a server or the disk
// beyond `stat`.

// MARK: - Concurrency limiter

/// A counting semaphore for MCP sessions. Every catalog probe (`tools/list`) and every watcher
/// poll takes a permit before it starts a process or opens a connection, so 50 sources never
/// become 50 simultaneous `npx`/`uvx` cold starts. Waiting is FIFO and cancellable: a cancelled
/// waiter leaves the queue at once and never takes a permit.
public final class ProactiveConcurrencyLimiter: @unchecked Sendable {
  /// Shared by every workspace in the process: probes and polls together stay under three.
  public static let sharedMCP = ProactiveConcurrencyLimiter(limit: defaultMCPLimit)
  public static let defaultMCPLimit = 3

  public let limit: Int
  private let lock = NSLock()
  private var inUse = 0
  private var peak = 0
  private var grants = 0
  private var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
  private var nextWaiterID: UInt64 = 0

  public init(limit: Int) { self.limit = max(1, limit) }

  /// Permits held right now.
  public var inUseCount: Int { lock.withLock { inUse } }
  /// The most permits ever held at once.
  public var peakInUse: Int { lock.withLock { peak } }
  /// Permits handed out in total.
  public var grantedCount: Int { lock.withLock { grants } }
  /// Tasks waiting for a permit.
  public var waitingCount: Int { lock.withLock { waiters.count } }

  /// Waits for a permit. Throws `CancellationError` (without taking one) when the task is
  /// cancelled while it waits.
  public func acquire() async throws {
    let id: UInt64 = lock.withLock {
      nextWaiterID &+= 1
      return nextWaiterID
    }
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        (continuation: CheckedContinuation<Void, Error>) in
        let outcome: Result<Void, Error>? = lock.withLock {
          if Task.isCancelled { return .failure(CancellationError()) }
          if inUse < limit {
            take()
            return .success(())
          }
          waiters.append((id, continuation))
          return nil
        }
        if let outcome { continuation.resume(with: outcome) }
      }
    } onCancel: {
      let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
        return waiters.remove(at: index).continuation
      }
      waiter?.resume(throwing: CancellationError())
    }
  }

  /// Returns a permit, handing it straight to the oldest waiter.
  public func release() {
    let next: CheckedContinuation<Void, Error>? = lock.withLock {
      guard !waiters.isEmpty else {
        inUse = max(0, inUse - 1)
        return nil
      }
      grants += 1
      return waiters.removeFirst().continuation
    }
    next?.resume()
  }

  /// Runs `body` holding one permit.
  public func withPermit<T>(_ body: () async throws -> T) async throws -> T {
    try await acquire()
    defer { release() }
    return try await body()
  }

  /// Clears the high-water mark (tests).
  public func resetPeak() { lock.withLock { peak = inUse } }

  private func take() {
    inUse += 1
    grants += 1
    peak = max(peak, inUse)
  }
}

// MARK: - Async mutex

/// A FIFO async mutex. Auto-Tap holds it for a whole reconcile and the person's source toggle
/// holds it while it writes the policy and the watchers, so a reconcile that read the policy
/// before the toggle can never write its stale view afterwards.
public final class ProactiveAsyncLock: @unchecked Sendable {
  private let lock = NSLock()
  private var held = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  public init() {}

  public var isHeld: Bool { lock.withLock { held } }

  /// Not cancellable: a holder always finishes what it started.
  public func acquire() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let granted: Bool = lock.withLock {
        guard held else {
          held = true
          return true
        }
        waiters.append(continuation)
        return false
      }
      if granted { continuation.resume() }
    }
  }

  public func release() {
    let next: CheckedContinuation<Void, Never>? = lock.withLock {
      guard !waiters.isEmpty else {
        held = false
        return nil
      }
      return waiters.removeFirst()
    }
    next?.resume()
  }
}

// MARK: - Deadlines

public enum ProactiveDeadline {
  /// Waits for `task` for at most `deadline` (forever when nil). Returns true when it finished
  /// in time. It never waits on a straggler: on timeout, or when the caller is cancelled, it
  /// returns false at once and leaves cancelling `task` to the caller.
  public static func wait<T: Sendable>(for task: Task<T, Never>, deadline: Duration?) async -> Bool
  {
    let gate = Gate()
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        gate.install(continuation)
        let watcher = Task {
          _ = await task.value
          gate.finish(true)
        }
        gate.track(watcher)
        if let deadline {
          let timer = Task {
            try? await Task.sleep(for: deadline)
            gate.finish(false)
          }
          gate.track(timer)
        }
      }
    } onCancel: {
      gate.finish(false)
    }
  }

  /// Resumes its continuation exactly once, whichever of finish, timeout or cancel comes first.
  private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Never>?
    private var early: Bool?
    private var done = false
    private var helpers: [Task<Void, Never>] = []

    func install(_ continuation: CheckedContinuation<Bool, Never>) {
      let resumeWith: Bool? = lock.withLock {
        if let early {
          done = true
          return early
        }
        self.continuation = continuation
        return nil
      }
      if let resumeWith { continuation.resume(returning: resumeWith) }
    }

    func track(_ task: Task<Void, Never>) {
      let cancel: Bool = lock.withLock {
        if done { return true }
        helpers.append(task)
        return false
      }
      if cancel { task.cancel() }
    }

    func finish(_ value: Bool) {
      let (pending, tasks): (CheckedContinuation<Bool, Never>?, [Task<Void, Never>]) = lock.withLock
      {
        guard !done else { return (nil, []) }
        guard let continuation else {
          if early == nil { early = value }
          return (nil, [])
        }
        done = true
        self.continuation = nil
        let all = helpers
        helpers.removeAll()
        return (continuation, all)
      }
      pending?.resume(returning: value)
      for task in tasks { task.cancel() }
    }
  }
}

// MARK: - Power, heat and sleep

/// What the Mac allows right now. Low Power Mode and a warm Mac (fair or serious) slow
/// background polling to half speed; a critical thermal state stops background ticks entirely.
/// A manual "Check now" ignores all of it.
public struct ProactivePowerState: Sendable, Equatable {
  public var lowPowerMode: Bool
  public var thermalState: ProcessInfo.ThermalState

  public init(lowPowerMode: Bool = false, thermalState: ProcessInfo.ThermalState = .nominal) {
    self.lowPowerMode = lowPowerMode
    self.thermalState = thermalState
  }

  public static let nominal = ProactivePowerState()

  public static func current(_ info: ProcessInfo = .processInfo) -> ProactivePowerState {
    ProactivePowerState(lowPowerMode: info.isLowPowerModeEnabled, thermalState: info.thermalState)
  }

  /// Background ticks do nothing at all.
  public var skipsBackgroundTicks: Bool { thermalState == .critical }

  /// How much longer every interval is.
  public var intervalMultiplier: Double {
    if lowPowerMode { return 2 }
    switch thermalState {
    case .fair, .serious: return 2
    default: return 1
    }
  }
}

// MARK: - Scheduling

/// How a pass picks its watchers. Direct calls (tests, `runDueWatchers`) use `.exact`; the
/// 60-second background loop uses `.background`.
public struct ProactiveSchedulingOptions: Sendable, Equatable {
  /// Spread each watcher's interval by a stable ±`jitterFraction`, so 50 sources set up at
  /// the same moment do not all fall due on the same minute.
  public var jitter: Bool
  /// Every interval (and backoff) is multiplied by this (2 in Low Power Mode).
  public var intervalMultiplier: Double
  /// At most this many due watchers per pass, the longest overdue first. Nil: no cap.
  public var maxDue: Int?

  public init(jitter: Bool = false, intervalMultiplier: Double = 1, maxDue: Int? = nil) {
    self.jitter = jitter
    self.intervalMultiplier = max(intervalMultiplier, 0.01)
    self.maxDue = maxDue.map { max($0, 1) }
  }

  public static let exact = ProactiveSchedulingOptions()
  public static let maxScheduledPerTick = 8
  public static let jitterFraction = 0.2

  public static func background(_ power: ProactivePowerState = .nominal) -> Self {
    Self(jitter: true, intervalMultiplier: power.intervalMultiplier, maxDue: maxScheduledPerTick)
  }

  /// The watcher's own stable offset in [-0.2, 0.2], from its ID.
  public static func jitter(for id: UUID) -> Double {
    let bytes = withUnsafeBytes(of: id.uuid) { Array($0) }
    var value: UInt64 = 0
    for byte in bytes.prefix(8) { value = value << 8 | UInt64(byte) }
    let unit = Double(value % 1_000_001) / 1_000_000
    return (unit * 2 - 1) * jitterFraction
  }

  /// When the watcher is next due; nil when it has never been checked (due at once).
  public func nextDue(_ watcher: ProactiveWatcher) -> Date? {
    guard let last = watcher.lastCheckedAt else { return nil }
    let backoff = pow(2, Double(min(watcher.consecutiveErrors, 5)))
    let spread = jitter ? 1 + Self.jitter(for: watcher.id) : 1
    return last.addingTimeInterval(watcher.intervalSeconds * backoff * spread * intervalMultiplier)
  }

  public func isDue(_ watcher: ProactiveWatcher, at now: Date) -> Bool {
    guard watcher.enabled else { return false }
    guard let due = nextDue(watcher) else { return true }
    return due <= now
  }

  /// The watchers to check this pass: due ones, the longest overdue first (never-checked
  /// before all), cut to `maxDue`.
  public func select(_ watchers: [ProactiveWatcher], at now: Date) -> [ProactiveWatcher] {
    let due = watchers.enumerated().filter { isDue($0.element, at: now) }
    let ordered = due.sorted { lhs, rhs in
      let left = nextDue(lhs.element) ?? .distantPast
      let right = nextDue(rhs.element) ?? .distantPast
      return left == right ? lhs.offset < rhs.offset : left < right
    }.map(\.element)
    guard let maxDue else { return ordered }
    return Array(ordered.prefix(maxDue))
  }
}

// MARK: - Discovery cache

/// Caches `ProactiveMCPDiscovery.discover()` keyed by everything it reads: the configured
/// paths, workspace, Otto integration names and environment, plus each file's
/// (device, inode, size, mtime, ctime). Polling 50 sources reads `~/.claude.json` once, not 50
/// times; any edit, replacement or deletion of a watched file is seen on the next call.
public final class ProactiveMCPDiscoveryCache: @unchecked Sendable {
  struct Key: Hashable {
    var paths: ProactiveMCPConfigPaths
    var workspacePath: String
    var names: [String]
    var environment: [String: String]
  }

  struct Stamp: Hashable {
    var exists: Bool
    var device: Int64 = 0
    var inode: UInt64 = 0
    var size: Int64 = 0
    var modified: timespec = timespec()
    var changed: timespec = timespec()

    static func == (lhs: Stamp, rhs: Stamp) -> Bool {
      lhs.exists == rhs.exists && lhs.device == rhs.device && lhs.inode == rhs.inode
        && lhs.size == rhs.size && lhs.modified.tv_sec == rhs.modified.tv_sec
        && lhs.modified.tv_nsec == rhs.modified.tv_nsec && lhs.changed.tv_sec == rhs.changed.tv_sec
        && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(exists)
      hasher.combine(inode)
      hasher.combine(size)
      hasher.combine(modified.tv_sec)
      hasher.combine(modified.tv_nsec)
    }

    static func of(_ url: URL) -> Stamp {
      var info = stat()
      guard stat(url.path, &info) == 0 else { return Stamp(exists: false) }
      return Stamp(
        exists: true, device: Int64(info.st_dev), inode: UInt64(info.st_ino),
        size: Int64(info.st_size), modified: info.st_mtimespec, changed: info.st_ctimespec)
    }
  }

  private struct Entry {
    var stamps: [Stamp]
    var servers: [ProactiveMCPServerConfig]
  }

  public static let maxEntries = 16
  private let lock = NSLock()
  private var entries: [Key: Entry] = [:]
  private var parses = 0
  private var hits = 0

  public init() {}

  /// Full discoveries run (cache misses).
  public var parseCount: Int { lock.withLock { parses } }
  public var hitCount: Int { lock.withLock { hits } }

  public func invalidate() { lock.withLock { entries.removeAll() } }

  public func servers(for discovery: ProactiveMCPDiscovery) -> [ProactiveMCPServerConfig] {
    let key = Key(
      paths: discovery.paths, workspacePath: discovery.workspacePath,
      names: discovery.ottoIntegrationNames, environment: discovery.environment)
    let stamps = discovery.paths.all.map(Stamp.of)
    if let cached: [ProactiveMCPServerConfig] = lock.withLock({
      guard let entry = entries[key], entry.stamps == stamps else { return nil }
      hits += 1
      return entry.servers
    }) {
      return cached
    }
    let servers = discovery.discover()
    // Stamped before the read would race an edit made during it; stamping again afterwards
    // and keeping the entry only when nothing moved means a mid-read edit is never cached.
    let after = discovery.paths.all.map(Stamp.of)
    lock.withLock {
      parses += 1
      guard after == stamps else {
        entries[key] = nil
        return
      }
      if entries.count >= Self.maxEntries, entries[key] == nil { entries.removeAll() }
      entries[key] = Entry(stamps: stamps, servers: servers)
    }
    return servers
  }
}

extension ProactiveMCPConfigPaths {
  /// Every file discovery reads, in a stable order.
  public var all: [URL] { otto + claudeUser + claudeProject + codex + cursor }
}
