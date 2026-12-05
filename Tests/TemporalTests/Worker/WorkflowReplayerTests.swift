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

import Foundation
import InMemoryLogging
import InMemoryTracing
import Logging
import Metrics
import MetricsTestKit
import Temporal
import TemporalTestKit
import Testing
import Tracing

// MARK: - Test Suite

extension TestServerDependentTests {
    @Suite(.tags(.workflowTests))
    struct WorkflowReplayerTests {
        struct ReplayParams: Codable, Sendable {
            let name: String
            var shouldWait: Bool = false
            var shouldError: Bool = false
            var shouldCauseNonDeterminism: Bool = false
        }

        struct ReplayActivity: ActivityDefinition {
            static let name: String? = "ReplayActivity"

            func run(input name: String) async throws -> String {
                "Hello, \(name)!"
            }
        }

        @Workflow
        struct SayHelloWorkflow {
            private var waiting = false
            private var finish = false

            mutating func run(context: WorkflowContext<Self>, input params: ReplayParams) async throws -> String {
                let result = try await context.executeActivity(
                    ReplayActivity.self,
                    options: .init(scheduleToCloseTimeout: .seconds(60)),
                    input: params.name
                )

                // Wait if requested
                if params.shouldWait {
                    self.waiting = true
                    try await context.condition { $0.finish }
                    self.waiting = false
                }

                // Throw if requested
                if params.shouldError {
                    throw ApplicationError(message: "Intentional error")
                }

                // Cause non-determinism if requested and we're replaying
                // This simulates a code change that adds an extra timer
                if params.shouldCauseNonDeterminism && context.isReplaying {
                    try await context.sleep(for: .milliseconds(1))
                }

                return result
            }

            @WorkflowSignal
            mutating func finish(input: Void) async {
                finish = true
            }

            @WorkflowQuery
            func waiting(input: Void) -> Bool {
                waiting
            }
        }

        @Workflow
        struct LoggingWorkflow {
            static let logMessage: Logger.Message = "workflow-log-record"

            mutating func run(context: WorkflowContext<Self>, input: Void) async throws {
                Logger.current.info(Self.logMessage)
            }
        }

        @Workflow
        struct InstrumentedWorkflow {
            static let counterLabel = "workflow-custom-counter"
            static let spanName = "workflow-custom-span"

            mutating func run(context: WorkflowContext<Self>, input: Void) async throws {
                Counter(label: Self.counterLabel).increment()
                withSpan(Self.spanName) { _ in }
            }
        }

        // MARK: - Simple Replay Tests

        @Test
        func replaySimpleWorkflowSucceeds() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                let params = ReplayParams(name: "Temporal")
                let workflowID = "replayer-test-simple-\(UUID().uuidString)"
                let handle = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(id: workflowID, taskQueue: taskQueue),
                    input: params
                )
                let result = try await handle.result()
                #expect(result == "Hello, Temporal!")

                let history = try await handle.fetchHistory()

                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                let replayer = WorkflowReplayer(configuration: config)

