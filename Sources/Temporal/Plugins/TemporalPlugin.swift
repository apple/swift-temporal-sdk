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

/// The requirements shared by ``ClientPlugin`` and ``WorkerPlugin``.
///
/// Conform to ``ClientPlugin`` or ``WorkerPlugin`` rather than to this protocol directly. A type
/// that conforms to both gets a single ``name`` and ``version``, declared here.
public protocol TemporalPlugin: Sendable {
    /// A human-readable name for this plugin, used in diagnostics and worker heartbeats.
    ///
    /// Defaults to the conforming type's name. Provide your own to keep log output stable if the
    /// type is renamed, or to include your organization, as in `"my-org.observability"`.
    var name: String { get }

    /// The plugin's version, or an empty string if it has none.
    var version: String { get }
}

extension TemporalPlugin {
    public var name: String {
        String(describing: Self.self)
    }

    public var version: String {
        ""
    }
}
