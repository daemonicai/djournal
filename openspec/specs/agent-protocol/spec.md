# agent-protocol Specification

## Purpose

Defines the agent-facing coordination protocol: how a worker agent and a scheduling harness drive djournal through the `djournal` CLI and the body conventions, so the runtime is a basic agent in a harness rather than bespoke engine code. Captured concretely in the harness-agnostic guide `docs/agent-protocol.md`.

## Requirements

### Requirement: Harness-agnostic protocol guide

The project SHALL provide a harness-agnostic protocol guide that documents how an agent and a harness drive djournal, expressed in terms of `djournal` commands and the body conventions. It SHALL reference the on-disk reference (`docs/format.md`) and the capability specs as canonical for format and behavior rather than redefining them, and SHALL include concrete example command sequences and at least one worked end-to-end flow. It SHALL NOT prescribe a specific agent framework or harness implementation.

#### Scenario: An author drives the system from the guide alone
- **WHEN** an agent author or a harness author reads the guide
- **THEN** they can implement their half (the worker agent, or the scan/route loop) using only the documented `djournal` commands and conventions, without reading the source

#### Scenario: Conventions are referenced, not duplicated
- **WHEN** the guide describes a body convention (`spawn:`, `blocked-on:`, `retry-of:`, `attempt:`, addressee sigils)
- **THEN** it points to the canonical definition and shows an example, so there is a single source of truth for each convention

### Requirement: Worker-agent protocol

A worker agent spun up for a journal SHALL read that journal's live handoff as its prompt, MAY read the journal's trail or specific entries to recover context, SHALL record progress as notes, and SHALL conclude its turn with exactly one closing action: a handoff, a fan-out, a join, a retry, or a terminal. A worker SHALL append only to the journal it currently holds the baton for, and never to another agent's journal.

#### Scenario: A worker reads its handoff and works
- **WHEN** a worker is spun up for journal `<id>`
- **THEN** it obtains its instructions from `djournal head <id>` and performs the step that handoff asks for

#### Scenario: A resumed worker recovers from the trail
- **WHEN** a worker resumes a journal that already has progress notes from a prior, interrupted run
- **THEN** it reads `djournal trail <id>` (or `show <n>`) to see what was already done before continuing, avoiding redundant work

#### Scenario: A worker concludes with exactly one closing action
- **WHEN** a worker finishes its step
- **THEN** it appends exactly one of: a handoff (`--to <role>`), a fan-out (spawn directives plus a `blocked-on` handoff), a retry, or a terminal (`--done-ok` / `--done-failed`)

#### Scenario: A worker respects single-writer
- **WHEN** a worker needs information held in another task's journal
- **THEN** it reads that journal but appends its conclusions only to its own journal

### Requirement: Orchestrator/harness loop protocol

The guide SHALL document a scheduling loop that, each tick, scans the journal set, reads each open journal's live handoff, evaluates `blocked-on` runnability by reading dependency outcomes (dependencies must be closed and descendants), creates child journals from spawn directives as the sole creator, routes a runnable live handoff by spinning up the addressed agent with the handoff as its prompt, and abandons a silent-and-dead routed journal with a single `done-abandoned`. The loop's implementation (script, scheduler, or orchestrator-agent) SHALL be left to the harness author.

#### Scenario: The loop routes a runnable journal
- **WHEN** the loop finds an open journal whose live handoff is addressed to an agent and whose `blocked-on` dependencies are all closed
- **THEN** it spins up that agent with the handoff entry as the prompt

#### Scenario: The loop abandons a silent, dead journal
- **WHEN** a routed journal has made no progress past the liveness threshold and its agent is no longer alive
- **THEN** the loop records a single `done-abandoned` terminal, the one write it makes into a journal it does not own

### Requirement: Triage entry point

The guide SHALL document triage as the entry point that turns an inbound request into the first journal of a new root task, via `djournal triage --to <role> <request>`, after which the ordinary loop drives the work.

#### Scenario: A request becomes a root journal
- **WHEN** an inbound request arrives
- **THEN** triage opens a new root journal whose task-start entry hands the request off to the first agent, and the normal scan/route loop proceeds from there
