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

/// A plugin that customizes a ``TemporalWorker`` before it starts and a ``WorkflowReplayer`` before
/// it replays, and can wrap the running worker and each replay.
///
/// Each plugin's ``configureWorker(_:)`` is called with the ``TemporalWorker/Configuration`` before
/// the worker starts, in the order the plugins appear in ``TemporalWorker/Configuration/plugins``.
/// A plugin can append interceptors, adjust options such as slot suppliers, and contribute
/// ``activities`` and ``workflows``.
///
/// ## Implementing a plugin
///
/// Implement only the requirements you need; the others have defaults:
///
/// ```swift
/// struct MetricsPlugin: WorkerPlugin {
///     func configureWorker(_ configuration: inout TemporalWorker.Configuration) {
///         configuration.interceptors.append(MetricsInterceptor())
///     }
/// }
/// ```
///
/// ## Customizing the replayer
///
/// The same plugin can customize a ``WorkflowReplayer`` through ``configureReplayer(_:)``. Use it
/// for anything that must match the original run during replay, such as the data converter, and for
/// logging or metrics.
public protocol WorkerPlugin: TemporalPlugin {
    /// Activities this plugin registers with the worker.
    ///
    /// They're registered alongside the activities passed to
    /// ``TemporalWorker/init(configuration:transport:activityContainers:activities:workflows:)``.
    /// A replayer ignores them, since replay only runs workflow code.
    ///
    /// - Warning: Registrations are not deduplicated, so registering an activity name twice
    ///   is an error.
    var activities: [any ActivityDefinition] { get }

    /// Workflows this plugin registers with the worker and the replayer.
    ///
    /// They're registered alongside the workflows passed to
    /// ``TemporalWorker/init(configuration:transport:activityContainers:activities:workflows:)``,
    /// and appended to ``WorkflowReplayer/Configuration/workflows`` when a ``WorkflowReplayer`` is
    /// created.
    ///
    /// - Warning: Registrations are not deduplicated, so registering a workflow name twice
    ///   is an error.
    var workflows: [any WorkflowDefinition.Type] { get }

    /// Customizes a worker configuration before the worker starts.
    ///
    /// The mutated configuration is passed to the next plugin, and finally to the worker.
    ///
    /// - Parameter configuration: The configuration to customize.
    func configureWorker(_ configuration: inout TemporalWorker.Configuration)

    /// Customizes a replayer configuration before replay begins.
    ///
    /// To contribute workflows, use ``workflows`` rather than appending to
    /// ``WorkflowReplayer/Configuration/workflows`` here; doing both registers them twice.
    ///
    /// - Parameter configuration: The replayer configuration to customize.
    func configureReplayer(_ configuration: inout WorkflowReplayer.Configuration)

    /// Wraps the worker while it runs.
    ///
    /// Implementations must invoke `next` exactly once, and throw when it throws. The default
    /// implementation only calls `next` with `worker`. ``TemporalWorker/run()`` only ends by
    /// throwing, usually a `CancellationError` on shutdown. When several plugins are set, the first
    /// in ``TemporalWorker/Configuration/plugins`` wraps the others.
    ///
    /// - Important: Copy this signature exactly, including `nonisolated(nonsending)`. Otherwise the
    ///   default implementation can silently run instead.
    ///
    /// - Parameters:
    ///   - worker: The worker.
    ///   - next: Runs the rest of the plugin chain and then the worker you pass to it.
    nonisolated(nonsending) func run(
        worker: TemporalWorker,
        next: nonisolated(nonsending) (TemporalWorker) async throws -> Void
    ) async throws

    /// Wraps a single replay.
    ///
    /// Implementations must invoke `next` exactly once and return the result it produces. The
    /// default implementation only calls `next` with `replayer`.
    /// ``WorkflowReplayer/replayWorkflows(histories:throwOnReplayFailure:)`` calls this once per
    /// history, so any setup in this method repeats for each history. When several plugins are set,
    /// the first in ``WorkflowReplayer/Configuration/plugins`` wraps the others.
    ///
    /// - Important: Copy this signature exactly, including `nonisolated(nonsending)`. Otherwise the
    ///   default implementation can silently run instead.
    ///
    /// - Parameters:
    ///   - replayer: The replayer.
    ///   - next: Runs the rest of the plugin chain and then the replay, with the replayer you
    ///     pass to it.
    /// - Returns: The result produced by `next`.
    nonisolated(nonsending) func run(
        replayer: WorkflowReplayer,
        next: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
    ) async throws -> WorkflowReplayResult
}

extension WorkerPlugin {
    public var activities: [any ActivityDefinition] { [] }

    public var workflows: [any WorkflowDefinition.Type] { [] }

    public func configureWorker(_ configuration: inout TemporalWorker.Configuration) {}

    public func configureReplayer(_ configuration: inout WorkflowReplayer.Configuration) {}

    public nonisolated(nonsending) func run(
        worker: TemporalWorker,
        next: nonisolated(nonsending) (TemporalWorker) async throws -> Void
    ) async throws {
        try await next(worker)
    }

    public nonisolated(nonsending) func run(
        replayer: WorkflowReplayer,
        next: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
    ) async throws -> WorkflowReplayResult {
        try await next(replayer)
    }
}
