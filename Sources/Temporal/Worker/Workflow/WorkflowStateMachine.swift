//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Temporal SDK open source project
//
// Copyright (c) 2025 Apple Inc. and the Swift Temporal SDK project authors
// Licensed under MIT License
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift Temporal SDK project authors
//
// SPDX-License-Identifier: MIT
//
//===----------------------------------------------------------------------===//

import OrderedCollections
import SwiftProtobuf

#if canImport(FoundationEssentials)
import struct FoundationEssentials.Date
import struct FoundationEssentials.UUID
#else
import struct Foundation.Date
import struct Foundation.UUID
#endif

struct WorkflowStateMachine: ~Copyable {
    /// An entry representing a currently running handler.
    struct ActiveHandlerEntry: Sendable {
        /// The name of the handler (signal or update name).
        var name: String
        /// The update ID if this is an update handler, `nil` for signals.
        var updateId: String?
        /// The unfinished policy for this handler.
        var unfinishedPolicy: HandlerUnfinishedPolicy
    }

    /// The state of the workflow.
    enum State: ~Copyable {
        /// The state when the workflow is actively running.
        struct Active: ~Copyable {
            /// Temporal requires each command to have a unique sequence number within its operation type.
            ///
            /// Each operation type (timers, activities, conditions, child workflows, external signals) maintains
            /// its own independent sequence counter. These numbers are used to identify which activation job
            /// belongs to which command.
            ///
            /// For example, if a workflow schedules a timer which we assign sequence number 1 to,
            /// later we will get an activation job of type fireTimer with sequence number 1. This allows us
            /// to resume the correct continuation belonging to that timer.

            /// Next sequence number for timer operations (sleep).
            var nextTimerSequenceNumber: UInt32

            /// Next sequence number for activity executions (both local and remote).
            var nextActivitySequenceNumber: UInt32

            /// Next sequence number for wait conditions.
            var nextConditionSequenceNumber: UInt32

            /// Next sequence number for child workflow executions.
            var nextChildWorkflowSequenceNumber: UInt32

            /// Next sequence number for signaling external workflows (including child workflows).
            var nextExternalSignalSequenceNumber: UInt32

            /// Next sequence number for canceling external workflows.
            var nextExternalCancelSequenceNumber: UInt32

            /// Number of current running and unfinished handlers.
            var numberOfActiveHandlers: Int

            /// Descriptions of currently running handlers, used for warning on unfinished handlers.
            var activeHandlerEntries: [ActiveHandlerEntry]

            /// Whether or not the activation is replaying past events.
            var isReplaying: Bool

            /// The current timestamp for the workflow.
            var now: Date

            /// Whether continue as new was suggested.
            var continueAsNewSuggested: Bool

            /// The reasons why continue as new was suggested.
            var suggestContinueAsNewReasons: [SuggestContinueAsNewReason]

            /// Current number of events in the history.
            var currentHistoryLength: Int

            /// Current size of the history in bytes.
            var currentHistorySize: Int

            /// The generated commands that need to be sent to the temporal service after processing the activation.
            var commands: [Coresdk.WorkflowCommands.WorkflowCommand]

            /// These are the current timer continuations that the workflow is waiting on.
            ///
            /// Different temporal commands such as scheduling a timer will create a continuation.
            /// These continuations are keyed by their corresponding sequence number.
            var timerContinuations: [UInt32: CheckedContinuation<Void, any Error>]

            /// These are the current activity continuations that the workflow is waiting on.
            var activityContinuations: [UInt32: CheckedContinuation<Coresdk.ActivityResult.ActivityResolution, any Error>]

            /// These are the continuations for all the current wait conditions, in the order they were registered.
            ///
            /// Satisfied conditions are resumed in this order. A `Dictionary` iterates in a different order in every
            /// process, so a replay could resume a different condition first.
            var waitConditionContinuations: OrderedDictionary<UInt32, (() -> Bool, CheckedContinuation<Void, any Error>?)>

            /// These are the current child workflow start continuations that the workflow is waiting on.
            var childWorkflowStartContinuations: [UInt32: (String, CheckedContinuation<(String, String), any Error>)]

            /// These are the current child workflow states tracked by child workflow handles.
            var childWorkflowResultStates: [UInt32: UntypedChildWorkflowHandle.State]

            /// These are the current external workflow signal continuations that the workflow is waiting on.
            var externalWorkflowSignalContinuations: [UInt32: (CheckedContinuation<Void, any Error>)]

            /// These are the current external workflow cancel continuations that the workflow is waiting on.
            var externalWorkflowCancelContinuations: [UInt32: (CheckedContinuation<Void, any Error>)]

            /// Patches that have been detected.
            var patchesNotified: Set<String>

            /// Cached results for patches already processed.
            var patchesMemoized: [String: Bool]

