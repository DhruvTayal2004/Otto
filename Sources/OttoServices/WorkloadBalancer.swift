import Foundation
import OttoModels

/// Spreads orchestration assignments across the installed tools and models. Each assignment
/// without a provider goes to the least busy of the best-value workers, so a run with several
/// parts does not pile onto one tool or subscription.
enum WorkloadBalancer {
  /// How many of the best-value workers share the load. Wider spreads reach weaker tools.
  static let spread = 3

  /// `candidates` best first; `load` counts agents already working per provider. Assignments
  /// that name a provider are kept as they are, and count towards that provider's load.
  static func assign(
    _ assignments: [OrchestrationAssignment], candidates: [CodingHandoffRoute],
    load: [AgentProvider: Int]
  ) -> [OrchestrationAssignment] {
    let pool = Array(candidates.prefix(spread))
    guard !pool.isEmpty else { return assignments }
    var busy = load
    for assignment in assignments {
      if let provider = assignment.provider { busy[provider, default: 0] += 1 }
    }
    return assignments.map { assignment in
      guard assignment.provider == nil else { return assignment }
      // Least busy first; among equally busy workers, the better value wins.
      let pick = pool.enumerated().min { left, right in
        let leftLoad = busy[left.element.provider, default: 0]
        let rightLoad = busy[right.element.provider, default: 0]
        return leftLoad != rightLoad ? leftLoad < rightLoad : left.offset < right.offset
      }!.element
      busy[pick.provider, default: 0] += 1
      var placed = assignment
      placed.provider = pick.provider
      placed.model = assignment.model ?? pick.model
      if let strategy = placed.executionStrategy, !strategy.isSupported(by: pick.provider) {
        placed.executionStrategy = nil
      }
      return placed
    }
  }
}

extension CodingHandoffRouting {
  /// Every installed tool that can take an assignment, plus free routes, best value first. Unlike
  /// a hand-off, the session's own tool can take a share too.
  static func workerCandidates(sources: CodingHandoffSources) -> [CodingHandoffRoute] {
    let usable = { (provider: AgentProvider) in
      canTakeWork(provider) && sources.installed.contains(provider)
    }
    var candidates: [CodingHandoffRoute] = []
    if usable(.openAI) {
      candidates +=
        sources.localModel.map {
          [CodingHandoffRoute(provider: .openAI, model: $0, isLocalModel: true)]
        } ?? []
      candidates += sources.freeTierModels.map {
        CodingHandoffRoute(provider: .openAI, model: $0, isFreeTier: true)
      }
    }
    candidates += preferenceOrder.filter(usable).map { CodingHandoffRoute(provider: $0) }
    return bestValue(candidates, role: .coding, costs: sources.costs)
  }
}

extension ApplicationServices {
  /// Fills the provider of every assignment that leaves it empty, weighing cost, ability and the
  /// tools' current load.
  func balanceAssignments(
    _ assignments: [OrchestrationAssignment], requestedBy nodeID: UUID?
  ) async -> [OrchestrationAssignment] {
    guard assignments.contains(where: { $0.provider == nil }) else { return assignments }
    let sources = await handoffSources(nodeID: nodeID ?? UUID())
    var load: [AgentProvider: Int] = [:]
    for snapshot in fleet.values
    where [.starting, .working, .waitingPermission, .waitingUser].contains(snapshot.state) {
      load[snapshot.provider, default: 0] += 1
    }
    return WorkloadBalancer.assign(
      assignments, candidates: CodingHandoffRouting.workerCandidates(sources: sources), load: load)
  }
}
