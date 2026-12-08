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

import Synchronization
import Temporal
import Testing

private struct LifecycleTestError: Error, Equatable {
    let tag: String
}

// MARK: - Client lifecycle hook

@Suite(.tags(.pluginTests))
struct ClientLifecycleHookTests {
    private struct DefaultPlugin: ClientPlugin {}

    private struct RecordingClientPlugin: ClientPlugin {
        let onBefore: @Sendable () -> Void
        let onAfter: @Sendable () -> Void

        nonisolated(nonsending) func run<Result: Sendable>(
            client: TemporalClient,
            next: nonisolated(nonsending) (TemporalClient) async throws -> sending Result
        ) async throws -> sending Result {
            onBefore()
            let result = try await next(client)
            onAfter()
            return result
        }
    }

    private struct ReplacingClientPlugin: ClientPlugin {
        let replacement: TemporalClient

        nonisolated(nonsending) func run<Result: Sendable>(
            client: TemporalClient,
            next: nonisolated(nonsending) (TemporalClient) async throws -> sending Result
        ) async throws -> sending Result {
            try await next(replacement)
        }
    }

    @Test
    func defaultRunPassesTheClientToNext() async throws {
        let client = try PluginFixtures.client()
        let result = try await DefaultPlugin().run(client: client) { received in
            #expect(received === client)
            return "next-value"
        }
        #expect(result == "next-value")
    }

    @Test
    func customRunRunsBeforeAndAfterNext() async throws {
        let log = Mutex<[String]>([])
        // Called through the protocol, so this fails if the method doesn't satisfy the requirement.
        let plugin: any ClientPlugin = RecordingClientPlugin(
            onBefore: { log.withLock { $0.append("before") } },
            onAfter: { log.withLock { $0.append("after") } }
        )

        let result: Int = try await plugin.run(client: try PluginFixtures.client()) { _ in
            log.withLock { $0.append("body") }
            return 42
        }

        #expect(result == 42)
        #expect(log.withLock { $0 } == ["before", "body", "after"])
    }

    @Test
    func runChainComposesInArrayOrder() async throws {
        let log = Mutex<[String]>([])
        func make(_ name: String) -> RecordingClientPlugin {
            RecordingClientPlugin(
                onBefore: { log.withLock { $0.append("\(name).before") } },
                onAfter: { log.withLock { $0.append("\(name).after") } }
            )
        }
        let plugins: [any ClientPlugin] = [make("A"), make("B")]

        let result: String = try await applyClientRunChain(plugins: plugins[...], client: try PluginFixtures.client()) { _ in
            log.withLock { $0.append("body") }
            return "ok"
        }

        #expect(result == "ok")
        #expect(log.withLock { $0 } == ["A.before", "B.before", "body", "B.after", "A.after"])
    }

    @Test
    func bodyReceivesTheClientTheInnermostPluginPasses() async throws {
        let replacement = try PluginFixtures.client()
        let plugins: [any ClientPlugin] = [ReplacingClientPlugin(replacement: replacement), DefaultPlugin()]

        let received = try await applyClientRunChain(plugins: plugins[...], client: try PluginFixtures.client()) { $0 }

        #expect(received === replacement)
    }

    @Test
    func runChainPropagatesBodyError() async throws {
        // These test plugins only record their after-marker when `next` returns.
        let log = Mutex<[String]>([])
        func make(_ name: String) -> RecordingClientPlugin {
            RecordingClientPlugin(
                onBefore: { log.withLock { $0.append("\(name).before") } },
                onAfter: { log.withLock { $0.append("\(name).after") } }
            )
        }
        let plugins: [any ClientPlugin] = [make("A"), make("B")]
        let client = try PluginFixtures.client()

        await #expect(throws: LifecycleTestError(tag: "boom")) {
            let _: String = try await applyClientRunChain(plugins: plugins[...], client: client) { _ in
                throw LifecycleTestError(tag: "boom")
            }
        }

        #expect(log.withLock { $0 } == ["A.before", "B.before"])
    }

    @Test
    func emptyPluginChainCallsBodyDirectly() async throws {
        let client = try PluginFixtures.client()
        let received = try await applyClientRunChain(plugins: ArraySlice<any ClientPlugin>([]), client: client) { $0 }
        #expect(received === client)
    }
}

// MARK: - Worker lifecycle hook