            /// An activation error leads to workflow task failure which leads to temporal retrying the workflow.
            ///
            /// This is different than workflow failure which signals an end state. Concretely, throwing a
            /// `` Api.Failure.V1.FailureError`` from the workflows run method is considered a workflow failure
            /// whereas throwing any other error is considered a workflow task failure.
            ///
            /// We cannot transition to another state yet because handlers might still have suspended continuations which
            /// we can only resume once we get a `RemoveFromCache` job.
            var activationFailure: Api.Failure.V1.Failure?

            /// The headers passed into the initial execution.
            var headers: [String: Api.Common.V1.Payload]

            /// The current memo.
            var memo: [String: TemporalRawValue]

            /// The current search attribute key-value pairs.
            var searchAttributes: SearchAttributeCollection

            /// The current details of the workflow execution.
            var currentDetails: String?

            /// The current deployment version for this task.
            var currentDeploymentVersion: DeploymentVersion?

            /// The random number generator.
            var randomNumberGenerator: PCGRandomNumberGenerator
        }

        /// The state once the workflow is removed from the cache.
        ///
        /// No activation resolves an await anymore, so every await fails right away with
        /// ``WorkflowRemovedFromCacheError`` and the workflow can unwind. Only the values the non-throwing
        /// getters still return are kept.
        struct RemovedFromCache: ~Copyable {
            /// Whether or not the last activation was replaying past events.
            var isReplaying: Bool

            /// The timestamp of the last activation.
            var now: Date

            /// Whether continue as new was suggested.
            var continueAsNewSuggested: Bool

            /// The reasons why continue as new was suggested.
            var suggestContinueAsNewReasons: [SuggestContinueAsNewReason]

            /// Number of events in the history.
            var currentHistoryLength: Int

            /// Size of the history in bytes.
            var currentHistorySize: Int

            /// Patches that have been detected.
            var patchesNotified: Set<String>

            /// Cached results for patches already processed.
            var patchesMemoized: [String: Bool]

            /// The current memo.
            var memo: [String: TemporalRawValue]

            /// The current search attribute key-value pairs.
            var searchAttributes: SearchAttributeCollection

            /// The current details of the workflow execution.
            var currentDetails: String?

            /// The deployment version of the last task.
            var currentDeploymentVersion: DeploymentVersion?

            /// The random number generator.
            var randomNumberGenerator: PCGRandomNumberGenerator
        }

        case active(Active)
        case removedFromCache(RemovedFromCache)
    }

    private var state: State = .active(
        .init(
            nextTimerSequenceNumber: 0,
            nextActivitySequenceNumber: 0,
            nextConditionSequenceNumber: 0,
            nextChildWorkflowSequenceNumber: 0,
            nextExternalSignalSequenceNumber: 0,
            nextExternalCancelSequenceNumber: 0,
            numberOfActiveHandlers: 0,
            activeHandlerEntries: [],
            isReplaying: false,
            now: .now,
            continueAsNewSuggested: false,
            suggestContinueAsNewReasons: [],
            currentHistoryLength: 0,
            currentHistorySize: 0,
            commands: [],
            timerContinuations: [:],
            activityContinuations: [:],
            waitConditionContinuations: [:],
            childWorkflowStartContinuations: [:],
            childWorkflowResultStates: [:],
            externalWorkflowSignalContinuations: [:],
            externalWorkflowCancelContinuations: [:],
            patchesNotified: [],
            patchesMemoized: [:],
            headers: [:],
            memo: [:],
            searchAttributes: .init(),
            currentDetails: nil,
            currentDeploymentVersion: nil,
            randomNumberGenerator: .init(seed: 1)
        )
    )

    init() {}

    init(state: consuming State) {
        self.state = state
    }

    mutating func nextTimerSequenceNumber() -> UInt32 {
        switch consume self.state {
        case .active(var active):
            let sequenceNumber = active.nextTimerSequenceNumber
            active.nextTimerSequenceNumber += 1
            self = .init(state: .active(active))
            return sequenceNumber
        case .removedFromCache(let removed):
            // Nothing is stored or sent under this number anymore.
            self = .init(state: .removedFromCache(removed))
            return 0
        }
    }

    mutating func nextActivitySequenceNumber() -> UInt32 {
        switch consume self.state {
        case .active(var active):
            let sequenceNumber = active.nextActivitySequenceNumber
            active.nextActivitySequenceNumber += 1
            self = .init(state: .active(active))
            return sequenceNumber
        case .removedFromCache(let removed):
            // Nothing is stored or sent under this number anymore.
            self = .init(state: .removedFromCache(removed))
            return 0
        }
    }

    mutating func nextConditionSequenceNumber() -> UInt32 {
        switch consume self.state {
        case .active(var active):
            let sequenceNumber = active.nextConditionSequenceNumber
            active.nextConditionSequenceNumber += 1
            self = .init(state: .active(active))
            return sequenceNumber
        case .removedFromCache(let removed):
            // Nothing is stored or sent under this number anymore.
            self = .init(state: .removedFromCache(removed))
            return 0
        }
    }

