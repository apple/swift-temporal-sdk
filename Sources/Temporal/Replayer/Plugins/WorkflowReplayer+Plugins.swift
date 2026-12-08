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

import Logging

extension WorkflowReplayer.Configuration {
    /// Runs each plugin's ``WorkerPlugin/configureReplayer(_:)`` in order, appends their
    /// ``WorkerPlugin/workflows``, then restores `plugins`, so a plugin's changes to the list have
    /// no effect.
    package mutating func applyPlugins() {
        let plugins = self.plugins
        let logger = Logger.current
        for plugin in plugins {
            logger.debug("Applying replayer plugin", metadata: [LoggingKeys.pluginName: "\(plugin.name)"])
            plugin.configureReplayer(&self)
        }
        self.workflows += plugins.flatMap(\.workflows)
        self.plugins = plugins
    }
}

/// Wraps `body` in each plugin's ``WorkerPlugin/run(replayer:next:)``.
package nonisolated(nonsending) func applyReplayerRunChain(
    plugins: ArraySlice<any WorkerPlugin>,
    replayer: WorkflowReplayer,
    body: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
) async throws -> WorkflowReplayResult {
    guard let plugin = plugins.first else {
        return try await body(replayer)
    }
    return try await plugin.run(replayer: replayer) { replayer in
        try await applyReplayerRunChain(
            plugins: plugins.dropFirst(),
            replayer: replayer,
            body: body
        )
    }
}