@Suite(.tags(.pluginTests))
struct WorkerLifecycleHookTests {
    private struct DefaultPlugin: WorkerPlugin {}

    private struct RecordingWorkerPlugin: WorkerPlugin {
        let onBefore: @Sendable () -> Void
        let onAfter: @Sendable () -> Void

        nonisolated(nonsending) func run(
            worker: TemporalWorker,
            next: nonisolated(nonsending) (TemporalWorker) async throws -> Void
        ) async throws {
            onBefore()
            try await next(worker)
            onAfter()
        }
    }

    private struct ReplacingWorkerPlugin: WorkerPlugin {
        let replacement: TemporalWorker

        nonisolated(nonsending) func run(
            worker: TemporalWorker,
            next: nonisolated(nonsending) (TemporalWorker) async throws -> Void
        ) async throws {
            try await next(replacement)
        }
    }

    @Test
    func defaultRunPassesTheWorkerToNext() async throws {
        let worker = try PluginFixtures.worker()
        let received = Mutex<TemporalWorker?>(nil)
        try await DefaultPlugin().run(worker: worker) { passed in
            received.withLock { $0 = passed }
        }
        #expect(received.withLock { $0 } === worker)
    }

    @Test
    func customRunRunsBeforeAndAfterNext() async throws {
        let log = Mutex<[String]>([])
        // Called through the protocol, so this fails if the method doesn't satisfy the requirement.
        let plugin: any WorkerPlugin = RecordingWorkerPlugin(
            onBefore: { log.withLock { $0.append("before") } },
            onAfter: { log.withLock { $0.append("after") } }
        )

        try await plugin.run(worker: try PluginFixtures.worker()) { _ in
            log.withLock { $0.append("body") }
        }

        #expect(log.withLock { $0 } == ["before", "body", "after"])
    }

    @Test
    func runChainComposesInArrayOrder() async throws {
        let log = Mutex<[String]>([])
        func make(_ name: String) -> RecordingWorkerPlugin {
            RecordingWorkerPlugin(
                onBefore: { log.withLock { $0.append("\(name).before") } },
                onAfter: { log.withLock { $0.append("\(name).after") } }
            )
        }
        let plugins: [any WorkerPlugin] = [make("A"), make("B")]

        try await applyWorkerRunChain(plugins: plugins[...], worker: try PluginFixtures.worker()) { _ in
            log.withLock { $0.append("body") }
        }

        #expect(log.withLock { $0 } == ["A.before", "B.before", "body", "B.after", "A.after"])
    }

    @Test
    func bodyReceivesTheWorkerTheInnermostPluginPasses() async throws {
        let replacement = try PluginFixtures.worker()
        let plugins: [any WorkerPlugin] = [ReplacingWorkerPlugin(replacement: replacement), DefaultPlugin()]
        let received = Mutex<TemporalWorker?>(nil)

        try await applyWorkerRunChain(plugins: plugins[...], worker: try PluginFixtures.worker()) { passed in
            received.withLock { $0 = passed }
        }

        #expect(received.withLock { $0 } === replacement)
    }

    @Test
    func runChainPropagatesBodyError() async throws {
        let log = Mutex<[String]>([])
        func make(_ name: String) -> RecordingWorkerPlugin {
            RecordingWorkerPlugin(
                onBefore: { log.withLock { $0.append("\(name).before") } },
                onAfter: { log.withLock { $0.append("\(name).after") } }
            )
        }
        let plugins: [any WorkerPlugin] = [make("A"), make("B")]
        let worker = try PluginFixtures.worker()

        await #expect(throws: LifecycleTestError(tag: "boom")) {
            try await applyWorkerRunChain(plugins: plugins[...], worker: worker) { _ in
                throw LifecycleTestError(tag: "boom")
            }
        }

        #expect(log.withLock { $0 } == ["A.before", "B.before"])
    }

    @Test
    func emptyPluginChainCallsBodyDirectly() async throws {
        let worker = try PluginFixtures.worker()
        let received = Mutex<TemporalWorker?>(nil)
        try await applyWorkerRunChain(plugins: ArraySlice<any WorkerPlugin>([]), worker: worker) { passed in
            received.withLock { $0 = passed }
        }
        #expect(received.withLock { $0 } === worker)
    }
}

// MARK: - Replayer lifecycle hook

@Suite(.tags(.pluginTests))
struct ReplayerLifecycleHookTests {
    private struct DefaultPlugin: WorkerPlugin {}

