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

import Temporal
import Testing

@Suite(.tags(.pluginTests))
struct TemporalPluginTests {
    /// Compiles only because `name` is declared once, on `TemporalPlugin`.
    ///
    /// Two defaulted `name`s would make the conformance ambiguous.
    private struct BothSidesPlugin: ClientPlugin, WorkerPlugin {}

    private struct NamedBothSidesPlugin: ClientPlugin, WorkerPlugin {
        let name = "my-org.named"
    }

    private struct VersionedPlugin: ClientPlugin, WorkerPlugin {
        let version = "1.2.0"
    }

    @Test
    func typeConformingToBothProtocolsInheritsOneDefaultName() {
        #expect(BothSidesPlugin().name == "BothSidesPlugin")
    }

    @Test
    func explicitNameWinsOverTheDefault() {
        #expect(NamedBothSidesPlugin().name == "my-org.named")
    }

    @Test
    func defaultNameIsReadableThroughEitherExistential() {
        let plugin = BothSidesPlugin()
        let asClient: any ClientPlugin = plugin
        let asWorker: any WorkerPlugin = plugin
        #expect(asClient.name == "BothSidesPlugin")
        #expect(asWorker.name == "BothSidesPlugin")
    }

    @Test
    func versionDefaultsToEmpty() {
        #expect(BothSidesPlugin().version == "")
    }

    @Test
    func versionIsReadableThroughEitherExistential() {
        let plugin = VersionedPlugin()
        let asClient: any ClientPlugin = plugin
        let asWorker: any WorkerPlugin = plugin
        #expect(asClient.version == "1.2.0")
        #expect(asWorker.version == "1.2.0")
    }

    @Test
    func simplePluginSatisfiesBothProtocols() {
        let plugin = SimplePlugin(name: "my-org.simple", version: "1.2.0")
        let asClient: any ClientPlugin = plugin
        let asWorker: any WorkerPlugin = plugin
        #expect(asClient.name == "my-org.simple")
        #expect(asWorker.name == "my-org.simple")
        #expect(asClient.version == "1.2.0")
        #expect(asWorker.version == "1.2.0")
    }
}
