//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift Temporal SDK open source project
//
// Copyright (c) 2026 Apple Inc. and the Swift Temporal SDK project authors
// Licensed under MIT License
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift Temporal SDK project authors
//
// SPDX-License-Identifier: MIT
//
//===----------------------------------------------------------------------===//

import Testing

@testable import Temporal

/// Once a workflow is removed from the cache no activation resolves an await anymore, so every await must fail
/// right away for the workflow to unwind.
@Suite(.timeLimit(.minutes(1)))
struct WorkflowStateMachineRemovedFromCacheTests {
    @Test
    func removeFromCacheFailsOutstandingAwaits() async {
        var stateMachine = WorkflowStateMachine()
        let conditionID = stateMachine.condition { false }
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                #expect(stateMachine.storeConditionContinuation(id: conditionID, continuation: continuation) == nil)
                stateMachine.removeFromCache()
            }
        }
    }

    @Test
    func sleepFails() async {
        var stateMachine = WorkflowStateMachine()
        stateMachine.removeFromCache()
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                stateMachine.sleep(
                    for: .seconds(1),
                    summary: nil,
                    sequenceNumber: stateMachine.nextTimerSequenceNumber(),
                    continuation: continuation
                )
            }
        }
        #expect(stateMachine.cancelTimer(sequenceNumber: 0) == nil)
    }

    @Test
    func conditionFails() async {
        var stateMachine = WorkflowStateMachine()
        stateMachine.removeFromCache()
        let conditionID = stateMachine.condition { true }
        #expect(Array(stateMachine.conditions()).isEmpty)
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                // Resumed by the state machine itself, as `uncancellableCondition` requires.
                #expect(stateMachine.storeConditionContinuation(id: conditionID, continuation: continuation) == nil)
            }
        }
        #expect(stateMachine.cancelConditionContinuation(id: conditionID) == nil)
    }

    @Test
    func activityFails() async {
        var stateMachine = WorkflowStateMachine()
        stateMachine.removeFromCache()
        let sequenceNumber = stateMachine.nextActivitySequenceNumber()
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                stateMachine.scheduleActivityExecution(
                    sequenceNumber: sequenceNumber,
                    activityType: "Activity",
                    options: .remote(.init(startToCloseTimeout: .seconds(10))),
                    workflowTaskQueue: "TaskQueue",
                    headers: [:],
                    input: [],
                    summary: nil,
                    continuation: continuation
                )
            }
        }
        stateMachine.cancelActivity(sequenceNumber: sequenceNumber, isLocal: false)
    }

    @Test
    func childWorkflowStartFails() async {
        var stateMachine = WorkflowStateMachine()
        stateMachine.removeFromCache()
        let sequenceNumber = stateMachine.nextChildWorkflowSequenceNumber()
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                stateMachine.startChildWorkflow(
                    sequenceNumber: sequenceNumber,
                    namespace: "default",
                    taskQueue: "TaskQueue",
                    workflowName: "Child",
                    headers: [:],
                    inputs: [],
                    childWorkflowOptions: .init(),
                    memo: nil,
                    staticSummary: nil,
                    staticDetails: nil,
                    state: .init(resolutionState: .unresolved(sequenceNumber: sequenceNumber)),
                    continuation: continuation
                )
            }
        }
        stateMachine.cancelChildWorkflow(sequenceNumber: sequenceNumber)
    }

    @Test
    func childWorkflowSignalFails() async {
        var stateMachine = WorkflowStateMachine()
        stateMachine.removeFromCache()
        let sequenceNumber = stateMachine.nextExternalSignalSequenceNumber()
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                stateMachine.signalChildWorkflow(
                    sequenceNumber: sequenceNumber,
                    childWorkflowID: "Child",
                    signalName: "Signal",
                    headers: [:],
                    inputs: [],
                    continuation: continuation
                )
            }
        }
        stateMachine.cancelExternalSignalWorkflow(sequenceNumber: sequenceNumber)
    }

    @Test
    func externalWorkflowSignalFails() async {
        var stateMachine = WorkflowStateMachine()
        stateMachine.removeFromCache()
        let sequenceNumber = stateMachine.nextExternalSignalSequenceNumber()
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                stateMachine.signalExternalWorkflow(
                    sequenceNumber: sequenceNumber,
                    namespace: "default",
                    workflowID: "External",
                    runID: nil,
                    signalName: "Signal",
                    headers: [:],
                    inputs: [],
                    continuation: continuation
                )
            }
        }
        stateMachine.cancelExternalSignalWorkflow(sequenceNumber: sequenceNumber)
    }

    @Test
    func externalWorkflowCancelFails() async {
        var stateMachine = WorkflowStateMachine()
        stateMachine.removeFromCache()
        await #expect(throws: WorkflowRemovedFromCacheError.self) {
            try await withCheckedThrowingContinuation { continuation in
                stateMachine.requestCancelExternalWorkflow(
                    sequenceNumber: stateMachine.nextExternalCancelSequenceNumber(),
                    namespace: "default",
                    workflowID: "External",
                    runID: nil,
                    continuation: continuation
                )
            }
        }
    }

    @Test
    func valuesSurviveRemoval() {
        var stateMachine = WorkflowStateMachine()
        stateMachine.setMemo(["key": .init(.init())])
        stateMachine.setCurrentDetails("details")
        stateMachine.updateRandomnessSeed(42)
        var expectedRandomNumbers = PCGRandomNumberGenerator(seed: 42)
        #expect(stateMachine.generateNextRandomNumber() == expectedRandomNumbers.next())
        let now = stateMachine.now()

        stateMachine.removeFromCache()

        #expect(Array(stateMachine.memo().keys) == ["key"])
        #expect(stateMachine.currentDetails() == "details")
        #expect(stateMachine.now() == now)
        #expect(stateMachine.isReplaying() == false)
        #expect(stateMachine.generateNextRandomNumber() == expectedRandomNumbers.next())
        stateMachine.setCurrentDetails("updated")
        #expect(stateMachine.currentDetails() == "updated")
    }

    @Test
    func handlersCountAsFinished() {
        var stateMachine = WorkflowStateMachine()
        stateMachine.handlerStarted(name: "Signal", updateId: nil, unfinishedPolicy: .warnAndAbandon)

        stateMachine.removeFromCache()

        #expect(stateMachine.allHandlersFinished() == true)
        #expect(stateMachine.unfinishedWarnHandlerEntries().count == 0)
        stateMachine.handlerFinished(name: "Signal", updateId: nil)
        #expect(stateMachine.allHandlersFinished() == true)
    }

    @Test
    func patchKeepsItsAnswer() {
        var stateMachine = WorkflowStateMachine()
        #expect(stateMachine.patch("before", false) == true)

        stateMachine.removeFromCache()

        #expect(stateMachine.patch("before", false) == true)
        // Not replaying, so a patch seen for the first time applies, as it would before the removal.
        #expect(stateMachine.patch("after", false) == true)
    }

    @Test
    func patchAnswersFromPatchesSeenInReplay() {
        var stateMachine = WorkflowStateMachine()
        var activation = Coresdk.WorkflowActivation.WorkflowActivation()
        activation.isReplaying = true
        stateMachine.activate(with: activation)
        stateMachine.notifyHasPatch("notified")

        stateMachine.removeFromCache()

        #expect(stateMachine.patch("notified", false) == true)
        #expect(stateMachine.patch("unknown", false) == false)
    }

    @Test
    func upsertsApplyLocally() {
        var stateMachine = WorkflowStateMachine()
        stateMachine.setMemo(["removed": .init(.init()), "kept": .init(.init())])

        stateMachine.removeFromCache()

        stateMachine.upsertMemo(["removed": nil, "added": .init(.init())])
        #expect(Set(stateMachine.memo().keys) == ["kept", "added"])

        let key = SearchAttributeKey<String>.keyword("Key")
        stateMachine.upsertSearchAttributes(.init { $0[key] = "value" })
        #expect(stateMachine.searchAttributes()[key] == "value")
    }
}