    mutating func nextChildWorkflowSequenceNumber() -> UInt32 {
        switch consume self.state {
        case .active(var active):
            let sequenceNumber = active.nextChildWorkflowSequenceNumber
            active.nextChildWorkflowSequenceNumber += 1
            self = .init(state: .active(active))
            return sequenceNumber
        case .removedFromCache(let removed):
            // Nothing is stored or sent under this number anymore.
            self = .init(state: .removedFromCache(removed))
            return 0
        }
    }

    mutating func nextExternalSignalSequenceNumber() -> UInt32 {
        switch consume self.state {
        case .active(var active):
            let sequenceNumber = active.nextExternalSignalSequenceNumber
            active.nextExternalSignalSequenceNumber += 1
            self = .init(state: .active(active))
            return sequenceNumber
        case .removedFromCache(let removed):
            // Nothing is stored or sent under this number anymore.
            self = .init(state: .removedFromCache(removed))
            return 0
        }
    }

    mutating func nextExternalCancelSequenceNumber() -> UInt32 {
        switch consume self.state {
        case .active(var active):
            let sequenceNumber = active.nextExternalCancelSequenceNumber
            active.nextExternalCancelSequenceNumber += 1
            self = .init(state: .active(active))
            return sequenceNumber
        case .removedFromCache(let removed):
            // Nothing is stored or sent under this number anymore.
            self = .init(state: .removedFromCache(removed))
            return 0
        }
    }

    mutating func updateRandomnessSeed(_ seed: UInt64) {
        switch consume self.state {
        case .active(var active):
            active.randomNumberGenerator = .init(seed: seed)
            self = .init(state: .active(active))
        case .removedFromCache:
            fatalError("Internal inconsistency: Randomness seed updated after the workflow was removed from the cache")
        }
    }

    mutating func generateNextRandomNumber() -> UInt64 {
        switch consume self.state {
        case .active(var active):
            let randomNumber = active.randomNumberGenerator.next()
            self = .init(state: .active(active))
            return randomNumber
        case .removedFromCache(var removed):
            let randomNumber = removed.randomNumberGenerator.next()
            self = .init(state: .removedFromCache(removed))
            return randomNumber
        }
    }

    mutating func activate(with activation: Coresdk.WorkflowActivation.WorkflowActivation) {
        switch consume self.state {
        case .active(var active):
            active.isReplaying = activation.isReplaying
            active.now = activation.timestamp.date
            active.continueAsNewSuggested = activation.continueAsNewSuggested
            active.suggestContinueAsNewReasons = activation.suggestContinueAsNewReasons.map {
                SuggestContinueAsNewReason($0)
            }
            active.currentHistoryLength = Int(activation.historyLength)
            active.currentHistorySize = Int(activation.historySizeBytes)
            if activation.hasDeploymentVersionForCurrentTask {
                let version = activation.deploymentVersionForCurrentTask
                active.currentDeploymentVersion = DeploymentVersion(
                    deploymentName: version.deploymentName,
                    buildId: version.buildID
                )
            } else {
                active.currentDeploymentVersion = nil
            }
            self = .init(state: .active(active))
        case .removedFromCache:
            fatalError("Internal inconsistency: Activation received after the workflow was removed from the cache")
        }
    }

    /// Removes the workflow from the cache.
    ///
    /// Resumes every outstanding continuation with ``WorkflowRemovedFromCacheError``, and every await after this
    /// fails right away with the same error.
    mutating func removeFromCache() {
        switch consume self.state {
        case .active(let active):
            let activityContinuations = active.activityContinuations
            let waitConditionContinuations = active.waitConditionContinuations
            let timerContinuations = active.timerContinuations
            let childWorkflowStartContinuations = active.childWorkflowStartContinuations
            let externalWorkflowSignalContinuations = active.externalWorkflowSignalContinuations
            let externalWorkflowCancelContinuations = active.externalWorkflowCancelContinuations

            // Transition first, so that whatever runs from here on sees the workflow as removed.
            self = .init(
                state: .removedFromCache(
                    .init(
                        isReplaying: active.isReplaying,
                        now: active.now,
                        continueAsNewSuggested: active.continueAsNewSuggested,
                        suggestContinueAsNewReasons: active.suggestContinueAsNewReasons,
                        currentHistoryLength: active.currentHistoryLength,
                        currentHistorySize: active.currentHistorySize,
                        patchesNotified: active.patchesNotified,
                        patchesMemoized: active.patchesMemoized,
                        memo: active.memo,
                        searchAttributes: active.searchAttributes,
                        currentDetails: active.currentDetails,
                        currentDeploymentVersion: active.currentDeploymentVersion,
                        randomNumberGenerator: active.randomNumberGenerator
                    )
                )
            )

            let error = WorkflowRemovedFromCacheError()
            for continuation in activityContinuations {
                continuation.value.resume(throwing: error)
            }
            for continuation in waitConditionContinuations {
                continuation.value.1?.resume(throwing: error)
            }
            for continuation in timerContinuations {
                continuation.value.resume(throwing: error)
            }
            for continuation in childWorkflowStartContinuations {
                continuation.value.1.resume(throwing: error)
            }
            for continuation in externalWorkflowSignalContinuations {
                continuation.value.resume(throwing: error)
            }
            for continuation in externalWorkflowCancelContinuations {
                continuation.value.resume(throwing: error)
            }
        case .removedFromCache:
            fatalError("Internal inconsistency: Workflow removed from the cache twice")
        }
    }

