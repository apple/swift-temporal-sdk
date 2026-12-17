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

public import GRPCCore
import GRPCOTelTracingInterceptors
import GRPCServiceLifecycle
public import Logging
import OTelSemanticConventions
public import ServiceLifecycle
import TemporalInstrumentation

/// A Temporal worker that processes activities and workflows for a specific namespace and task queue.
///
/// Use a Temporal worker to register activities and workflows, then process tasks from the Temporal server.
/// The worker polls for tasks, executes them, and reports results back to the server.
///
/// You can manage the worker's lifetime as a `swift-service-lifecycle` `Service` within a
/// `ServiceGroup` for structured concurrency and graceful shutdown handling.
///
/// ## Creating a worker
///
/// Create a worker with configuration, transport, activities, and workflows:
///
/// ```swift
/// let temporalWorker = TemporalWorker(
///     configuration: .init(
///         namespace: "my-namespace",
///         taskQueue: "my-task-queue"
///     ),
///     transport: .http2NIOPosix(
///         target: .host("localhost", port: 7233),
///         transportSecurity: .plaintext
///     ),
///     activityContainers: MyActivityContainer(),
///     activities: [],
///     workflows: [MyWorkflow.self]
/// )
/// ```
///
/// ## Running the worker
///
/// Start processing tasks by calling the `run()` method. The worker logs through the task local
/// logger, so bind your application's logger around it:
///
/// ```swift
/// try await withLogger(logger) { _ in
///     try await temporalWorker.run()
/// }
/// ```
///
/// The worker runs indefinitely until cancelled or gracefully shut down.
///
/// ## Lifecycle management
///
/// The worker supports graceful shutdown through the `Service` protocol. When shutdown is initiated,
/// the worker stops polling for new tasks, completes running tasks, and releases resources.
public final class TemporalWorker: Service, Sendable {
    private let implementation:
        GenericTemporalWorker<
            BridgeWorker,
            WorkflowWorker<BridgeWorker>,
            ActivityWorker<BridgeWorker>,
            AnyUInt8GRPCClient
        >

    /// Creates a Temporal worker with the specified configuration and registrations.
    ///
    /// The worker automatically sets up gRPC client interceptors for tracing, metrics, and logging.
    ///
    /// - Parameters:
    ///   - configuration: The worker configuration including namespace, task queue, and
    ///   operational settings.
    ///   - transport: The transport layer for gRPC communication with the Temporal server.
    ///   - activityContainers: One or more containers that provide activity implementations for
    ///   registration.
    ///   - activities: Additional standalone activity definitions to register alongside container
    ///   activities.
    ///   - workflows: The workflow types to register with this worker for task processing.
    public init<each Container: ActivityContainer, Transport: ClientTransport>(
        configuration: Configuration,
        transport: Transport,
        activityContainers: repeat each Container,
        activities: [any ActivityDefinition] = [],
        workflows: [any WorkflowDefinition.Type] = []
    ) {
        self.implementation = GenericTemporalWorker(
            configuration: configuration,
            transport: transport,
            activityContainers: repeat each activityContainers,
            activities: activities,
            workflows: workflows
        )
    }

    /// Creates a Temporal worker with the specified configuration and registrations.
    ///
    /// - Parameters:
    ///   - configuration: The worker configuration including namespace, task queue, and
    ///   operational settings.
    ///   - transport: The transport layer for gRPC communication with the Temporal server.
    ///   - activityContainers: One or more containers that provide activity implementations for
    ///   registration.
    ///   - activities: Additional standalone activity definitions to register alongside container
    ///   activities.
    ///   - workflows: The workflow types to register with this worker for task processing.
    ///   - logger: The logger instance used for diagnostic and debugging output.
    @available(
        *,
        deprecated,
        message: """
            The worker no longer takes a logger. It logs through the task local logger instead. so \
            this logger is ignored. Bind yours with `withLogger(_:)` around `run()`, or at your \
            application's entry point.
            """
    )
    public init<each Container: ActivityContainer, Transport: ClientTransport>(
        configuration: Configuration,
        transport: Transport,
        activityContainers: repeat each Container,
        activities: [any ActivityDefinition] = [],
        workflows: [any WorkflowDefinition.Type] = [],
        logger: Logger
    ) {
        self.implementation = GenericTemporalWorker(
            configuration: configuration,
            transport: transport,
            activityContainers: repeat each activityContainers,
            activities: activities,
            workflows: workflows
        )
    }

    /// Starts the worker and begins polling for workflow and activity tasks.
    ///
    /// This method suspends indefinitely until the worker is shut down or an error occurs. It returns once a
    /// graceful shutdown completed.
    ///
    /// - Throws: `CancellationError` when the task running the worker is cancelled without a graceful shutdown,
    /// or any other error that occurs during startup, operation, or shutdown.
    public func run() async throws {
        try await self.implementation.run()
    }

    package func run(bridgeRuntime: BridgeRuntime) async throws {
        try await self.implementation.run(bridgeRuntime: bridgeRuntime)
    }
}

