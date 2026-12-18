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
#else
import struct Foundation.Date
#endif

// This type is unchecked Sendable since it enforces the safe access
// by checking that every call from a workflow context is coming from
// the right executor.
// All calls from the workflow runner must happen off the executor.
// This is fine though since we manually run the jobs of the executor so no
// concurrent access can happen.
package final class WorkflowStateMachineStorage: @unchecked Sendable {
    private var stateMachine: WorkflowStateMachine {
        _read {
            // Read-only access is allowed in frozen state, therefore, impose a more lenient check here.
            self.ensureOnExecutor()
            yield self._stateMachine
        }
        _modify {
            // mutating methods might add commands which is not allowed when context is frozen.
            self.ensureOnExecutor()
            yield &self._stateMachine
        }
    }
    private var _stateMachine = WorkflowStateMachine()
    private let payloadConverter: any PayloadConverter
    private let failureConverter: any FailureConverter
    private let executor: WorkflowTaskExecutor

    package init(
        executor: WorkflowTaskExecutor,
        payloadConverter: any PayloadConverter,
        failureConverter: any FailureConverter
    ) {
        self.executor = executor
        self.payloadConverter = payloadConverter
        self.failureConverter = failureConverter
    }

    func updateRandomnessSeed(_ seed: UInt64) {
        self.stateMachine.updateRandomnessSeed(seed)
    }

    func generateNextRandomNumber() -> UInt64 {
        return self.stateMachine.generateNextRandomNumber()
    }

    func sleep(for duration: Duration, summary: String?) async throws {
        // If we are already cancelled no point in scheduling a timer
        if Task.isCancelled {
            throw CanceledError(
                message: "Task cancelled before sleep started"
            )
        }

        if duration < .zero {
            throw ArgumentError(message: "Sleep duration cannot be less than 0")
        }

        // If duration is zero, we make it one millisecond. It was decided a 0 duration still makes
        // a timer to ensure determinism if a timer's duration is altered from non-zero to zero or vice versa.
        // This is something that other SDKs do as well so that zero timers are creating events in temporal.
        var duration = duration
        if duration == .zero {
            duration = .milliseconds(1)
        }

        let convertedSummary = try summary.flatMap { try self.payloadConverter.convertValue($0) }

        let sequenceNumber = self.stateMachine.nextTimerSequenceNumber()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.stateMachine.sleep(
                    for: duration,
                    summary: convertedSummary,
                    sequenceNumber: sequenceNumber,
                    continuation: continuation
                )
            }
        } onCancel: {
            // We don't have to handle the case that this gets called before the operation
            // since we are checking at the beginning of the method if we are already cancelled
            // and the workflow's task can only get cancelled by the workflow instance.
            self.stateMachine.cancelTimer(sequenceNumber: sequenceNumber)?.resume(
                throwing: CanceledError(
                    message: "Sleep cancelled"
                )
            )
        }
    }

    func patch(_ id: String) -> Bool {
        self.stateMachine.patch(id, false)
    }

    func deprecatePatch(_ id: String) {
        self.stateMachine.patch(id, true)
    }

    func notifyHasPatch(_ notifyHasPatch: Coresdk.WorkflowActivation.NotifyHasPatch) {
        self.stateMachine.notifyHasPatch(notifyHasPatch.patchID)
    }

    func fireTimer(_ fireTimer: Coresdk.WorkflowActivation.FireTimer) {
        self.stateMachine.fireTimer(fireTimer)?.resume()
    }

    func handlerStarted(name: String, updateId: String?, unfinishedPolicy: HandlerUnfinishedPolicy) {
        self.stateMachine.handlerStarted(name: name, updateId: updateId, unfinishedPolicy: unfinishedPolicy)
    }

    func handlerFinished(name: String, updateId: String?) {
        self.stateMachine.handlerFinished(name: name, updateId: updateId)
    }

    func allHandlersFinished() -> Bool {
        // This is expected to be called from the workflow instance
        // since that is running all the wait conditions.
        return self.stateMachine.allHandlersFinished()
    }

    func withCancellationShield<Result: Sendable>(_ operation: () async throws -> Result) async throws -> Result {
        // Typed explicitly, since `withoutActuallyEscaping` would otherwise run it `@concurrent` instead of on the
        // caller's isolation, see https://github.com/swiftlang/swift/issues/84591
        let shield: nonisolated(nonsending) (@escaping () async throws -> Result) async throws -> Result = { escapingOperation in
            nonisolated(unsafe) let unsafeEscapingOperation = escapingOperation
            return try await Task(executorPreference: self.executor) { @Sendable in try await unsafeEscapingOperation() }.value
        }
        return try await withoutActuallyEscaping(operation, do: shield)
    }

    func condition(_ condition: () -> Bool) async throws {
        // Typed explicitly, since `withoutActuallyEscaping` would otherwise run it `@concurrent` instead of on the
        // caller's isolation, see https://github.com/swiftlang/swift/issues/84591
        let wait: nonisolated(nonsending) (@escaping () -> Bool) async throws -> Void = { escapingCondition in
            let id = self.stateMachine.condition(escapingCondition)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let continuation = self.stateMachine.storeConditionContinuation(id: id, continuation: continuation)

                    // We use the same error message, we cannot predict which resume comes first due to an expected race condition,
                    // where the onCancel removes the condition but this resume is scheduled first.
                    continuation?.resume(throwing: CanceledError(message: "Wait condition cancelled"))
                }
            } onCancel: {
                // We should ensure this during runtime by giving the instance a separate executor which we can assert on.
                let continuation = self.stateMachine.cancelConditionContinuation(id: id)
                continuation?.resume(throwing: CanceledError(message: "Wait condition cancelled"))
            }
        }
        try await withoutActuallyEscaping(condition, do: wait)
    }

    func removeFromCache() {
        stateMachine.removeFromCache()
    }

    func uncancellableCondition(_ condition: @escaping () -> Bool) async throws {
        let id = self.stateMachine.condition(condition)
        // The continuation cannot be cancelled by Task cancellation, but it can be terminated
        // by workflow eviction (`removeFromCache`), which resumes pending
        // continuations with `WorkflowRemovedFromCacheError`. Callers must handle that error.
        // After the eviction, the state machine resumes the continuation itself and returns `nil`.
        try await withCheckedThrowingContinuation { continuation in
            let continuation = self.stateMachine.storeConditionContinuation(id: id, continuation: continuation)
            precondition(continuation == nil, "The continuation is uncancellable so it must not be returned here")
        }
    }

    func executeActivity(
        activityType: String,
        options: ActivityExecutionOptions,
        workflowTaskQueue: String,
        headers: [String: Api.Common.V1.Payload],
        input: [Api.Common.V1.Payload]
    ) async throws -> Api.Common.V1.Payload {
        if Task.isCancelled {
            throw CanceledError(message: "Activity cancelled before scheduled")
        }

        let convertedSummary = try options.summary.flatMap { try self.payloadConverter.convertValue($0) }

        var options = options
        let isLocal = options.isLocal
        while true {
            let sequenceNumber = self.stateMachine.nextActivitySequenceNumber()
            let result = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.stateMachine.scheduleActivityExecution(
                        sequenceNumber: sequenceNumber,
                        activityType: activityType,
                        options: options,
                        workflowTaskQueue: workflowTaskQueue,
                        headers: headers,
                        input: input,
                        summary: convertedSummary,
                        continuation: continuation
                    )
                }
            } onCancel: {
                // No need to worry about this being called before the actual operation as we check earlier in the method and there are no possible
                // suspension points.
                self.stateMachine.cancelActivity(sequenceNumber: sequenceNumber, isLocal: isLocal)
            }

            switch result.status {
            case .completed(let completed):
                return completed.result
            case .failed(let failed):
                let error = self.failureConverter.convertFailure(
                    failed.failure,
                    payloadConverter: self.payloadConverter
                )
                throw error
            case .cancelled(let cancelled):
                let error = self.failureConverter.convertFailure(
                    cancelled.failure,
                    payloadConverter: self.payloadConverter
                )
                throw error
            case .backoff(let backoff):
                try await self.sleep(for: .init(backoff.backoffDuration), summary: "LocalActivityBackoff")
                options = options.withBackoff(backoff)
            case .none:
                throw UnknownError(message: "Unknown activity resolution status")
            }
        }
    }

    func resolveActivity(_ resolveActivity: Coresdk.WorkflowActivation.ResolveActivity) {
        guard let continuation = self.stateMachine.resolveActivity(resolveActivity) else {
            // If there is no continuation the activity was cancelled and the cancellation was already reported to the workflow.
            return
        }

        continuation.resume(returning: resolveActivity.result)
    }

    func conditions() -> OrderedDictionary<UInt32, () -> Bool> {
        return self.stateMachine.conditions()
    }

    func resumeCondition(id: UInt32) {
        self.stateMachine.removeCondition(id: id).resume()
    }

    func queryFinished(id: String, temporalPayload: Api.Common.V1.Payload) {
        self.stateMachine.queryFinished(id: id, temporalPayload: temporalPayload)
    }

    func queryFailed(id: String, failure: Api.Failure.V1.Failure) {
        self.stateMachine.queryFailed(id: id, failure: failure)
    }

    func updateAccepted(id: String) {
        self.stateMachine.updateAccepted(id: id)
    }

    func updateCompleted(id: String, temporalPayload: Api.Common.V1.Payload) {
        self.stateMachine.updateCompleted(id: id, temporalPayload: temporalPayload)
    }

    func updateRejected(id: String, failure: Api.Failure.V1.Failure) {
        self.stateMachine.updateRejected(id: id, failure: failure)
    }

    func startChildWorkflow(
        namespace: String,
        taskQueue: String,
        workflowName: String,
        headers: [String: Api.Common.V1.Payload],
        inputs: [Api.Common.V1.Payload],
        childWorkflowOptions: ChildWorkflowOptions,
        interceptors: [any WorkflowOutboundInterceptor]
    ) async throws -> UntypedChildWorkflowHandle {
        // If we are already cancelled no point in scheduling a timer
        if Task.isCancelled {
            throw CanceledError(
                message: "Task cancelled before child workflow scheduled"
            )
        }

        let childWorkflowMemo: [String: Api.Common.V1.Payload]?
        if let memo = childWorkflowOptions.memo {
            var temporalPayloads: [String: Api.Common.V1.Payload] = [:]
            for (key, value) in memo {
                do {
                    temporalPayloads[key] = try self.payloadConverter.convertValue(value)
                } catch {
                    throw ArgumentError(message: "Failed to convert memo '\(key)' for child workflow '\(workflowName)'. Underlying error \(error)")
                }
            }
            childWorkflowMemo = temporalPayloads
        } else {
            childWorkflowMemo = nil
        }

        let convertedStaticSummary = try childWorkflowOptions.staticSummary.flatMap {
            try self.payloadConverter.convertValue($0)
        }
        let convertedStaticDetails = try childWorkflowOptions.staticDetails.flatMap {
            try self.payloadConverter.convertValue($0)
        }

        let sequenceNumber = self.stateMachine.nextChildWorkflowSequenceNumber()
        let state = UntypedChildWorkflowHandle.State(resolutionState: .unresolved(sequenceNumber: sequenceNumber))
        let (workflowID, firstExecutionRunID) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.stateMachine.startChildWorkflow(
                    sequenceNumber: sequenceNumber,
                    namespace: namespace,
                    taskQueue: taskQueue,
                    workflowName: workflowName,
                    headers: headers,
                    inputs: inputs,
                    childWorkflowOptions: childWorkflowOptions,
                    memo: childWorkflowMemo,
                    staticSummary: convertedStaticSummary,
                    staticDetails: convertedStaticDetails,
                    state: state,
                    continuation: continuation
                )
            }
        } onCancel: {
            // We don't have to handle the case that this gets called before the operation
            // since we are checking at the beginning of the method if we are already cancelled
            // and the workflow's task can only get cancelled by the workflow or workflow instance.
            // TODO: Ensure the above
            self.stateMachine.cancelChildWorkflow(sequenceNumber: sequenceNumber)
        }

        return UntypedChildWorkflowHandle(
            id: workflowID,
            firstExecutionRunID: firstExecutionRunID,
            state: state,
            stateMachine: self,
            executor: self.executor,
            interceptors: interceptors,
            payloadConverter: self.payloadConverter,
            failureConverter: self.failureConverter
        )
    }

    func resolveStartChildWorkflow(
        _ resolveChildWorkflowExecutionStart: Coresdk.WorkflowActivation.ResolveChildWorkflowExecutionStart
    ) async {
        let (workflowID, continuation) = self.stateMachine.removeStartChildWorkflowContinuation(
            sequenceNumber: resolveChildWorkflowExecutionStart.seq
        )

        switch resolveChildWorkflowExecutionStart.status {
        case .succeeded(let succeeded):
            continuation.resume(returning: (workflowID, succeeded.runID))
        case .failed(let failed):
            switch failed.cause {
            case .workflowAlreadyExists:
                continuation.resume(throwing: WorkflowAlreadyStartedError(workflowID: workflowID, runID: "", workflowName: failed.workflowType))
            case .unspecified, .UNRECOGNIZED:
                continuation.resume(
                    throwing: UnknownError(message: "Unknown child start fail cause \(failed.cause)")
                )
            }
        case .cancelled(let cancelled):
            continuation.resume(
                throwing: self.failureConverter.convertFailure(
                    cancelled.failure,
                    payloadConverter: self.payloadConverter
                )
            )
        case .none:
            continuation.resume(
                throwing: UnknownError(message: "Unknown start child workflow resolution status")
            )
        }
    }

    func resolveChildWorkflowResult(
        sequenceNumber: UInt32,
        result: Coresdk.ChildWorkflow.ChildWorkflowResult
    ) {
        let state = self.stateMachine.resolveChildWorkflowResult(
            sequenceNumber: sequenceNumber
        )
        state.resolutionState = .resolved(result: result)
    }

    func cancelChildWorkflow(sequenceNumber: UInt32) {
        self.stateMachine.cancelChildWorkflow(sequenceNumber: sequenceNumber)
    }

    func signalChildWorkflow(
        childWorkflowID: String,
        signalName: String,
        headers: [String: Api.Common.V1.Payload],
        inputs: [Api.Common.V1.Payload]
    ) async throws {
        // If we are already cancelled no point in scheduling a timer
        if Task.isCancelled {
            throw CanceledError(
                message: "Task cancelled before signal scheduled"
            )
        }

        let sequenceNumber = self.stateMachine.nextExternalSignalSequenceNumber()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.stateMachine.signalChildWorkflow(
                    sequenceNumber: sequenceNumber,
                    childWorkflowID: childWorkflowID,
                    signalName: signalName,
                    headers: headers,
                    inputs: inputs,
                    continuation: continuation
                )
            }
        } onCancel: {
            // We don't have to handle the case that this gets called before the operation
            // since we are checking at the beginning of the method if we are already cancelled
            // and the workflow's task can only get cancelled by the workflow instance.
            self.stateMachine.cancelExternalSignalWorkflow(sequenceNumber: sequenceNumber)
        }
    }

    func resolveExternalWorkflowSignal(
        _ resolveSignalExternalWorkflow: Coresdk.WorkflowActivation.ResolveSignalExternalWorkflow
    ) async {
        let continuation = self.stateMachine.removeExternalWorkflowContinuation(sequenceNumber: resolveSignalExternalWorkflow.seq)

        if resolveSignalExternalWorkflow.hasFailure {
            let error = self.failureConverter.convertFailure(
                resolveSignalExternalWorkflow.failure,
                payloadConverter: self.payloadConverter
            )
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    func signalExternalWorkflow(
        namespace: String,
        workflowID: String,
        runID: String?,
        signalName: String,
        headers: [String: Api.Common.V1.Payload],
        inputs: [Api.Common.V1.Payload]
    ) async throws {
        if Task.isCancelled {
            throw CanceledError(
                message: "Task cancelled before signal scheduled"
            )
        }

        let sequenceNumber = self.stateMachine.nextExternalSignalSequenceNumber()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.stateMachine.signalExternalWorkflow(
                    sequenceNumber: sequenceNumber,
                    namespace: namespace,
                    workflowID: workflowID,
                    runID: runID,
                    signalName: signalName,
                    headers: headers,
                    inputs: inputs,
                    continuation: continuation
                )
            }
        } onCancel: {
            self.stateMachine.cancelExternalSignalWorkflow(sequenceNumber: sequenceNumber)
        }
    }

    func cancelExternalWorkflow(
        namespace: String,
        workflowID: String,
        runID: String?
    ) async throws {
        if Task.isCancelled {
            throw CanceledError(
                message: "Task cancelled before cancel request scheduled"
            )
        }

        let sequenceNumber = self.stateMachine.nextExternalCancelSequenceNumber()
        try await withCheckedThrowingContinuation { continuation in
            self.stateMachine.requestCancelExternalWorkflow(
                sequenceNumber: sequenceNumber,
                namespace: namespace,
                workflowID: workflowID,
                runID: runID,
                continuation: continuation
            )
        }
    }

    func resolveRequestCancelExternalWorkflow(
        _ resolveRequestCancelExternalWorkflow: Coresdk.WorkflowActivation.ResolveRequestCancelExternalWorkflow
    ) async {
        let continuation = self.stateMachine.removeExternalWorkflowCancelContinuation(
            sequenceNumber: resolveRequestCancelExternalWorkflow.seq
        )

        if resolveRequestCancelExternalWorkflow.hasFailure {
            let error = self.failureConverter.convertFailure(
                resolveRequestCancelExternalWorkflow.failure,
                payloadConverter: self.payloadConverter
            )
            continuation.resume(throwing: error)
        } else {
            continuation.resume()
        }
    }

    func workflowFinished(temporalPayload: Api.Common.V1.Payload) {
        self.stateMachine.workflowFinished(temporalPayload: temporalPayload)
    }

    func workflowFinished(failure: Api.Failure.V1.Failure) {
        self.stateMachine.workflowFinished(failure: failure)
    }

    func workflowTaskFailed(failure: Api.Failure.V1.Failure) {
        self.stateMachine.workflowTaskFailed(failure: failure)
    }

    func activate(with activation: Coresdk.WorkflowActivation.WorkflowActivation) {
        self.stateMachine.activate(with: activation)
    }

    func isReplaying() -> Bool {
        return self.stateMachine.isReplaying()
    }

    func unfinishedWarnHandlerEntries() -> [WorkflowStateMachine.ActiveHandlerEntry] {
        return self.stateMachine.unfinishedWarnHandlerEntries()
    }

    func now() -> Date {
        return self.stateMachine.now()
    }

    func continueAsNewSuggested() -> Bool {
        return self.stateMachine.continueAsNewSuggested()
    }

    func suggestContinueAsNewReasons() -> [SuggestContinueAsNewReason] {
        return self.stateMachine.suggestContinueAsNewReasons()
    }

    func currentHistorySize() -> Int {
        return self.stateMachine.currentHistorySize()
    }

    func currentHistoryLength() -> Int {
        return self.stateMachine.currentHistoryLength()
    }

    func currentDeploymentVersion() -> DeploymentVersion? {
        return self.stateMachine.currentDeploymentVersion()
    }

    // MARK: Memo

    func memo() -> [String: TemporalRawValue] {
        return self.stateMachine.memo()
    }

    func upsertMemo(_ memo: [String: TemporalRawValue?]) {
        self.stateMachine.upsertMemo(memo)
    }

    func setMemo(_ memo: [String: TemporalRawValue]) {
        self.stateMachine.setMemo(memo)
    }

    // MARK: Search Attributes

    func setSearchAttributes(_ searchAttributes: SearchAttributeCollection) {
        self.stateMachine.setSearchAttributes(searchAttributes)
    }

    func searchAttributes() -> SearchAttributeCollection {
        return stateMachine.searchAttributes()
    }

    func upsertSearchAttributes(_ searchAttributes: SearchAttributeCollection) {
        self.stateMachine.upsertSearchAttributes(searchAttributes)
    }

    // MARK: Current Details

    func currentDetails() -> String? {
        return stateMachine.currentDetails()
    }

    func setCurrentDetails(_ currentDetails: String?) {
        self.stateMachine.setCurrentDetails(currentDetails)
    }

    func continueAsNew(_ continueAsNewError: ContinueAsNewError) {
        self.stateMachine.continueAsNew(continueAsNewError)
    }

    func cancelWorkflowExecution() {
        self.stateMachine.cancelWorkflowExecution()
    }

    func commands() -> WorkflowStateMachine.CommandsAction {
        return self.stateMachine.commands()
    }

    func isOnExecutor() -> Bool {
        // This is using custom logic instead of preconditionIsolated to ensure
        // the error messages are printed on crash.
        return withUnsafeCurrentTask { currentTask in
            guard let currentTask else {
                fatalError("Current task not found")
            }
            guard currentTask.unownedTaskExecutor == executor.asUnownedTaskExecutor() else {
                return false
            }
            return true
        }
    }

    private func ensureOnExecutor() {
        // Allow access if the workflow instance itself is modifying the state
        if WorkflowInstance.isOnWorkflowInstance {
            return
        }

        guard self.isOnExecutor() else {
            fatalError("Current task executor mismatch")
        }
    }
}