    @discardableResult
    mutating func patch(_ id: String, _ deprecated: Bool) -> Bool {
        switch consume self.state {
        case .active(var active):
            if let patched = active.patchesMemoized[id] {
                self = .init(state: .active(active))
                return patched
            }

            let patched = !active.isReplaying || active.patchesNotified.contains(id)
            active.patchesMemoized[id] = patched

            if patched {
                active.commands.append(
                    .with {
                        $0.setPatchMarker = .with {
                            $0.patchID = id
                            $0.deprecated = deprecated
                        }
                    }
                )
            }

            self = .init(state: .active(active))
            return patched
        case .removedFromCache(var removed):
            // Answers as the active state would, without recording a marker since no command is sent anymore.
            if let patched = removed.patchesMemoized[id] {
                self = .init(state: .removedFromCache(removed))
                return patched
            }

            let patched = !removed.isReplaying || removed.patchesNotified.contains(id)
            removed.patchesMemoized[id] = patched
            self = .init(state: .removedFromCache(removed))
            return patched
        }
    }

    mutating func notifyHasPatch(_ id: String) {
        switch consume self.state {
        case .active(var active):
            active.patchesNotified.insert(id)
            self = .init(state: .active(active))
        case .removedFromCache:
            fatalError("Internal inconsistency: Patch notified after the workflow was removed from the cache")
        }
    }