package final class GenericTemporalWorker<
    BridgeWorker: BridgeWorkerProtocol,
    WorkflowWorker: WorkflowWorkerProtocol,
    ActivityWorker: ActivityWorkerProtocol,
    Client: UnaryGRPCClient
>: Service
where
    WorkflowWorker.BridgeWorker == BridgeWorker,
    ActivityWorker.BridgeWorker == BridgeWorker,
    Client.Deserializer == UInt8ArrayDeserializer,
    Client.Serializer == UInt8ArraySerializer
{
    /// The worker configuration containing namespace, task queue, and operational settings.
    private let configuration: TemporalWorker.Configuration
    /// The underlying gRPC client used for communication with the Temporal server.
    let workerClient: AnyUInt8GRPCClient
    /// The activity definitions registered with this worker for task execution.
    private let activities: [any ActivityDefinition]
    /// The workflow types registered with this worker for task execution.
    private let workflows: [any WorkflowDefinition.Type]

    package convenience init<each Container: ActivityContainer, Transport: ClientTransport>(
        configuration: TemporalWorker.Configuration,
        transport: Transport,
        activityContainers: repeat each Container,
        activities: [any ActivityDefinition],
        workflows: [any WorkflowDefinition.Type]
    ) {
        let client = GRPCClient(
            transport: transport,
            interceptors: [
                ClientOTelTracingInterceptor(
                    serverHostname: configuration.instrumentation.serverHostname,
                    networkTransportMethod: "tcp",
                    traceEachMessage: true,
                    includeRequestMetadata: true,
                    includeResponseMetadata: true
                ),
                ClientOTelMetricsInterceptor(
                    serverHostname: configuration.instrumentation.serverHostname,
                    networkTransportMethod: .tcp
                ),
                ClientOTelLoggingInterceptor(
                    serverHostname: configuration.instrumentation.serverHostname,
                    networkTransportMethod: .tcp,
                    includeRequestMetadata: true,
                    includeResponseMetadata: true
                ),
            ]
        )

        self.init(
            configuration: configuration,
            client: Client(
                run: client.runConnections,
                unary: client.unary,
                beginGracefulShutdown: client.beginGracefulShutdown
            ),
            activityContainers: repeat each activityContainers,
            activities: activities,
            workflows: workflows
        )
    }

    package init<each Container: ActivityContainer>(
        configuration: TemporalWorker.Configuration,
        client: Client,
        activityContainers: repeat each Container,
        activities: [any ActivityDefinition],
        workflows: [any WorkflowDefinition.Type]
    ) {
        self.configuration = configuration

        // Extract required gRPC client closures from `GRPCClient<Transport: ClientTransport>`,
        // as C-closures can't capture the generic `Transport` and the `TemporalWorker` stays non-generic
        self.workerClient = .init(
            run: client.run,
            unary: client.unary,
            beginGracefulShutdown: client.beginGracefulShutdown
        )

        var combinedActivities = activities
        for container in repeat each activityContainers {
            combinedActivities.append(contentsOf: container.allActivities)
        }
        self.activities = combinedActivities
        self.workflows = workflows
    }

    /// Runs the Temporal worker to process activities and workflows.
    ///
    /// Creates a new `BridgeRuntime` internally and uses it to start the worker.
    /// Suspends until cancellation or graceful shutdown. Returns once a graceful shutdown completed.
    ///
    /// - Throws: `CancellationError` when the worker is cancelled without a graceful shutdown, or other errors
    /// during startup, operation, or shutdown.
    package func run() async throws {
        try await self.run(
            bridgeRuntime: .init(
                telemetryOptions: .init(),  // TODO: Capture telemetry from bridge
                workerHeartbeatInterval: self.configuration.workerHeartbeatInterval
            )
        )
    }

    /// Runs the Temporal worker to process activities and workflows.
    ///
    /// Uses the provided `BridgeRuntime` to start the worker.
    /// Suspends until cancellation or graceful shutdown. Returns once a graceful shutdown completed.
    ///
    /// - Parameter bridgeRuntime: The bridge runtime to use for initializing the worker.
    /// - Throws: `CancellationError` when the worker is cancelled without a graceful shutdown, or other errors
    /// during startup, operation, or shutdown.
    package func run(bridgeRuntime: BridgeRuntime) async throws {
        try await withLogger(
            mergingMetadata: [
                LoggingKeys.taskQueue: "\(self.configuration.taskQueue)",
                LoggingKeys.workflowNamespace: "\(self.configuration.namespace)",
            ]
        ) { _ in
            try await self.runWorker(bridgeRuntime: bridgeRuntime)
        }
    }

    private func runWorker(bridgeRuntime: BridgeRuntime) async throws {
        let logger = Logger.current
        logger.debug("Running Temporal worker")

        try await BridgeClient.withBridgeClient(
            grpcClient: self.workerClient,
            runtime: bridgeRuntime,
            configuration: self.configuration
        ) { client in
            var optionalWorker: BridgeWorker?
            var runError: (any Error)?

            do {
                let worker = try BridgeWorker(
                    client: client,
                    configuration: self.configuration,
                    hasActivities: !self.activities.isEmpty,
                    hasWorkflows: !self.workflows.isEmpty
                )
                optionalWorker = worker

                let activityWorker: ActivityWorker? =
                    if !self.activities.isEmpty {
                        try ActivityWorker(
                            worker: worker,
                            configuration: self.configuration,
                            activities: self.activities
                        )
                    } else {
                        nil
                    }
                let workflowWorker: WorkflowWorker? =
                    if !self.workflows.isEmpty {
                        try WorkflowWorker(
                            worker: worker,
                            configuration: self.configuration,
                            workflows: self.workflows
                        )
                    } else {
                        nil
                    }

                try await self.runWorkersIgnoringCancellation(
                    worker: worker,
                    activityWorker: activityWorker,
                    workflowWorker: workflowWorker
                )
            } catch {
                runError = error
            }

            // Activity and workflow worker have shutdown, now finalize it.
            if let worker = optionalWorker {
                logger.debug("Finalizing shut down of Temporal worker")
                do {
                    try await worker.finalizeShutdown()
                } catch {
                    // Swallow the error so that we can finish shutdown.
                    logger.warning(
                        "Temporal worker failed finalizing shutdown",
                        metadata: [
                            LoggingKeys.errorType: "\(type(of: error))",
                            LoggingKeys.errorMessage: "\(error)",
                        ]
                    )
                }
                logger.debug("Finished shutting down bridge worker.")
            }

            logger.debug("Shut down task queue and worker client.")
            if let runError {
                throw runError
            }
        }
    }

    // NOTE: The run methods of the workers loop infinitely, so they only ever end by throwing. Once the bridge worker
    // is shut down, that's a `CancellationError`. This returns if that was due to a graceful shutdown, and throws
    // the error otherwise.
    func runWorkersIgnoringCancellation(
        worker: BridgeWorker,
        activityWorker: ActivityWorker?,
        workflowWorker: WorkflowWorker?,
        isRunningForShutdown: Bool = false
    ) async throws {
        let logger = Logger.current
        try await cancelWhenGracefulShutdown {
            try await withTaskCancellationHandler {
                // Block cancellation from propagating inwards.
                try await Task {
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        if let activityWorker {
                            group.addTask {
                                try await activityWorker.run()
                            }
                        }
                        if let workflowWorker {
                            group.addTask {
                                try await workflowWorker.run()
                            }
                        }

                        if isRunningForShutdown {
                            try await Self.waitForShutdown(of: &group)
                        } else {
                            // Wait for one of the tasks to fail and then initiate shutdown.
                            logger.debug("Waiting for cancellation or graceful shutdown of Temporal worker")
                            do {
                                try await group.next()
                            } catch {
                                logger.debug(
                                    "Initiating shut down of Temporal worker due to temporal activity / workflow worker error",
                                    metadata: [
                                        LoggingKeys.errorType: "\(type(of: error))",
                                        LoggingKeys.errorMessage: "\(error)",
                                    ]
                                )
                                // Check this before draining. A worker that stopped for another reason didn't shut down
                                // gracefully, even if a graceful shutdown is triggered while it drains.
                                let isGracefulShutdown = error is CancellationError && Task.isShuttingDownGracefully
                                worker.initiateShutdown()

                                // If the poll task actually completed with an exception to cause this shutdown, we need
                                // to run that poll task again after shutdown since it needs to handle post-shutdown
                                // messages: https://github.com/temporalio/sdk-dotnet/blob/5b15fb8523879db47c3442cf3cfc739643d1ed14/src/Temporalio/Worker/TemporalWorker.cs#L345
                                // TODO: Add a timeout when waiting for all?
                                logger.debug("Rerunning workers to clean up and finish work.")
                                do {
                                    try await self.runWorkersIgnoringCancellation(
                                        worker: worker,
                                        activityWorker: activityWorker,
                                        workflowWorker: workflowWorker,
                                        isRunningForShutdown: true
                                    )
                                    if isGracefulShutdown {
                                        try await Self.waitForShutdown(of: &group)
                                        return
                                    }
                                } catch {
                                    // Otherwise swallow the error, the one that caused the shut down is thrown below.
                                    if isGracefulShutdown { throw error }
                                }
                                logger.debug(
                                    "Finished rerunning workers for cleanup. Throwing back error.",
                                    metadata: [
                                        LoggingKeys.errorType: "\(type(of: error))",
                                        LoggingKeys.errorMessage: "\(error)",
                                    ]
                                )
                                throw error
                            }

                            fatalError("Activity / workflow worker run method unexpectedly exited cleanly.")
                        }
                    }
                }.value
            } onCancel: {
                logger.debug("Initiating shut down of Temporal worker")
                worker.initiateShutdown()
            }
        }
    }

    /// Waits for the activity and workflow workers in the group to end after the bridge worker was shut down.
    ///
    /// - Throws: The first error other than the `CancellationError` that the workers end with once shut down.
    private static func waitForShutdown(of group: inout ThrowingTaskGroup<Void, any Error>) async throws {
        var shutdownError: (any Error)?
        while let result = await group.nextResult() {
            if case .failure(let error) = result, !(error is CancellationError) {
                shutdownError = shutdownError ?? error
            }
        }
        if let shutdownError {
            throw shutdownError
        }
    }
}
