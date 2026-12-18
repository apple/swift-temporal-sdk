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

import SwiftProtobuf
import Synchronization
import Temporal
import Testing

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// A bridge worker that hands out a fixed list of activations and records the completions it receives.
///
/// Polling throws ``ActivationsExhausted`` once all activations were handed out, which stops the workflow worker.
private final class ScriptedBridgeWorker: BridgeWorkerProtocol {
    struct ActivationsExhausted: Error {}

    private let activations: Mutex<[Coresdk.WorkflowActivation.WorkflowActivation]>
    private let recordedCompletions = Mutex<[Coresdk.WorkflowCompletion.WorkflowActivationCompletion]>([])

    var completions: [Coresdk.WorkflowCompletion.WorkflowActivationCompletion] {
        self.recordedCompletions.withLock { $0 }
    }

    init(activations: [Coresdk.WorkflowActivation.WorkflowActivation]) {
        self.activations = .init(activations)
    }

    init(
        client: borrowing Temporal.BridgeClient,
        configuration: Temporal.TemporalWorker.Configuration,
        hasActivities: Bool,
        workflows: [any WorkflowDefinition.Type]
    ) throws {
        fatalError("Not implemented for workflow initialization failure tests")
    }

    func initiateShutdown() {}
    func finalizeShutdown() async throws {}

    func pollWorkflowActivation() async throws -> Coresdk.WorkflowActivation.WorkflowActivation {
        guard let activation = self.activations.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else {
            throw ActivationsExhausted()
        }
        return activation
    }

    func completeWorkflowActivation(completion: Coresdk.WorkflowCompletion.WorkflowActivationCompletion) async throws {
        self.recordedCompletions.withLock { $0.append(completion) }
    }

    func pollActivityTask() async throws -> Coresdk.ActivityTask.ActivityTask { fatalError() }
    func completeActivityTask(_ completion: Coresdk.ActivityTaskCompletion) async throws { fatalError() }
    func recordActivityHeartbeat(_ heartbeat: Coresdk.ActivityHeartbeat) throws { fatalError() }
}

@Suite
struct WorkflowInitializationFailureTests {
    @Workflow
    struct VoidInputWorkflow {
        func run(context: WorkflowContext<Self>, input: Void) async throws {}
    }

    /// Runs a workflow worker that lists `Error` as a workflow failure error type on the activation and
    /// returns the completion it sent.
    func completion(
        of activation: Coresdk.WorkflowActivation.WorkflowActivation
    ) async throws -> Coresdk.WorkflowCompletion.WorkflowActivationCompletion {
        let bridgeWorker = ScriptedBridgeWorker(activations: [activation])
        var configuration = TemporalWorker.Configuration(
            namespace: "default",
            taskQueue: "tq",
            instrumentation: .init(serverHostname: "localhost")
        )
        configuration.workflowFailureErrorTypes = [(any Error).self]
        let worker = try WorkflowWorker(
            worker: bridgeWorker,
            configuration: configuration,
            workflows: [VoidInputWorkflow.self]
        )

        await #expect(throws: ScriptedBridgeWorker.ActivationsExhausted.self) {
            try await worker.run()
        }
        let completions = bridgeWorker.completions
        try #require(completions.count == 1)
        return completions[0]
    }

    static func initializeWorkflowJob(
        searchAttributes: Api.Common.V1.SearchAttributes = .init()
    ) -> Coresdk.WorkflowActivation.WorkflowActivationJob {
        .with {
            $0.initializeWorkflow = .with {
                $0.workflowType = VoidInputWorkflow.name
                $0.workflowID = "wf"
                $0.searchAttributes = searchAttributes
            }
        }
    }

    @Test
    func missingInitializeJobFailsTheTaskEvenIfListed() async throws {
        let completion = try await self.completion(
            of: .with {
                $0.runID = "run"
                $0.jobs = [
                    .with { $0.signalWorkflow = .with { $0.signalName = "signal" } },
                    Self.initializeWorkflowJob(),
                ]
            }
        )

        guard case .failed(let failed) = completion.status else {
            Issue.record("Expected a workflow task failure, got \(completion.status as Any)")
            return
        }
        #expect(failed.failure.message == "Expected first job to be initialize workflow job")
    }

    @Test
    func searchAttributeDecodingErrorFailsTheTaskEvenIfListed() async throws {
        let completion = try await self.completion(
            of: .with {
                $0.runID = "run"
                $0.jobs = [
                    Self.initializeWorkflowJob(
                        searchAttributes: .with {
                            // An unspecified type can't be decoded.
                            $0.indexedFields = ["Attribute": .with { $0.metadata = ["type": Data()] }]
                        }
                    )
                ]
            }
        )

        guard case .failed(let failed) = completion.status else {
            Issue.record("Expected a workflow task failure, got \(completion.status as Any)")
            return
        }
        #expect(failed.failure.message.contains("unspecified search attribute type"))
    }
}
