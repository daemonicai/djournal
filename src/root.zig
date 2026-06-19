// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! djournal — append-only journals as the coordination medium for AI agents
//! that never run at the same time.
//!
//! This is the library root. It re-exports the journal format core and the
//! orchestrator so both the CLI (`src/main.zig`) and tests can consume them.

const std = @import("std");

/// Journal format core: the entry model, marker serialization, lifecycle.
pub const journal = @import("journal.zig");

/// File-backed journal store: append-only files + marker-indexed retrieval.
pub const store = @import("store.zig");

/// The stateless fleet scheduler: scan, route, evaluate, abandon.
pub const orchestrator = @import("orchestrator.zig");

/// Cross-journal coordination conventions: fan-out, join, supervision, retry.
pub const coordination = @import("coordination.zig");

/// Library version, mirrors build.zig.zon.
pub const version = "0.1.0";

test {
    // Pull in the tests of re-exported modules so `zig build test` runs them.
    std.testing.refAllDecls(@This());
    _ = journal;
    _ = store;
    _ = orchestrator;
    _ = coordination;
    _ = @import("e2e.zig"); // §7 end-to-end validation
}
