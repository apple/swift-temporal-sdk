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

import GRPCNIOTransportCore
import GRPCNIOTransportHTTP2Posix
import Logging
import ServiceLifecycle
import Synchronization
import Temporal
import TemporalTestKit
import Testing

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension TestServerDependentTests {
    @Suite
    struct TemporalWorkerGracefulShutdownTests {
        @Workflow
        struct SimpleWorkflow {
            mutating func run(context: WorkflowContext<Self>, input: Void) async throws {
                try await context.sleep(for: .seconds(1000))
            }
        }

        @Test
        func gracefullyShutdownWorker() async throws {
            struct ExecuteWorkflowService: Service {
                func run() async throws {
                    try await executeWorkflow(
                        SimpleWorkflow.self,
                        input: ()
                    )
                }
            }
            let serviceGroup = ServiceGroup(
                services: [ExecuteWorkflowService()],
                logger: Logger(label: "TestLogger")
            )
            await withThrowingTaskGroup { group in
                group.addTask {
                    try await serviceGroup.run()
                }
                await serviceGroup.triggerGracefulShutdown()

                await #expect(throws: (any Error).self) {
                    try await group.waitForAll()
                }
            }
        }

        final class Signal: Sendable {
            let started = Mutex(false)
            let cancelledEarly = Mutex(false)
        }

        struct HeartbeatingActivity: ActivityDefinition {
            static let name: String? = "HeartbeatingActivity"
            let signal: Signal

            func run(input: Void) async throws {
                let context = ActivityExecutionContext.current!
                signal.started.withLock { $0 = true }
                // If the heartbeat timeout is exceeded, the server sends a cancellation.
                // Run the heartbeat activity for long enough to guarantee it was not cancelled.
                let deadline = ContinuousClock.now.advanced(by: .seconds(20))
                while ContinuousClock.now < deadline {
                    // If graceful shutdown stops heartbeat delivery,
                    // this activity gets cancelled early.
                    if Task.isCancelled {
                        signal.cancelledEarly.withLock { $0 = true }
                        return
                    }
                    context.heartbeat(details: "beat")
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }

        @Workflow
        struct HeartbeatWorkflow {
            mutating func run(context: WorkflowContext<Self>, input: Void) async throws {
                var options = ActivityOptions(startToCloseTimeout: .seconds(60))
                options.heartbeatTimeout = .seconds(1)
                try await context.executeActivity(HeartbeatingActivity.self, options: options, input: ())
            }
        }

        @Test
        func activityKeepsHeartbeatingDuringGracefulShutdown() async throws {
            let signal = Signal()
            let (host, port) = TemporalTestServer.testServer!.hostAndPort()
            let taskQueue = "tq-\(UUID().uuidString)"

            var configuration = TemporalWorker.Configuration(
                namespace: "default",
                taskQueue: taskQueue,
                instrumentation: .init(serverHostname: host)
            )
            configuration.gracefulShutdownPeriod = .seconds(30)
            configuration.maxHeartbeatThrottleInterval = .seconds(1)

            let worker = try TemporalWorker(
                configuration: configuration,
                target: .dns(host: host, port: port),
                transportSecurity: .plaintext,
                activities: [HeartbeatingActivity(signal: signal)],
                workflows: [HeartbeatWorkflow.self]
            )
            let serviceGroup = ServiceGroup(
                configuration: .init(services: [worker], logger: Logger(label: "service-group"))
            )

            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    // The worker logs through the task local logger, so bind it around the run.
                    try? await withLogger(Logger(label: "worker")) { _ in
                        try await serviceGroup.run()
                    }
                }
                try? await withTestClient { client in
                    _ = try await client.startWorkflow(
                        type: HeartbeatWorkflow.self,
                        options: .init(id: "wf-\(UUID().uuidString)", taskQueue: taskQueue),
                        input: ()
                    )
                    while !signal.started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(50)) }
                    await serviceGroup.triggerGracefulShutdown()
                }
                await group.waitForAll()
            }

            #expect(
                !signal.cancelledEarly.withLock { $0 },
                "activity heartbeat timed-out during graceful shutdown"
            )
        }

        @Workflow
        struct VoidWorkflow {
            mutating func run(context: WorkflowContext<Self>, input: Void) async {}
        }

        /// An activity that is still running when graceful shutdown is triggered, and finishes a second later.
        struct DrainingActivity: ActivityDefinition {
            final class State: Sendable {
                let started = Mutex(false)
                let finished = Mutex(false)
            }

            static let name: String? = "DrainingActivity"
            let state: State

            func run(input: Void) async throws {
                state.started.withLock { $0 = true }
                try await gracefulShutdown()
                try await Task.sleep(for: .seconds(1))
                state.finished.withLock { $0 = true }
            }
        }

        @Workflow
        struct DrainingWorkflow {
            mutating func run(context: WorkflowContext<Self>, input: Void) async throws {
                try await context.executeActivity(
                    DrainingActivity.self,
                    options: .init(startToCloseTimeout: .seconds(60)),
                    input: ()
                )
            }
        }

        @Test
        func idleWorkerReturnsOnGracefulShutdown() async throws {
            let configuration = self.workerConfiguration()
            let worker = try self.worker(configuration: configuration, workflows: [VoidWorkflow.self])
            let serviceGroup = ServiceGroup(services: [worker], logger: Logger(label: "service-group"))

            try await withThrowingTaskGroup { group in
                group.addTask {
                    try await serviceGroup.run()
                }
                // Once the workflow completed, the worker is up and has nothing left to do.
                try await withTestClient { client in
                    try await client.executeWorkflow(
                        type: VoidWorkflow.self,
                        options: .init(id: "wf-\(UUID().uuidString)", taskQueue: configuration.taskQueue),
                        input: ()
                    )
                }
                await serviceGroup.triggerGracefulShutdown()
                try await group.waitForAll()
            }
        }

        @Test
        func workerReturnsOnceRunningActivityFinishedOnGracefulShutdown() async throws {
            let state = DrainingActivity.State()
            let configuration = self.workerConfiguration(gracefulShutdownPeriod: .seconds(30))
            let worker = try self.worker(
                configuration: configuration,
                activities: [DrainingActivity(state: state)],
                workflows: [DrainingWorkflow.self]
            )
            let serviceGroup = ServiceGroup(services: [worker], logger: Logger(label: "service-group"))

            try await self.shutDownWhileActivityRuns(serviceGroup, state: state, taskQueue: configuration.taskQueue)
            #expect(state.finished.withLock { $0 })
        }

        // `ServiceGroup` cancels its services if graceful shutdown takes too long. It returns nonetheless if they
        // still shut down cleanly, and so does the worker since cancellation doesn't interrupt its running activities.
        @Test
        func workerReturnsWhenCancelledDuringGracefulShutdown() async throws {
            let state = DrainingActivity.State()
            let configuration = self.workerConfiguration(gracefulShutdownPeriod: .seconds(30))
            let worker = try self.worker(
                configuration: configuration,
                activities: [DrainingActivity(state: state)],
                workflows: [DrainingWorkflow.self]
            )
            var serviceGroupConfiguration = ServiceGroupConfiguration(
                services: [worker],
                logger: Logger(label: "service-group")
            )
            serviceGroupConfiguration.maximumGracefulShutdownDuration = .milliseconds(100)
            let serviceGroup = ServiceGroup(configuration: serviceGroupConfiguration)

            try await self.shutDownWhileActivityRuns(serviceGroup, state: state, taskQueue: configuration.taskQueue)
            #expect(state.finished.withLock { $0 })
        }

        @Test
        func servicesBeforeWorkerAreGracefullyShutDown() async throws {
            struct RecordingService: Service {
                let events: AsyncStream<String>.Continuation

                func run() async throws {
                    defer { events.finish() }
                    do {
                        try await gracefulShutdown()
                        events.yield("gracefully shut down")
                    } catch {
                        events.yield("cancelled")
                    }
                }
            }

            let (events, continuation) = AsyncStream<String>.makeStream()
            let worker = try self.worker(
                configuration: self.workerConfiguration(),
                workflows: [VoidWorkflow.self]
            )
            // Services are shut down in reverse order, so the worker is shut down first.
            let serviceGroup = ServiceGroup(
                services: [RecordingService(events: continuation), worker],
                logger: Logger(label: "service-group")
            )

            await withTaskGroup { group in
                group.addTask {
                    try? await serviceGroup.run()
                }
                await serviceGroup.triggerGracefulShutdown()
                await group.waitForAll()
            }

            #expect(await events.reduce(into: []) { $0.append($1) } == ["gracefully shut down"])
        }

        @Test
        func failureDuringGracefulShutdownIsThrown() async throws {
            final class MockActivityWorker: ActivityWorkerForwarding {
                let base: ActivityWorker<BridgeWorker>
                let count = Mutex(0)

                required init(
                    worker: BridgeWorker,
                    configuration: TemporalWorker.Configuration,
                    activities: [any ActivityDefinition]
                ) throws {
                    self.base = try ActivityWorker(
                        worker: worker,
                        configuration: configuration,
                        activities: activities
                    )
                }

                func run() async throws {
                    let isFirstRun = self.count.withLock { count in
                        count += 1
                        return count == 1
                    }
                    if isFirstRun {
                        // Fail after the workflow worker has already shut down.
                        try await gracefulShutdown()
                        try await Task.sleep(for: .seconds(1))
                        throw TestError()
                    }

                    try await self.base.run()
                }
            }

            let (host, port) = TemporalTestServer.testServer!.hostAndPort()
            let worker = GenericTemporalWorker<BridgeWorker, WorkflowWorker<BridgeWorker>, MockActivityWorker, AnyUInt8GRPCClient>(
                for: self.workerConfiguration(),
                transport: try .http2NIOPosix(
                    target: .dns(host: host, port: port),
                    transportSecurity: .plaintext
                ),
                activities: [DrainingActivity(state: .init())],
                workflows: [VoidWorkflow.self]
            )
            let serviceGroup = ServiceGroup(services: [worker], logger: Logger(label: "service-group"))

            await withThrowingTaskGroup { group in
                group.addTask {
                    try await serviceGroup.run()
                }
                await serviceGroup.triggerGracefulShutdown()
                await #expect(throws: TestError.self) {
                    try await group.waitForAll()
                }
            }
        }

        @Test
        func cancellingWorkerThrowsCancellationError() async throws {
            let configuration = self.workerConfiguration()
            let worker = try self.worker(configuration: configuration, workflows: [VoidWorkflow.self])

            try await withThrowingTaskGroup { group in
                group.addTask {
                    try await worker.run()
                }
                try await withTestClient { client in
                    try await client.executeWorkflow(
                        type: VoidWorkflow.self,
                        options: .init(id: "wf-\(UUID().uuidString)", taskQueue: configuration.taskQueue),
                        input: ()
                    )
                }
                group.cancelAll()
                await #expect(throws: CancellationError.self) {
                    try await group.waitForAll()
                }
            }
        }

        private func workerConfiguration(gracefulShutdownPeriod: Duration = .zero) -> TemporalWorker.Configuration {
            let (host, _) = TemporalTestServer.testServer!.hostAndPort()
            var configuration = TemporalWorker.Configuration(
                namespace: "default",
                taskQueue: "tq-\(UUID().uuidString)",
                instrumentation: .init(serverHostname: host)
            )
            configuration.gracefulShutdownPeriod = gracefulShutdownPeriod
            return configuration
        }

        private func worker(
            configuration: TemporalWorker.Configuration,
            activities: [any ActivityDefinition] = [],
            workflows: [any WorkflowDefinition.Type]
        ) throws -> TemporalWorker {
            let (host, port) = TemporalTestServer.testServer!.hostAndPort()
            return try TemporalWorker(
                configuration: configuration,
                target: .dns(host: host, port: port),
                transportSecurity: .plaintext,
                activities: activities,
                workflows: workflows
            )
        }

        /// Runs the service group, and gracefully shuts it down while its worker runs a ``DrainingActivity``.
        private func shutDownWhileActivityRuns(
            _ serviceGroup: ServiceGroup,
            state: DrainingActivity.State,
            taskQueue: String
        ) async throws {
            try await withThrowingTaskGroup { group in
                group.addTask {
                    try await serviceGroup.run()
                }
                try await withTestClient { client in
                    _ = try await client.startWorkflow(
                        type: DrainingWorkflow.self,
                        options: .init(id: "wf-\(UUID().uuidString)", taskQueue: taskQueue),
                        input: ()
                    )
                    while !state.started.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(50)) }
                }
                await serviceGroup.triggerGracefulShutdown()
                try await group.waitForAll()
            }
        }
    }
}
