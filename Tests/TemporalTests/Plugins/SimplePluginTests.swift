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

private struct SimplePluginTestError: Error, Equatable {
    let tag: String
}

struct MarkerPayloadCodec: PayloadCodec {
    func encode(payloads: some Collection<Api.Common.V1.Payload>) async throws -> [Api.Common.V1.Payload] {
        Array(payloads)
    }
    func decode(payloads: some Collection<Api.Common.V1.Payload>) async throws -> [Api.Common.V1.Payload] {
        Array(payloads)
    }
}

@Suite(.tags(.pluginTests))
struct SimplePluginTests {
    @Workflow
    struct PingWorkflow {
        mutating func run(context: WorkflowContext<Self>, input: Void) async throws {}
    }

    @Workflow
    struct ConfiguredWorkflow {
        mutating func run(context: WorkflowContext<Self>, input: Void) async throws {}
    }

    private static let markerCodecPlugin = SimplePlugin(
        name: "marker",
        dataConverter: { existing in
            DataConverter(
                payloadConverter: existing.payloadConverter,
                failureConverter: existing.failureConverter,
                payloadCodec: MarkerPayloadCodec()
            )
        }
    )

    // MARK: - Client side

    @Test
    func clientInterceptorsAreAppended() {
        var configuration = TemporalClient.Configuration(
            instrumentation: .init(serverHostname: "localhost")
        )
        let initialCount = configuration.interceptors.count

        let plugin = SimplePlugin(
            name: "test",
            clientInterceptors: [TemporalClientTracingInterceptor()]
        )
        plugin.configureClient(&configuration)

        #expect(configuration.interceptors.count == initialCount + 1)
        #expect(configuration.interceptors.last is TemporalClientTracingInterceptor)
    }

    @Test
    func clientDataConverterClosureRunsWithExistingConverter() {
        var configuration = TemporalClient.Configuration(
            instrumentation: .init(serverHostname: "localhost")
        )
        let captured = Mutex<DataConverter?>(nil)

        let plugin = SimplePlugin(
            name: "test",
            dataConverter: { existing in
                captured.withLock { $0 = existing }
                return DataConverter(
                    payloadConverter: existing.payloadConverter,
                    failureConverter: existing.failureConverter,
                    payloadCodec: MarkerPayloadCodec()
                )
            }
        )
        plugin.configureClient(&configuration)

        #expect(captured.withLock { $0 != nil })
        #expect(configuration.dataConverter.payloadCodec is MarkerPayloadCodec)
    }

    @Test
    func clientDataConvertersComposeInArrayOrder() {
        // The second plugin has to receive the first one's converter, not the original.
        let chain = Mutex<[String]>([])
        let secondSawMarkerCodec = Mutex<Bool?>(nil)

        let first = SimplePlugin(
            name: "first",
            dataConverter: { existing in
                chain.withLock { $0.append("first") }
                return DataConverter(
                    payloadConverter: existing.payloadConverter,
                    failureConverter: existing.failureConverter,
                    payloadCodec: MarkerPayloadCodec()
                )
            }
        )
        let second = SimplePlugin(
            name: "second",
            dataConverter: { existing in
                chain.withLock { $0.append("second") }
                secondSawMarkerCodec.withLock { $0 = existing.payloadCodec is MarkerPayloadCodec }
                return existing
            }
        )

        var configuration = TemporalClient.Configuration(
            instrumentation: .init(serverHostname: "localhost"),
            plugins: [first, second]
        )

        configuration.applyPlugins()

        #expect(chain.withLock { $0 } == ["first", "second"])
        #expect(secondSawMarkerCodec.withLock { $0 } == true)
        #expect(configuration.dataConverter.payloadCodec is MarkerPayloadCodec)
    }

    // MARK: - Worker side

    @Test
    func workerInterceptorsAreAppended() {
        var configuration = TemporalWorker.Configuration(
            namespace: "test",
            taskQueue: "test-queue",
            instrumentation: .init(serverHostname: "localhost")
        )
        let initialCount = configuration.interceptors.count

        let plugin = SimplePlugin(
            name: "test",
            workerInterceptors: [TemporalWorkerTracingInterceptor()]
        )
        plugin.configureWorker(&configuration)

        #expect(configuration.interceptors.count == initialCount + 1)
        #expect(configuration.interceptors.last is TemporalWorkerTracingInterceptor)
    }

    @Test
    func workerDataConverterIsTransformed() {
        var configuration = TemporalWorker.Configuration(
            namespace: "test",
            taskQueue: "test-queue",
            instrumentation: .init(serverHostname: "localhost")
        )

        Self.markerCodecPlugin.configureWorker(&configuration)

        #expect(configuration.dataConverter.payloadCodec is MarkerPayloadCodec)
    }

    // MARK: - Replayer

    @Test
    func replayerInterceptorsAreAppended() {
        var configuration = WorkflowReplayer.Configuration()
        let initialCount = configuration.interceptors.count

        let plugin = SimplePlugin(
            name: "test",
            workerInterceptors: [TemporalWorkerTracingInterceptor()]
        )
        plugin.configureReplayer(&configuration)

        #expect(configuration.interceptors.count == initialCount + 1)
        #expect(configuration.interceptors.last is TemporalWorkerTracingInterceptor)
    }