    mutating func sleep(
        for duration: Duration,
        summary: Api.Common.V1.Payload?,
        sequenceNumber: UInt32,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.startTimer = .with {
                        $0.seq = sequenceNumber
                        $0.startToFireTimeout = .with {
                            $0.seconds = duration.components.seconds
                            $0.nanos = Int32(duration.components.attoseconds / 1_000_000_000)
                        }
                    }

                    if let summary {
                        $0.userMetadata.summary = summary
                    }
                }
            )
            active.timerContinuations[sequenceNumber] = continuation
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
            continuation.resume(throwing: WorkflowRemovedFromCacheError())
        }
    }

    mutating func fireTimer(_ fireTimer: Coresdk.WorkflowActivation.FireTimer) -> CheckedContinuation<Void, any Error>? {
        switch consume self.state {
        case .active(var active):
            guard let continuation = active.timerContinuations.removeValue(forKey: fireTimer.seq) else {
                self = .init(state: .active(active))
                return nil  // this races against the timer/workflow being cancelled as part of the same activation.
            }

            self = .init(state: .active(active))
            return continuation
        case .removedFromCache:
            fatalError("Internal inconsistency: Timer fired after the workflow was removed from the cache")
        }
    }

    mutating func cancelTimer(sequenceNumber: UInt32) -> CheckedContinuation<Void, any Error>? {
        switch consume self.state {
        case .active(var active):
            guard let continuation = active.timerContinuations.removeValue(forKey: sequenceNumber) else {
                self = .init(state: .active(active))
                return nil  // this races against the timer being fired as part of the same activation.
            }

            active.commands.append(
                .with {
                    $0.cancelTimer = .with {
                        $0.seq = sequenceNumber
                    }
                }
            )

            self = .init(state: .active(active))
            return continuation
        case .removedFromCache(let removed):
            // Every timer was resumed on removal.
            self = .init(state: .removedFromCache(removed))
            return nil
        }
    }

    mutating func handlerStarted(name: String, updateId: String?, unfinishedPolicy: HandlerUnfinishedPolicy) {
        switch consume self.state {
        case .active(var active):
            active.numberOfActiveHandlers += 1
            active.activeHandlerEntries.append(
                ActiveHandlerEntry(name: name, updateId: updateId, unfinishedPolicy: unfinishedPolicy)
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func handlerFinished(name: String, updateId: String?) {
        switch consume self.state {
        case .active(var active):
            active.numberOfActiveHandlers -= 1
            if let updateId {
                // For updates, match on updateId for precise identification
                if let index = active.activeHandlerEntries.firstIndex(where: { $0.updateId == updateId }) {
                    active.activeHandlerEntries.remove(at: index)
                }
            } else {
                // For signals, match on name (first matching entry)
                if let index = active.activeHandlerEntries.firstIndex(where: { $0.name == name && $0.updateId == nil }) {
                    active.activeHandlerEntries.remove(at: index)
                }
            }
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    func allHandlersFinished() -> Bool {
        switch self.state {
        case .active(let active):
            return active.numberOfActiveHandlers == 0
        case .removedFromCache:
            // Handlers aren't tracked anymore, they can only unwind.
            return true
        }
    }

    /// Returns the active handler entries that have the ``HandlerUnfinishedPolicy/warnAndAbandon`` policy.
    func unfinishedWarnHandlerEntries() -> [ActiveHandlerEntry] {
        switch self.state {
        case .active(let active):
            return active.activeHandlerEntries
                .filter { $0.unfinishedPolicy == .warnAndAbandon }
        case .removedFromCache:
            // A workflow that is removed from the cache doesn't finish, so there's nothing to warn about.
            return []
        }
    }

    mutating func condition(
        _ condition: @escaping () -> Bool
    ) -> UInt32 {
        switch consume self.state {
        case .active(var active):
            let id = active.nextConditionSequenceNumber
            active.nextConditionSequenceNumber += 1
            active.waitConditionContinuations[id] = (condition, nil)
            self = .init(state: .active(active))
            return id
        case .removedFromCache(let removed):
            // The condition is never checked again, `storeConditionContinuation` fails the wait right away.
            self = .init(state: .removedFromCache(removed))
            return 0
        }
    }

    mutating func storeConditionContinuation(
        id: UInt32,
        continuation: CheckedContinuation<Void, any Error>
    ) -> CheckedContinuation<Void, any Error>? {
        switch consume self.state {
        case .active(var active):
            guard active.waitConditionContinuations[id] == nil else {
                active.waitConditionContinuations[id]?.1 = continuation
                self = .init(state: .active(active))
                return nil
            }
            // There is no condition stored which means we already got cancelled
            self = .init(state: .active(active))
            return continuation
        case .removedFromCache(let removed):
            // Resumed here rather than returned, since `uncancellableCondition` requires `nil`.
            self = .init(state: .removedFromCache(removed))
            continuation.resume(throwing: WorkflowRemovedFromCacheError())
            return nil
        }
    }

    mutating func cancelConditionContinuation(
        id: UInt32
    ) -> CheckedContinuation<Void, any Error>? {
        switch consume self.state {
        case .active(var active):
            let continuation = active.waitConditionContinuations.removeValue(forKey: id)
            self = .init(state: .active(active))
            return continuation?.1
        case .removedFromCache(let removed):
            // Every wait condition was resumed on removal, and later ones are never stored.
            self = .init(state: .removedFromCache(removed))
            return nil
        }
    }

    mutating func scheduleActivityExecution(
        sequenceNumber: UInt32,
        activityType: String,
        options: ActivityExecutionOptions,
        workflowTaskQueue: String,
        headers: [String: Api.Common.V1.Payload],
        input: [Api.Common.V1.Payload],
        summary: Api.Common.V1.Payload?,
        continuation: CheckedContinuation<Coresdk.ActivityResult.ActivityResolution, any Error>
    ) {
        switch consume self.state {
        case .active(var active):
            active.activityContinuations[sequenceNumber] = continuation
            active.commands.append(
                .with {
                    switch options {
                    case let .remote(activityOptions):
                        $0.scheduleActivity = .init(
                            id: sequenceNumber,
                            activityType: activityType,
                            workflowTaskQueue: workflowTaskQueue,
                            headers: headers,
                            input: input,
                            options: activityOptions
                        )
                    case let .local(localActivityOptions, attempt, originalScheduleTime):
                        $0.scheduleLocalActivity = .init(
                            id: sequenceNumber,
                            activityType: activityType,
                            headers: headers,
                            input: input,
                            options: localActivityOptions,
                            attempt: attempt,
                            originalScheduleTime: originalScheduleTime
                        )
                    }

                    if let summary {
                        $0.userMetadata.summary = summary
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
            continuation.resume(throwing: WorkflowRemovedFromCacheError())
        }
    }

    mutating func cancelActivity(sequenceNumber: UInt32, isLocal: Bool) {
        switch consume self.state {
        case .active(var active):
            guard active.activityContinuations[sequenceNumber] != nil else {
                // we know this is not called before the activity continuation is persisted, therefore, activity was reported as completed
                // in the same activation as the workflow was cancelled.
                self = .init(state: .active(active))
                return
            }

            active.commands.append(
                .with {
                    if isLocal {
                        $0.requestCancelLocalActivity = .with {
                            $0.seq = sequenceNumber
                        }
                    } else {
                        $0.requestCancelActivity = .with {
                            $0.seq = sequenceNumber
                        }
                    }
                }
            )

            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func resolveActivity(
        _ resolveActivity: Coresdk.WorkflowActivation.ResolveActivity
    ) -> CheckedContinuation<Coresdk.ActivityResult.ActivityResolution, any Error>? {
        switch consume self.state {
        case .active(var active):
            // If the continuation wasn't there it means it was already cancelled.
            let maybeContinuation = active.activityContinuations.removeValue(forKey: resolveActivity.seq)
            self = .init(state: .active(active))
            return maybeContinuation
        case .removedFromCache:
            fatalError("Internal inconsistency: Activity resolved after the workflow was removed from the cache")
        }
    }

    func conditions() -> OrderedDictionary<UInt32, () -> Bool> {
        switch self.state {
        case .active(let active):
            return active.waitConditionContinuations.mapValues { $0.0 }
        case .removedFromCache:
            return [:]
        }
    }

    mutating func removeCondition(id: UInt32) -> CheckedContinuation<Void, any Error> {
        switch consume self.state {
        case .active(var active):
            let (_, continuation) = active.waitConditionContinuations.removeValue(forKey: id) ?? (nil, nil)
            guard let continuation else {
                // TODO: This might happen if the workflow worker gets cancelled while a workflow
                // is waiting for a condition and we then spin the workflow's executor again.
                fatalError("Internal inconsistency: No continuation found for wait condition with id \(id)")
            }
            self = .init(state: .active(active))
            return continuation
        case .removedFromCache:
            fatalError("Internal inconsistency: Wait condition resumed after the workflow was removed from the cache")
        }
    }

    mutating func queryFinished(id: String, temporalPayload: Api.Common.V1.Payload) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.respondToQuery = .with {
                        $0.queryID = id
                        $0.succeeded = .with {
                            $0.response = temporalPayload
                        }
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func queryFailed(id: String, failure: Api.Failure.V1.Failure) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.respondToQuery = .with {
                        $0.queryID = id
                        $0.failed = failure
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func updateAccepted(id: String) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.updateResponse = .with {
                        $0.protocolInstanceID = id
                        $0.accepted = .init()
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func updateCompleted(id: String, temporalPayload: Api.Common.V1.Payload) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.updateResponse = .with {
                        $0.protocolInstanceID = id
                        $0.completed = temporalPayload
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func updateRejected(id: String, failure: Api.Failure.V1.Failure) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.updateResponse = .with {
                        $0.protocolInstanceID = id
                        $0.rejected = failure
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func startChildWorkflow(
        sequenceNumber: UInt32,
        namespace: String,
        taskQueue: String,
        workflowName: String,
        headers: [String: Api.Common.V1.Payload],
        inputs: [Api.Common.V1.Payload],
        childWorkflowOptions: ChildWorkflowOptions,
        memo: [String: Api.Common.V1.Payload]?,
        staticSummary: Api.Common.V1.Payload?,
        staticDetails: Api.Common.V1.Payload?,
        state: UntypedChildWorkflowHandle.State,
        continuation: CheckedContinuation<(String, String), any Error>
    ) {
        switch consume self.state {
        case .active(var active):
            let workflowID = childWorkflowOptions.id ?? UUID.random(using: &active.randomNumberGenerator).uuidString
            let headers = active.headers.merging(headers) { $1 }
            active.commands.append(
                .with {
                    $0.startChildWorkflowExecution = .init(
                        sequenceNumber: sequenceNumber,
                        namespace: namespace,
                        workflowName: workflowName,
                        childWorkflowOptions: childWorkflowOptions,
                        generatedWorkflowID: workflowID,
                        taskQueue: taskQueue,
                        parentSearchAttributes: active.searchAttributes,
                        memo: memo,
                        headers: headers,
                        inputs: inputs
                    )

                    if staticSummary != nil || staticDetails != nil {
                        $0.userMetadata = .init()
                        if let staticSummary {
                            $0.userMetadata.summary = staticSummary
                        }
                        if let staticDetails {
                            $0.userMetadata.details = staticDetails
                        }
                    }
                }
            )
            active.childWorkflowStartContinuations[sequenceNumber] = (workflowID, continuation)
            active.childWorkflowResultStates[sequenceNumber] = state
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
            continuation.resume(throwing: WorkflowRemovedFromCacheError())
        }
    }

    mutating func cancelChildWorkflow(sequenceNumber: UInt32) {
        switch consume self.state {
        case .active(var active):
            guard
                active.childWorkflowStartContinuations.contains(where: { $0.key == sequenceNumber })
                    || active.childWorkflowResultStates.contains(where: { $0.key == sequenceNumber })
            else {
                // this races against the workflow being resolved as part of the same continuation.
                self = .init(state: .active(active))
                return
            }

            active.commands.append(
                .with {
                    $0.cancelChildWorkflowExecution = .with {
                        $0.childWorkflowSeq = sequenceNumber
                    }
                }
            )

            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func removeStartChildWorkflowContinuation(
        sequenceNumber: UInt32
    ) -> (String, CheckedContinuation<(String, String), any Error>) {
        switch consume self.state {
        case .active(var active):
            guard let (workflowID, continuation) = active.childWorkflowStartContinuations.removeValue(forKey: sequenceNumber) else {
                fatalError("Internal inconsistency: No continuation found for \(sequenceNumber)")
            }

            self = .init(state: .active(active))
            return (workflowID, continuation)
        case .removedFromCache:
            fatalError("Internal inconsistency: Child workflow start resolved after the workflow was removed from the cache")
        }
    }

    mutating func resolveChildWorkflowResult(
        sequenceNumber: UInt32
    ) -> UntypedChildWorkflowHandle.State {
        switch consume self.state {
        case .active(var active):
            guard let state = active.childWorkflowResultStates.removeValue(forKey: sequenceNumber) else {
                fatalError("Internal inconsistency: No state found for \(sequenceNumber)")
            }

            self = .init(state: .active(active))
            return state
        case .removedFromCache:
            fatalError("Internal inconsistency: Child workflow resolved after the workflow was removed from the cache")
        }
    }

    mutating func signalChildWorkflow(
        sequenceNumber: UInt32,
        childWorkflowID: String,
        signalName: String,
        headers: [String: Api.Common.V1.Payload],
        inputs: [Api.Common.V1.Payload],
        continuation: CheckedContinuation<Void, any Error>
    ) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.signalExternalWorkflowExecution = .with {
                        $0.seq = sequenceNumber
                        $0.childWorkflowID = childWorkflowID
                        $0.signalName = signalName
                        $0.args = inputs
                        $0.headers = headers
                    }
                }
            )

            active.externalWorkflowSignalContinuations[sequenceNumber] = continuation

            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
            continuation.resume(throwing: WorkflowRemovedFromCacheError())
        }
    }

    mutating func cancelExternalSignalWorkflow(sequenceNumber: UInt32) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.cancelSignalWorkflow = .with {
                        $0.seq = sequenceNumber
                    }
                }
            )

            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func removeExternalWorkflowContinuation(
        sequenceNumber: UInt32
    ) -> CheckedContinuation<Void, any Error> {
        switch consume self.state {
        case .active(var active):
            guard let continuation = active.externalWorkflowSignalContinuations.removeValue(forKey: sequenceNumber) else {
                fatalError("Internal inconsistency: No continuation found for \(sequenceNumber)")
            }

            self = .init(state: .active(active))
            return continuation
        case .removedFromCache:
            fatalError("Internal inconsistency: External workflow signal resolved after the workflow was removed from the cache")
        }
    }

    mutating func signalExternalWorkflow(
        sequenceNumber: UInt32,
        namespace: String,
        workflowID: String,
        runID: String?,
        signalName: String,
        headers: [String: Api.Common.V1.Payload],
        inputs: [Api.Common.V1.Payload],
        continuation: CheckedContinuation<Void, any Error>
    ) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.signalExternalWorkflowExecution = .with {
                        $0.seq = sequenceNumber
                        $0.workflowExecution = .with {
                            $0.namespace = namespace
                            $0.workflowID = workflowID
                            $0.runID = runID ?? ""
                        }
                        $0.signalName = signalName
                        $0.args = inputs
                        $0.headers = headers
                    }
                }
            )

            active.externalWorkflowSignalContinuations[sequenceNumber] = continuation

            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
            continuation.resume(throwing: WorkflowRemovedFromCacheError())
        }
    }

    mutating func requestCancelExternalWorkflow(
        sequenceNumber: UInt32,
        namespace: String,
        workflowID: String,
        runID: String?,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.requestCancelExternalWorkflowExecution = .with {
                        $0.seq = sequenceNumber
                        $0.workflowExecution = .with {
                            $0.namespace = namespace
                            $0.workflowID = workflowID
                            $0.runID = runID ?? ""
                        }
                    }
                }
            )

            active.externalWorkflowCancelContinuations[sequenceNumber] = continuation

            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
            continuation.resume(throwing: WorkflowRemovedFromCacheError())
        }
    }

    mutating func removeExternalWorkflowCancelContinuation(
        sequenceNumber: UInt32
    ) -> CheckedContinuation<Void, any Error> {
        switch consume self.state {
        case .active(var active):
            guard let continuation = active.externalWorkflowCancelContinuations.removeValue(forKey: sequenceNumber) else {
                fatalError("Internal inconsistency: No cancel continuation found for \(sequenceNumber)")
            }

            self = .init(state: .active(active))
            return continuation
        case .removedFromCache:
            fatalError("Internal inconsistency: External workflow cancel resolved after the workflow was removed from the cache")
        }
    }

    func isReplaying() -> Bool {
        switch state {
        case .active(let active): active.isReplaying
        case .removedFromCache(let removed): removed.isReplaying
        }
    }

    func now() -> Date {
        switch state {
        case .active(let active): active.now
        case .removedFromCache(let removed): removed.now
        }
    }

    func continueAsNewSuggested() -> Bool {
        switch state {
        case .active(let active): active.continueAsNewSuggested
        case .removedFromCache(let removed): removed.continueAsNewSuggested
        }
    }

    func suggestContinueAsNewReasons() -> [SuggestContinueAsNewReason] {
        switch state {
        case .active(let active): active.suggestContinueAsNewReasons
        case .removedFromCache(let removed): removed.suggestContinueAsNewReasons
        }
    }

    func currentHistorySize() -> Int {
        switch state {
        case .active(let active): active.currentHistorySize
        case .removedFromCache(let removed): removed.currentHistorySize
        }
    }

    func currentHistoryLength() -> Int {
        switch state {
        case .active(let active): active.currentHistoryLength
        case .removedFromCache(let removed): removed.currentHistoryLength
        }
    }

    func currentDeploymentVersion() -> DeploymentVersion? {
        switch state {
        case .active(let active): active.currentDeploymentVersion
        case .removedFromCache(let removed): removed.currentDeploymentVersion
        }
    }

    mutating func continueAsNew(_ continueAsNewError: ContinueAsNewError) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.continueAsNewWorkflowExecution = .init(continueAsNewError: continueAsNewError)
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func cancelWorkflowExecution() {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.cancelWorkflowExecution = .init()
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    // MARK: Memo

    func memo() -> [String: TemporalRawValue] {
        switch self.state {
        case .active(let active):
            return active.memo
        case .removedFromCache(let removed):
            return removed.memo
        }
    }

    mutating func upsertMemo(_ memo: [String: TemporalRawValue?]) {
        switch consume self.state {
        case .active(var active):
            for (key, value) in memo {
                guard let value else {
                    active.memo[key] = nil
                    continue
                }
                active.memo[key] = value
            }
            active.commands.append(
                .with {
                    $0.modifyWorkflowProperties = .with {
                        $0.upsertedMemo = .with {
                            $0.fields = memo.mapValues { $0.flatMap { $0.payload } ?? .init() }
                        }
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(var removed):
            // Applied locally so that `memo()` reads it back, but no longer sent.
            for (key, value) in memo {
                removed.memo[key] = value
            }
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func setMemo(_ memo: [String: TemporalRawValue]) {
        switch consume self.state {
        case .active(var active):
            active.memo = memo
            self = .init(state: .active(active))
        case .removedFromCache:
            fatalError("Internal inconsistency: Memo set after the workflow was removed from the cache")
        }
    }

    // MARK: Search Attributes

    mutating func setSearchAttributes(_ searchAttributes: SearchAttributeCollection) {
        switch consume state {
        case .active(var active):
            active.searchAttributes = searchAttributes
            self = .init(state: .active(active))
        case .removedFromCache:
            fatalError("Internal inconsistency: Search attributes set after the workflow was removed from the cache")
        }
    }

    func searchAttributes() -> SearchAttributeCollection {
        switch state {
        case .active(let active):
            return active.searchAttributes
        case .removedFromCache(let removed):
            return removed.searchAttributes
        }
    }

    mutating func upsertSearchAttributes(_ searchAttributes: SearchAttributeCollection) {
        switch consume state {
        case .active(var active):
            active.searchAttributes.upsert(with: searchAttributes)
            active.commands.append(
                .with {
                    $0.upsertWorkflowSearchAttributes = .with {
                        $0.searchAttributes = Api.Common.V1.SearchAttributes(searchAttributes)
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(var removed):
            // Applied locally so that `searchAttributes()` reads it back, but no longer sent.
            removed.searchAttributes.upsert(with: searchAttributes)
            self = .init(state: .removedFromCache(removed))
        }
    }

    // MARK: Current Details

    func currentDetails() -> String? {
        switch state {
        case .active(let active): active.currentDetails
        case .removedFromCache(let removed): removed.currentDetails
        }
    }

    mutating func setCurrentDetails(_ currentDetails: String?) {
        switch consume state {
        case .active(var active):
            active.currentDetails = currentDetails
            self = .init(state: .active(active))
        case .removedFromCache(var removed):
            removed.currentDetails = currentDetails
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func workflowFinished(temporalPayload: Api.Common.V1.Payload) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.completeWorkflowExecution = .with {
                        $0.result = temporalPayload
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func workflowFinished(failure: Api.Failure.V1.Failure) {
        switch consume self.state {
        case .active(var active):
            active.commands.append(
                .with {
                    $0.failWorkflowExecution = .with {
                        $0.failure = failure
                    }
                }
            )
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    mutating func workflowTaskFailed(failure: Api.Failure.V1.Failure) {
        switch consume self.state {
        case .active(var active):
            active.activationFailure = failure
            self = .init(state: .active(active))
        case .removedFromCache(let removed):
            self = .init(state: .removedFromCache(removed))
        }
    }

    enum CommandsAction {
        case sendCommands([Coresdk.WorkflowCommands.WorkflowCommand])
        case failActivation(Api.Failure.V1.Failure)
    }
    mutating func commands() -> CommandsAction {
        switch consume self.state {
        case .active(var active):
            guard let activationFailure = active.activationFailure else {
                let commands = active.commands
                active.commands = []
                self = .init(state: .active(active))
                return .sendCommands(commands)
            }
            active.activationFailure = nil
            self = .init(state: .active(active))
            return .failActivation(activationFailure)
        case .removedFromCache:
            fatalError("Internal inconsistency: Commands requested after the workflow was removed from the cache")
        }
    }
}
