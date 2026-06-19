## 1. Author the protocol guide

- [x] 1.1 Create `docs/agent-protocol.md` with a short model recap that links to `docs/format.md` (no format redefinition)
- [x] 1.2 Write the **worker-agent** section: read `head`, recover via `trail`/`show`, `--note` progress, and the one-closing-action rule (handoff / fan-out / join / retry / terminal); state the single-writer rule
- [x] 1.3 Write the **orchestrator/harness loop** section: scan → head → `blocked-on` runnability via `outcome` (closed-descendant rule) → create from `spawn:` → route → abandon (`done-abandoned`); note the loop implementation is the harness author's choice
- [x] 1.4 Write the **triage** section: `djournal triage --to <role> <request>` as the entry point
- [x] 1.5 Add a **conventions** quick-reference that points to canonical definitions and shows one example each (`@role`/`!done-*`/`-`, `spawn:`, `blocked-on:`, `retry-of:`, `attempt:`)
- [x] 1.6 Add a worked **end-to-end example** (triage → handoff → fan-out → join → terminal) as a runnable `djournal` command sequence

## 2. Verify

- [x] 2.1 Run the guide's example command sequences against the built `djournal` binary and confirm the journals/outcomes match what the guide claims
- [x] 2.2 Cross-check every documented command and convention against `docs/format.md` and the CLI usage; fix any drift