    private struct RecordingReplayerPlugin: WorkerPlugin {
        let onBefore: @Sendable () -> Void
        let onAfter: @Sendable () -> Void

        nonisolated(nonsending) func run(
            replayer: WorkflowReplayer,
            next: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
        ) async throws -> WorkflowReplayResult {
            onBefore()
            let result = try await next(replayer)
            onAfter()
            return result
        }
    }

    private struct ReplacingReplayerPlugin: WorkerPlugin {
        let replacement: WorkflowReplayer

        nonisolated(nonsending) func run(
            replayer: WorkflowReplayer,
            next: nonisolated(nonsending) (WorkflowReplayer) async throws -> WorkflowReplayResult
        ) async throws -> WorkflowReplayResult {
            try await next(replacement)
        }
    }

    @Test
    func defaultRunPassesTheReplayerToNext() async throws {
        let replayer = PluginFixtures.replayer()
        let result = try await DefaultPlugin().run(replayer: replayer) { received in
            #expect(received === replayer)
            return try PluginFixtures.replayResult(workflowID: "next-value")
        }
        #expect(result.history.id == "next-value")
    }

    @Test
    func customRunRunsBeforeAndAfterNext() async throws {
        let log = Mutex<[String]>([])
        // Called through the protocol, so this fails if the method doesn't satisfy the requirement.
        let plugin: any WorkerPlugin = RecordingReplayerPlugin(
            onBefore: { log.withLock { $0.append("before") } },
            onAfter: { log.withLock { $0.append("after") } }
        )

        let result = try await plugin.run(replayer: PluginFixtures.replayer()) { _ in
            log.withLock { $0.append("body") }
            return try PluginFixtures.replayResult(workflowID: "replayed")
        }

        #expect(result.history.id == "replayed")
        #expect(log.withLock { $0 } == ["before", "body", "after"])
    }

    @Test
    func runChainComposesInArrayOrder() async throws {
        let log = Mutex<[String]>([])
        func make(_ name: String) -> RecordingReplayerPlugin {
            RecordingReplayerPlugin(
                onBefore: { log.withLock { $0.append("\(name).before") } },
                onAfter: { log.withLock { $0.append("\(name).after") } }
            )
        }
        let plugins: [any WorkerPlugin] = [make("A"), make("B")]

        let result = try await applyReplayerRunChain(plugins: plugins[...], replayer: PluginFixtures.replayer()) { _ in
            log.withLock { $0.append("body") }
            return try PluginFixtures.replayResult(workflowID: "ok")
        }

        #expect(result.history.id == "ok")
        #expect(log.withLock { $0 } == ["A.before", "B.before", "body", "B.after", "A.after"])
    }

    @Test
    func bodyReceivesTheReplayerTheInnermostPluginPasses() async throws {
        let replacement = PluginFixtures.replayer()
        let plugins: [any WorkerPlugin] = [ReplacingReplayerPlugin(replacement: replacement), DefaultPlugin()]

        _ = try await applyReplayerRunChain(plugins: plugins[...], replayer: PluginFixtures.replayer()) { received in
            #expect(received === replacement)
            return try PluginFixtures.replayResult(workflowID: "ok")
        }
    }

    @Test
    func runChainPropagatesBodyError() async throws {
        let log = Mutex<[String]>([])
        func make(_ name: String) -> RecordingReplayerPlugin {
            RecordingReplayerPlugin(
                onBefore: { log.withLock { $0.append("\(name).before") } },
                onAfter: { log.withLock { $0.append("\(name).after") } }
            )
        }
        let plugins: [any WorkerPlugin] = [make("A"), make("B")]

        await #expect(throws: LifecycleTestError(tag: "boom")) {
            _ = try await applyReplayerRunChain(plugins: plugins[...], replayer: PluginFixtures.replayer()) { _ in
                throw LifecycleTestError(tag: "boom")
            }
        }

        #expect(log.withLock { $0 } == ["A.before", "B.before"])
    }

    @Test
    func emptyPluginChainCallsBodyDirectly() async throws {
        let replayer = PluginFixtures.replayer()
        let result = try await applyReplayerRunChain(plugins: ArraySlice<any WorkerPlugin>([]), replayer: replayer) { received in
            #expect(received === replayer)
            return try PluginFixtures.replayResult(workflowID: "direct")
        }
        #expect(result.history.id == "direct")
    }
}
