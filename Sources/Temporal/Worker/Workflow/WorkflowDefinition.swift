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

/// A protocol defining a Temporal workflow implementation.
///
/// Workflows orchestrate the execution of activities and other workflows, providing durable execution
/// guarantees across failures and maintaining state throughout their lifecycle.
///
/// ## Key characteristics
///
/// - **Deterministic**: Workflow code must be deterministic to support replay-based recovery
/// - **Durable**: Workflow state persists across worker restarts and failures
/// - **Versioned**: Workflows support versioning for backward compatibility
/// - **Long-running**: Workflows can execute for extended periods (days, months, or years)
///
/// ## Usage
///
/// ```swift
/// struct OrderProcessingWorkflow: WorkflowDefinition {
///     init(input: OrderRequest) {}
///
///     mutating func run(context: WorkflowContext<Self>, input: OrderRequest) async throws -> OrderResult {
///         try await context.executeActivity(
///             ProcessOrderActivity.self,
///             options: .init(startToCloseTimeout: .seconds(30)),
///             input: input
///         )
///     }
/// }
/// ```
///
/// > Note: Most workflows don't conform to this protocol manually but use the ``Workflow(name:)`` macro instead,
/// > which adds the conformance and generates the signal, query, and update definitions.
public protocol WorkflowDefinition: Sendable {
    /// The workflow's input type.
    associatedtype Input: Sendable

    /// The workflow's output type.
    associatedtype Output: Sendable

    /// The workflow name used for registration and execution.
    ///
    /// This identifier is used by Temporal to route workflow execution requests to the appropriate implementation.
    /// Defaults to the string representation of the conforming type.
    static var name: String { get }

    /// The signal definitions supported by this workflow.
    ///
    /// Signals are asynchronous messages that can be sent to a running workflow to trigger
    /// specific behavior or state changes. Defaults to an empty array.
    static var signals: [any WorkflowSignalDefinition<Self>] { get }

    /// The query definitions supported by this workflow.
    ///
    /// Queries are synchronous, read-only requests that can be sent to a running workflow
    /// to retrieve current state information. Defaults to an empty array.
    static var queries: [any WorkflowQueryDefinition<Self>] { get }

    /// The update definitions supported by this workflow.
    ///
    /// Updates are synchronous requests that can modify workflow state and return a result.
    /// Defaults to an empty array.
    static var updates: [any WorkflowUpdateDefinition<Self>] { get }

    /// The error types that fail a workflow execution of this type instead of its workflow task.
    ///
    /// These types are combined with ``TemporalWorker/Configuration/workflowFailureErrorTypes``
    /// and match the same way. Set them with the `failureErrorTypes` argument of the `@Workflow`
    /// macro. Defaults to an empty array.
    ///
    /// If you implement this yourself, declare it as `[any Error.Type]`. A property with an inferred
    /// type such as `[MyError.Type]` doesn't satisfy this requirement and is ignored. In a type
    /// annotated with `@Workflow`, the macro reports such a declaration as an error, but it can't
    /// check declarations in extensions or in types that conform without the macro.
    static var failureErrorTypes: [any Error.Type] { get }

    /// Creates a new workflow instance.
    ///
    /// The Temporal SDK calls this initializer when starting a new workflow execution.
    /// Use this method to set up initial workflow state based on the provided input.
    ///
    /// - Parameter input: The input data for the workflow execution.
    init(input: Input)

    /// Executes the workflow logic.
    ///
    /// This method contains the core workflow implementation and defines the orchestration
    /// of activities, child workflows, and other workflow operations.
    /// Use the provided ``WorkflowContext`` to access workflow operations.
    ///
    /// - Parameters:
    ///   - context: The workflow execution context providing access to all workflow operations.
    ///   - input: The workflow input.
    /// - Returns: The workflow execution result.
    /// - Throws: A ``TemporalFailureError``, or an error matching ``failureErrorTypes`` or
    ///   ``TemporalWorker/Configuration/workflowFailureErrorTypes``, fails the workflow execution.
    ///   Any other error fails the workflow task.
    mutating func run(context: WorkflowContext<Self>, input: Input) async throws -> Output
}

extension WorkflowDefinition {
    public static var name: String {
        String(describing: self)
    }

    public static var signals: [any WorkflowSignalDefinition<Self>] {
        []
    }

    public static var queries: [any WorkflowQueryDefinition<Self>] {
        []
    }

    public static var updates: [any WorkflowUpdateDefinition<Self>] {
        []
    }

    public static var failureErrorTypes: [any Error.Type] {
        []
    }
}
