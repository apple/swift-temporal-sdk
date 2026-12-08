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

/// A plugin that customizes a ``TemporalClient`` before it connects, and can wrap the client while
/// it runs.
///
/// Each plugin's ``configureClient(_:)`` is called with the ``TemporalClient/Configuration`` before
/// the client connects, in the order the plugins appear in
/// ``TemporalClient/Configuration/plugins``. A plugin can append interceptors, replace the data
/// converter, or set any other field except ``TemporalClient/Configuration/plugins``.
///
/// ## Implementing a plugin
///
/// Implement only the requirements you need; the others have defaults:
///
/// ```swift
/// struct AuthPlugin: ClientPlugin {
///     let token: String
///
///     func configureClient(_ configuration: inout TemporalClient.Configuration) {
///         configuration.apiKey = token
///     }
/// }
/// ```
///
/// ## Relationship to interceptors
///
/// An interceptor runs once per request, while a plugin's ``configureClient(_:)`` runs once, at
/// configuration time. A plugin can contribute interceptors by appending them to
/// ``TemporalClient/Configuration/interceptors`` in ``configureClient(_:)``.
public protocol ClientPlugin: TemporalPlugin {
    /// Customizes a client configuration before the client connects.
    ///
    /// The mutated configuration is passed to the next plugin, and finally to the client.
    ///
    /// - Parameter configuration: The configuration to customize.
    func configureClient(_ configuration: inout TemporalClient.Configuration)

    /// Wraps the client while it runs.
    ///
    /// Implementations must invoke `next` exactly once and return the value it produces. The
    /// default implementation only calls `next` with `client`. When several plugins are set, the
    /// first in ``TemporalClient/Configuration/plugins`` wraps the others.
    ///
    /// With ``TemporalClient/connect(transport:configuration:_:)``, the hook wraps the body passed
    /// to `connect`. The body receives the client that the innermost plugin passes to `next`. With
    /// ``TemporalClient/init(transport:configuration:)``, the hook wraps ``TemporalClient/run()``,
    /// and `next` returns once the client stops.
    ///
    /// - Important: Copy this signature exactly, including `nonisolated(nonsending)` and both
    ///   `sending` keywords. Otherwise the default implementation can silently run instead.
    ///
    /// - Parameters:
    ///   - client: The client.
    ///   - next: Runs the rest of the plugin chain and then the work, with the client you pass
    ///     to it.
    /// - Returns: The value produced by `next`.
    nonisolated(nonsending) func run<Result: Sendable>(
        client: TemporalClient,
        next: nonisolated(nonsending) (TemporalClient) async throws -> sending Result
    ) async throws -> sending Result
}

extension ClientPlugin {
    public func configureClient(_ configuration: inout TemporalClient.Configuration) {}

    public nonisolated(nonsending) func run<Result: Sendable>(
        client: TemporalClient,
        next: nonisolated(nonsending) (TemporalClient) async throws -> sending Result
    ) async throws -> sending Result {
        try await next(client)
    }
}