                let replayResult = try await replayer.replayWorkflow(history: history)
                #expect(replayResult.replayFailure == nil)
            }
        }

        @Test
        func replayFailedWorkflowSucceeds() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                let params = ReplayParams(name: "Temporal", shouldError: true)
                let workflowID = "replayer-test-failed-\(UUID().uuidString)"
                let handle = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(id: workflowID, taskQueue: taskQueue),
                    input: params
                )

                await #expect(throws: WorkflowFailedError.self) {
                    try await handle.result()
                }

                let history = try await handle.fetchHistory()

                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                let replayer = WorkflowReplayer(configuration: config)

                let replayResult = try await replayer.replayWorkflow(history: history)
                #expect(replayResult.replayFailure == nil)
            }
        }

        // MARK: - Logging

        @Test
        func replayDoesNotEmitWorkflowLogsByDefault() async throws {
            let handler = try await Self.replayLoggingWorkflow(enableLoggingInReplay: false)

            let entries = handler.entries
            #expect(
                !entries.contains(where: { event in
                    event.message == LoggingWorkflow.logMessage
                })
            )
        }

        @Test
        func replayEmitsWorkflowLogsWhenEnabled() async throws {
            let handler = try await Self.replayLoggingWorkflow(enableLoggingInReplay: true)

            let entries = handler.entries
            #expect(
                entries.contains(where: { event in
                    event.message == LoggingWorkflow.logMessage
                })
            )
        }

        // MARK: - Metrics and tracing

        /// A handler made while replaying is still registered with the backend.
        ///
        /// It has to be: the same handler keeps being used once the workflow catches up and runs live, so
        /// what replay drops is the values recorded through it, not the handler itself.
        @Test
        func replayDoesNotRecordWorkflowMetricsByDefault() async throws {
            let instruments = try await Self.replayInstrumentedWorkflow()

            let counter = try instruments.metrics.expectCounter(InstrumentedWorkflow.counterLabel)
            #expect(counter.values.isEmpty)
            #expect(counter.totalValue == 0)
        }

        @Test
        func replayEmitsWorkflowMetricsWhenEnabled() async throws {
            let instruments = try await Self.replayInstrumentedWorkflow(enableMetricsInReplay: true)

            #expect(instruments.metrics.counterTotal(label: InstrumentedWorkflow.counterLabel) == 1)
        }

        @Test
        func replayDoesNotStartWorkflowSpansByDefault() async throws {
            let instruments = try await Self.replayInstrumentedWorkflow()

            #expect(instruments.tracer.finishedSpan(named: InstrumentedWorkflow.spanName) == nil)
        }

        @Test
        func replayStartsWorkflowSpansWhenEnabled() async throws {
            let instruments = try await Self.replayInstrumentedWorkflow(enableTracingInReplay: true)

            #expect(instruments.tracer.finishedSpan(named: InstrumentedWorkflow.spanName) != nil)
        }

        private static func replayInstrumentedWorkflow(
            enableMetricsInReplay: Bool = false,
            enableTracingInReplay: Bool = false
        ) async throws -> (metrics: TestMetrics, tracer: InMemoryTracer) {
            let history = try await withTestWorkerAndClient(workflows: [InstrumentedWorkflow.self]) {
                taskQueue,
                client in
                let handle = try await client.startWorkflow(
                    type: InstrumentedWorkflow.self,
                    options: .init(id: "replayer-test-instruments-\(UUID().uuidString)", taskQueue: taskQueue),
                    input: ()
                )
                try await handle.result()

                return try await handle.fetchHistory()
            }

            var configuration = WorkflowReplayer.Configuration(workflows: [InstrumentedWorkflow.self])
            configuration.enableMetricsInReplay = enableMetricsInReplay
            configuration.enableTracingInReplay = enableTracingInReplay

            // Bound for the replay alone, so the original execution above records nowhere near these.
            let metrics = TestMetrics()
            let tracer = InMemoryTracer()
            let replayer = WorkflowReplayer(configuration: configuration)
            let result = try await withMetricsFactory(metrics) {
                try await withTracer(tracer) {
                    try await replayer.replayWorkflow(history: history)
                }
            }
            #expect(result.replayFailure == nil)

            return (metrics, tracer)
        }

        private static func replayLoggingWorkflow(enableLoggingInReplay: Bool) async throws -> InMemoryLogHandler {
            let history = try await withTestWorkerAndClient(workflows: [LoggingWorkflow.self]) { taskQueue, client in
                let handle = try await client.startWorkflow(
                    type: LoggingWorkflow.self,
                    options: .init(id: "replayer-test-logging-\(UUID().uuidString)", taskQueue: taskQueue),
                    input: ()
                )
                try await handle.result()

                return try await handle.fetchHistory()
            }

            let handler = InMemoryLogHandler()
            let configuration = WorkflowReplayer.Configuration(
                workflows: [LoggingWorkflow.self],
                enableLoggingInReplay: enableLoggingInReplay
            )

            let replayer = WorkflowReplayer(configuration: configuration)
            let result = try await withLogger(Logger(label: "WorkflowReplayer") { _ in handler }) { _ in
                try await replayer.replayWorkflow(history: history)
            }
            #expect(result.replayFailure == nil)

            return handler
        }

        // MARK: - Tracing

        @Test
        func replayDoesNotRecordOutboundSpansAgain() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                let workflowID = "replayer-test-tracing-\(UUID().uuidString)"
                let handle = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(id: workflowID, taskQueue: taskQueue),
                    input: ReplayParams(name: "Temporal")
                )
                _ = try await handle.result()

                let history = try await handle.fetchHistory()

                let tracer = InMemoryTracer()
                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                config.interceptors.append(TemporalWorkerTracingInterceptor(tracer: tracer))

                let replayResult = try await WorkflowReplayer(configuration: config).replayWorkflow(history: history)
                #expect(replayResult.replayFailure == nil)

                #expect(tracer.finishedSpan(named: "RunWorkflow:\(SayHelloWorkflow.name)") != nil)
                #expect(tracer.finishedSpan(named: "StartActivity:ReplayActivity") == nil)
                #expect(!tracer.activeSpans.contains { $0.operationName == "StartActivity:ReplayActivity" })
            }
        }

        // MARK: - Non-determinism Detection Tests
        @Test
        func replayNondeterministicWorkflowFails() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                // Run workflow WITH non-determinism flag set
                // During initial execution, isReplaying is false, so no extra timer
                let params = ReplayParams(name: "Temporal", shouldCauseNonDeterminism: true)
                let workflowID = "replayer-test-nondet-\(UUID().uuidString)"
                let handle = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(id: workflowID, taskQueue: taskQueue),
                    input: params
                )
                _ = try await handle.result()

                let history = try await handle.fetchHistory()

                // Replay the same workflow with same params
                // Now isReplaying is true, so the extra timer WILL be added
                // This causes non-determinism with the captured history
                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                let replayer = WorkflowReplayer(configuration: config)

                await #expect(throws: WorkflowNondeterminismError.self) {
                    try await replayer.replayWorkflow(history: history)
                }
            }
        }

        @Test
        func replayNondeterministicWithoutThrowingReturnsFailure() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                // Run workflow WITH non-determinism flag set
                let params = ReplayParams(name: "Temporal", shouldCauseNonDeterminism: true)
                let workflowID = "replayer-test-nondet-nothrow-\(UUID().uuidString)"
                let handle = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(id: workflowID, taskQueue: taskQueue),
                    input: params
                )
                _ = try await handle.result()

                let history = try await handle.fetchHistory()

                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                let replayer = WorkflowReplayer(configuration: config)

                let replayResult = try await replayer.replayWorkflow(
                    history: history,
                    throwOnReplayFailure: false
                )

                #expect(replayResult.replayFailure != nil)
                #expect(replayResult.replayFailure is WorkflowNondeterminismError)
            }
        }

        // MARK: - JSON History Tests

        @Test
        func replayFromInvalidJSONThrowsError() async throws {
            var config = WorkflowReplayer.Configuration()
            config.workflows.append(SayHelloWorkflow.self)
            let replayer = WorkflowReplayer(configuration: config)

            await #expect(throws: (any Error).self) {
                _ = try await replayer.replayWorkflow(
                    history: .fromJSON(
                        workflowID: "test",
                        jsonData: Data("not valid json".utf8)
                    )
                )
            }
        }

        @Test
        func replayIncompleteWorkflowSucceeds() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                // Start workflow with shouldWait flag - it will wait on a signal
                let params = ReplayParams(name: "Temporal", shouldWait: true)
                let workflowID = "replayer-test-incomplete-\(UUID().uuidString)"
                let handle = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(id: workflowID, taskQueue: taskQueue),
                    input: params
                )

                // Wait until workflow reaches waiting state
                while true {
                    let waiting = try await handle.query(
                        queryType: SayHelloWorkflow.Waiting.self
                    )
                    if waiting {
                        break
                    } else {
                        try await Task.sleep(for: .seconds(0.1))
                    }
                }

                // Fetch incomplete history and replay it
                let history = try await handle.fetchHistory()

                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                let replayer = WorkflowReplayer(configuration: config)

                let replayResult = try await replayer.replayWorkflow(history: history)
                #expect(replayResult.replayFailure == nil)
            }
        }

        @Test
        func replayFromCompleteJSONFileSucceeds() async throws {
            let testBundle = Bundle.module
            guard
                let jsonURL = testBundle.url(
                    forResource: "replayer-test.complete",
                    withExtension: "json",
                    subdirectory: "Histories"
                )
            else {
                Issue.record("Failed to find replayer-test.complete.json in test bundle")
                return
            }

            let jsonData = try Data(contentsOf: jsonURL)

            var config = WorkflowReplayer.Configuration()
            config.workflows.append(SayHelloWorkflow.self)
            let replayer = WorkflowReplayer(configuration: config)

            let result = try await replayer.replayWorkflow(
                history: .fromJSON(
                    workflowID: "test-workflow-id",
                    jsonData: jsonData,
                )
            )

            #expect(result.replayFailure == nil)
        }

        @Test
        func replayFromNondeterministicJSONFileFails() async throws {
            let testBundle = Bundle.module
            guard
                let jsonURL = testBundle.url(
                    forResource: "replayer-test.nondeterministic",
                    withExtension: "json",
                    subdirectory: "Histories"
                )
            else {
                Issue.record("Failed to find replayer-test.nondeterministic.json in test bundle")
                return
            }

            let jsonData = try Data(contentsOf: jsonURL)

            var config = WorkflowReplayer.Configuration()
            config.workflows.append(SayHelloWorkflow.self)
            let replayer = WorkflowReplayer(configuration: config)

            // Test that it throws when throwOnReplayFailure is true
            await #expect(throws: WorkflowNondeterminismError.self) {
                _ =
                    try await replayer
                    .replayWorkflow(
                        history: .fromJSON(
                            workflowID: "test-workflow-id",
                            jsonData: jsonData,
                        )
                    )
            }

            // Test that it returns failure when throwOnReplayFailure is false
            let result = try await replayer.replayWorkflow(
                history: .fromJSON(
                    workflowID: "test-workflow-id",
                    jsonData: jsonData,
                ),
                throwOnReplayFailure: false
            )

            #expect(result.replayFailure != nil)
            #expect(result.replayFailure is WorkflowNondeterminismError)
        }

        // MARK: - Multiple Workflow Tests

        @Test
        func replayMultipleWorkflowsCollectsAllResults() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                let params1 = ReplayParams(name: "First")
                let params2 = ReplayParams(name: "Second")

                let handle1 = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(
                        id: "replayer-multi-1-\(UUID().uuidString)",
                        taskQueue: taskQueue
                    ),
                    input: params1
                )
                let handle2 = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(
                        id: "replayer-multi-2-\(UUID().uuidString)",
                        taskQueue: taskQueue
                    ),
                    input: params2
                )

                _ = try await handle1.result()
                _ = try await handle2.result()

                let history1 = try await handle1.fetchHistory()
                let history2 = try await handle2.fetchHistory()

                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                let replayer = WorkflowReplayer(configuration: config)

                let results = try await replayer.replayWorkflows(
                    histories: [history1, history2],
                    throwOnReplayFailure: false
                )

                #expect(results.count == 2)
            }
        }

        @Test
        func replayMultipleWorkflowsThrowsOnFirstFailure() async throws {
            try await withTestWorkerAndClient(
                activities: [ReplayActivity()],
                workflows: [SayHelloWorkflow.self]
            ) { taskQueue, client in
                // Run workflow with non-determinism flag
                let params = ReplayParams(name: "Test", shouldCauseNonDeterminism: true)

                let handle = try await client.startWorkflow(
                    type: SayHelloWorkflow.self,
                    options: .init(
                        id: "replayer-multi-fail-\(UUID().uuidString)",
                        taskQueue: taskQueue
                    ),
                    input: params
                )

                _ = try await handle.result()
                let history = try await handle.fetchHistory()

                var config = WorkflowReplayer.Configuration()
                config.workflows.append(SayHelloWorkflow.self)
                let replayer = WorkflowReplayer(configuration: config)

                // Replay should detect non-determinism and throw on first failure
                await #expect(throws: WorkflowNondeterminismError.self) {
                    _ = try await replayer.replayWorkflows(
                        histories: [history, history],
                        throwOnReplayFailure: true
                    )
                }
            }
        }
    }
}