    @Test
    func replayerDataConverterIsTransformed() {
        var configuration = WorkflowReplayer.Configuration()

        Self.markerCodecPlugin.configureReplayer(&configuration)

        #expect(configuration.dataConverter.payloadCodec is MarkerPayloadCodec)
    }

    @Test
    func replayerApplyAppendsSimplePluginWorkflows() {
        // `WorkflowReplayer` keeps its configuration private, so call `applyPlugins()` directly.
        let plugin = SimplePlugin(name: "test", workflows: [PingWorkflow.self])
        var configuration = WorkflowReplayer.Configuration(
            workflows: [ConfiguredWorkflow.self],
            plugins: [plugin]
        )

        configuration.applyPlugins()

        #expect(configuration.workflows.count == 2)
        #expect(configuration.workflows.first == ConfiguredWorkflow.self)
        #expect(configuration.workflows.last == PingWorkflow.self)
    }

    // MARK: - Lifecycle closures

    @Test
    func runClientWithoutClosureForwardsToNext() async throws {
        let client = try PluginFixtures.client()
        let result = try await SimplePlugin(name: "test").run(client: client) { received in
            #expect(received === client)
            return "next-value"
        }
        #expect(result == "next-value")
    }

    @Test
    func runClientClosureRunsAroundNext() async throws {
        let log = Mutex<[String]>([])
        let client = try PluginFixtures.client()
        let plugin = SimplePlugin(
            name: "test",
            runClient: { received, next in
                #expect(received === client)
                log.withLock { $0.append("before") }
                try await next(received)
                log.withLock { $0.append("after") }
            }
        )

        let result: Int = try await plugin.run(client: client) { _ in
            log.withLock { $0.append("body") }
            return 42
        }

        #expect(result == 42)
        #expect(log.withLock { $0 } == ["before", "body", "after"])
    }

    @Test
    func runClientClosureThatSkipsNextThrows() async throws {
        let plugin = SimplePlugin(name: "my-org.skipper", runClient: { _, _ in })
        let client = try PluginFixtures.client()

        let error = await #expect(throws: (any Error).self) {
            let _: Int = try await plugin.run(client: client) { _ in 1 }
        }

        let message = (error as? any TemporalError)?.message
        #expect(message == "The runClient closure of SimplePlugin \"my-org.skipper\" returned without calling next.")
    }

    @Test
    func runClientClosureThatSwallowsTheWorkErrorRethrowsIt() async throws {
        let plugin = SimplePlugin(
            name: "test",
            runClient: { client, next in
                do {
                    try await next(client)
                } catch {}
            }
        )
        let client = try PluginFixtures.client()

        await #expect(throws: SimplePluginTestError(tag: "from-body")) {
            let _: Int = try await plugin.run(client: client) { _ in
                throw SimplePluginTestError(tag: "from-body")
            }
        }
    }

    @Test
    func runWorkerWithoutClosureForwardsToNext() async throws {
        let worker = try PluginFixtures.worker()
        let received = Mutex<TemporalWorker?>(nil)
        try await SimplePlugin(name: "test").run(worker: worker) { passed in
            received.withLock { $0 = passed }
        }
        #expect(received.withLock { $0 } === worker)
    }

    @Test
    func runWorkerClosureRunsAroundNext() async throws {
        let log = Mutex<[String]>([])
        let worker = try PluginFixtures.worker()
        let plugin = SimplePlugin(
            name: "test",
            runWorker: { received, next in
                #expect(received === worker)
                log.withLock { $0.append("before") }
                try await next(received)
                log.withLock { $0.append("after") }
            }
        )

        try await plugin.run(worker: worker) { _ in
            log.withLock { $0.append("body") }
        }

        #expect(log.withLock { $0 } == ["before", "body", "after"])
    }

    @Test
    func runReplayerWithoutClosureForwardsToNext() async throws {
        let replayer = PluginFixtures.replayer()
        let result = try await SimplePlugin(name: "test").run(replayer: replayer) { received in
            #expect(received === replayer)
            return try PluginFixtures.replayResult(workflowID: "replayed")
        }
        #expect(result.history.id == "replayed")
    }

    @Test
    func runReplayerClosureRunsAroundNext() async throws {
        let log = Mutex<[String]>([])
        let replayer = PluginFixtures.replayer()
        let plugin = SimplePlugin(
            name: "test",
            runReplayer: { received, next in
                #expect(received === replayer)
                log.withLock { $0.append("before") }
                let result = try await next(received)
                log.withLock { $0.append("after") }
                return result
            }
        )

        let result = try await plugin.run(replayer: replayer) { _ in
            log.withLock { $0.append("body") }
            return try PluginFixtures.replayResult(workflowID: "replayed")
        }

        #expect(result.history.id == "replayed")
        #expect(log.withLock { $0 } == ["before", "body", "after"])
    }
}
