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

/// A plugin that bundles interceptors, activities, workflows, a data-converter transform, and
/// lifecycle closures, for use on clients, workers, and replayers.
///
/// `SimplePlugin` conforms to both ``ClientPlugin`` and ``WorkerPlugin``, so one instance can be set
/// on ``TemporalClient/Configuration/plugins``, ``TemporalWorker/Configuration/plugins``, and
/// ``WorkflowReplayer/Configuration/plugins``. Each side uses only what applies to it; a client
/// ignores activities, workflows, and worker interceptors.
///
/// ```swift
/// let plugin = SimplePlugin(
///     name: "my-org.orders",
///     workerInterceptors: [MetricsInterceptor()],
///     activities: [ChargeCardActivity()],
///     workflows: [PlaceOrderWorkflow.self]
/// )
///
/// let configuration = TemporalWorker.Configuration(
///     namespace: "orders",
///     taskQueue: "orders-queue",
///     instrumentation: .init(serverHostname: "temporal.example.com"),
///     plugins: [plugin]
/// )
/// ```
///
/// ## Transforming the data converter
///
/// Pass a closure that receives the existing converter and returns the one to use:
///
/// ```swift
/// let plugin = SimplePlugin(
///     name: "my-org.encryption",
///     dataConverter: { existing in
///         DataConverter(
///             payloadConverter: existing.payloadConverter,
///             failureConverter: existing.failureConverter,
///             payloadCodec: EncryptionCodec()
///         )
///     }
/// )
/// ```
///
/// ## Running code around the client, worker, and replayer
///
/// `runClient`, `runWorker`, and `runReplayer` each wrap the work of the matching hook and call
/// `next` to run it. Each closure can run the work in a task-local scope, alongside child tasks, or
/// inside a `do`/`catch` that handles its error:
///
/// ```swift
/// let plugin = SimplePlugin(
///     name: "my-org.deployment",
///     runWorker: { worker, next in
///         try await withLogger(mergingMetadata: ["deployment": "blue"]) { _ in
///             try await next(worker)
///         }
///     }
/// )
/// ```
public struct SimplePlugin: ClientPlugin, WorkerPlugin {
    /// A human-readable name for this plugin, used in diagnostics.
    public let name: String

    /// The plugin's version, or an empty string if it has none.
    public let version: String

    /// Transforms the existing data converter, or `nil` to leave it unchanged.
    public let dataConverter: (@Sendable (DataConverter) -> DataConverter)?

    /// Interceptors appended to a client's interceptors.
    public let clientInterceptors: [any ClientInterceptor]

    /// Interceptors appended to a worker's or replayer's interceptors.
    public let workerInterceptors: [any WorkerInterceptor]

    /// Activities registered with a worker.
    public let activities: [any ActivityDefinition]

    /// Workflows registered with a worker or replayer.
    public let workflows: [any WorkflowDefinition.Type]

    /// Wraps the work of ``run(client:next:)``, and calls `next` to run it.
    ///
    /// If the closure returns without a result from `next`, ``run(client:next:)`` throws the error
    /// that `next` threw, or one saying that `next` wasn't called.
    public let runClient:
        (
            nonisolated(nonsending) @Sendable (
                TemporalClient,
                _ next: nonisolated(nonsending) (TemporalClient) async throws -> Void
            ) async throws -> Void
        )?

    /// Wraps the work of ``run(worker:next:)``, and calls `next` to run it.
    public let runWorker:
        (
            nonisolated(nonsending) @Sendable (
                TemporalWorker,
                _ next: nonisolated(nonsending) (TemporalWorker) async throws -> Void
            ) async throws -> Void
        )?

    /// Wraps the work of ``run(replayer:next:)``, and calls `next` to run it.
    public let runReplayer:
        (
            nonisolated(nonsending) @Sendable (
                WorkflowReplayer,
                _ next: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
            ) async throws -> WorkflowReplayResult
        )?

