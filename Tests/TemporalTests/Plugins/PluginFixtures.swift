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

import GRPCNIOTransportHTTP2Posix
import SwiftProtobuf
import Temporal

/// Clients, workers, and replayers for the plugin tests, none of which connects to a server.
enum PluginFixtures {
    @Workflow
    struct PingWorkflow {
        mutating func run(context: WorkflowContext<Self>, input: Void) async throws {}
    }

    static func client() throws -> TemporalClient {
        TemporalClient(
            transport: try .http2NIOPosix(target: .dns(host: "localhost", port: 7233), transportSecurity: .plaintext),
            configuration: .init(instrumentation: .init(serverHostname: "localhost"))
        )
    }

    static func worker() throws -> TemporalWorker {
        try TemporalWorker(
            configuration: .init(
                namespace: "test",
                taskQueue: "test-queue",
                instrumentation: .init(serverHostname: "localhost")
            ),
            target: .dns(host: "localhost", port: 7233),
            transportSecurity: .plaintext
        )
    }

    static func replayer() -> WorkflowReplayer {
        WorkflowReplayer(configuration: .init(workflows: [PingWorkflow.self]))
    }

    static func replayResult(workflowID: String) throws -> WorkflowReplayResult {
        let started = Api.History.V1.HistoryEvent.with {
            $0.workflowExecutionStartedEventAttributes = .with { $0.workflowID = workflowID }
        }
        return WorkflowReplayResult(history: try WorkflowHistory(events: [started]))
    }
}