    /// Creates a new simple plugin.
    ///
    /// - Parameters:
    ///   - name: A human-readable name for this plugin, used in diagnostics.
    ///   - version: The plugin's version. Defaults to an empty string.
    ///   - dataConverter: Transforms the existing data converter. Defaults to `nil`, which leaves it
    ///     unchanged.
    ///   - clientInterceptors: Interceptors appended to a client's interceptors. Defaults to none.
    ///   - workerInterceptors: Interceptors appended to a worker's or replayer's interceptors.
    ///     Defaults to none.
    ///   - activities: Activities registered with a worker. Defaults to none.
    ///   - workflows: Workflows registered with a worker or replayer. Defaults to none.
    ///   - runClient: Wraps the work of ``run(client:next:)``. Defaults to `nil`.
    ///   - runWorker: Wraps the work of ``run(worker:next:)``. Defaults to `nil`.
    ///   - runReplayer: Wraps the work of ``run(replayer:next:)``. Defaults to `nil`.
    public init(
        name: String,
        version: String = "",
        dataConverter: (@Sendable (DataConverter) -> DataConverter)? = nil,
        clientInterceptors: [any ClientInterceptor] = [],
        workerInterceptors: [any WorkerInterceptor] = [],
        activities: [any ActivityDefinition] = [],
        workflows: [any WorkflowDefinition.Type] = [],
        runClient: (
            nonisolated(nonsending) @Sendable (
                TemporalClient,
                _ next: nonisolated(nonsending) (TemporalClient) async throws -> Void
            ) async throws -> Void
        )? = nil,
        runWorker: (
            nonisolated(nonsending) @Sendable (
                TemporalWorker,
                _ next: nonisolated(nonsending) (TemporalWorker) async throws -> Void
            ) async throws -> Void
        )? = nil,
        runReplayer: (
            nonisolated(nonsending) @Sendable (
                WorkflowReplayer,
                _ next: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
            ) async throws -> WorkflowReplayResult
        )? = nil
    ) {
        self.name = name
        self.version = version
        self.dataConverter = dataConverter
        self.clientInterceptors = clientInterceptors
        self.workerInterceptors = workerInterceptors
        self.activities = activities
        self.workflows = workflows
        self.runClient = runClient
        self.runWorker = runWorker
        self.runReplayer = runReplayer
    }

    public func configureClient(_ configuration: inout TemporalClient.Configuration) {
        if let dataConverter {
            configuration.dataConverter = dataConverter(configuration.dataConverter)
        }
        configuration.interceptors.append(contentsOf: clientInterceptors)
    }

    public func configureWorker(_ configuration: inout TemporalWorker.Configuration) {
        if let dataConverter {
            configuration.dataConverter = dataConverter(configuration.dataConverter)
        }
        configuration.interceptors.append(contentsOf: workerInterceptors)
    }

    public func configureReplayer(_ configuration: inout WorkflowReplayer.Configuration) {
        if let dataConverter {
            configuration.dataConverter = dataConverter(configuration.dataConverter)
        }
        configuration.interceptors.append(contentsOf: workerInterceptors)
    }

    public nonisolated(nonsending) func run<Result: Sendable>(
        client: TemporalClient,
        next: nonisolated(nonsending) (TemporalClient) async throws -> sending Result
    ) async throws -> sending Result {
        guard let runClient else {
            return try await next(client)
        }
        var result: Result?
        var nextError: (any Error)?
        try await runClient(client) { client in
            do {
                result = try await next(client)
            } catch {
                nextError = error
                throw error
            }
        }
        if let result {
            return result
        }
        throw nextError ?? TemporalSDKError("The runClient closure of SimplePlugin \"\(name)\" returned without calling next.")
    }

    public nonisolated(nonsending) func run(
        worker: TemporalWorker,
        next: nonisolated(nonsending) (TemporalWorker) async throws -> Void
    ) async throws {
        guard let runWorker else {
            return try await next(worker)
        }
        try await runWorker(worker, next)
    }

    public nonisolated(nonsending) func run(
        replayer: WorkflowReplayer,
        next: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
    ) async throws -> WorkflowReplayResult {
        guard let runReplayer else {
            return try await next(replayer)
        }
        return try await runReplayer(replayer, next)
    }
}
