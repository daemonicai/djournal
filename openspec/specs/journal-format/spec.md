# journal-format Specification

## Purpose

Defines the journal as an append-only, single-writer file format: one journal per task, sequentially numbered entries, entry kinds distinguished by addressee, task-start backlinks, inline markers/index, lifecycle and immutability on close, and the outcome block as a journal's public return value.

## Requirements

### Requirement: One journal per task

The system SHALL represent each task as exactly one append-only journal file. A journal SHALL only ever grow; existing entries MUST NOT be edited or deleted. Parallel work SHALL be expressed as multiple journals, never as multiple writers within one journal.

#### Scenario: A task is created
- **WHEN** a new task enters the system
- **THEN** exactly one journal file is created for it, with a unique task identifier

#### Scenario: An existing entry is never mutated
- **WHEN** any agent or tool acts on a journal
- **THEN** it may only append new entries, and existing numbered entries remain byte-for-byte unchanged

### Requirement: Sequential entry numbering

Every entry in a journal SHALL carry a sequential number, unique and monotonically increasing within that journal, starting at the task-start entry. Numbers SHALL be assigned by the CLI, never chosen by an agent, so that allocation is serialized and collision-free.

#### Scenario: Entries are numbered in order
- **WHEN** entries are appended to a journal
- **THEN** each receives the next integer after the current highest entry number in that journal

### Requirement: Entry kinds over one primitive

An entry SHALL be a single primitive distinguished only by its addressee: a **note** (addressed to no agent — history and progress), a **handoff** (addressed to another agent — routes the baton), or a **terminal** (addressed to a `done-ok` / `done-failed` / `done-abandoned` sentinel — closes the journal). Every entry MUST carry its number, addressee, a backlink to the task start, and a body.

#### Scenario: A note is appended
- **WHEN** an agent records progress without handing off
- **THEN** the entry is addressed to no agent and does not change which agent the orchestrator will route to next

#### Scenario: A handoff is appended
- **WHEN** an agent finishes its step and passes the baton
- **THEN** the entry is addressed to the next agent and becomes the journal's live handoff

#### Scenario: A terminal is appended
- **WHEN** an agent completes or fails the task
- **THEN** the entry is addressed to a `done-ok` or `done-failed` sentinel and the journal is considered closed

### Requirement: Task-start backlinks

Every entry SHALL carry a backlink to the journal's task-start entry, so that a task's full trail is reconstructable regardless of how entries are interleaved over time, and so a resumed agent can walk its own breadcrumbs back to the start.

#### Scenario: A trail is reconstructed
- **WHEN** the trail for a task is requested
- **THEN** every entry backlinked to that task start is returned in entry order

### Requirement: Single-writer invariant

Every journal SHALL be public-read and private-append: any agent MAY read any journal, but only the current baton-holder MAY append, and only to its own journal. No agent SHALL ever write into another agent's journal. The sole exception is the orchestrator, which MAY write exactly one `done-abandoned` terminal into a journal it does not own.

#### Scenario: An agent coordinates with another task
- **WHEN** an agent needs information produced by another task
- **THEN** it reads that other journal but appends any conclusions only to its own journal

#### Scenario: A cross-journal write is rejected
- **WHEN** an agent attempts to append to a journal that is not its own
- **THEN** the append is refused (except the orchestrator's single `done-abandoned` terminal)

### Requirement: Inline markers and index

A journal SHALL embed inline markers that let a tool retrieve the exact lines of any entry, the trail of a task, the live handoff, or the outcome block without scanning or fully parsing the file. The markers SHALL be the single source of truth for the index; no separate sidecar index that could drift from the file SHALL be required.

#### Scenario: A single entry is retrieved by number
- **WHEN** entry N is requested
- **THEN** exactly the lines of entry N are returned, located via its markers

### Requirement: Journal lifecycle and immutability on close

A journal SHALL move through the states `open → closed`, where closure occurs when a terminal entry (`done-ok`, `done-failed`, or `done-abandoned`) is appended. A closed journal SHALL be frozen and immutable, and MAY be referenced read-only by successor journals.

#### Scenario: A journal closes
- **WHEN** a terminal entry is appended to an open journal
- **THEN** the journal becomes closed and no further entries may be appended to it

#### Scenario: A closed journal is referenced
- **WHEN** a successor task needs the prior attempt's record
- **THEN** it reads the closed journal, which remains unchanged

### Requirement: Outcome block as public return value

The final terminal entry of a closed journal SHALL serve as its public return value: it MUST carry the terminal status (`done-ok` / `done-failed` / `done-abandoned`) for the orchestrator and a summary of the outcome for consuming agents. This block SHALL be directly retrievable without reading the journal's internal trail.

#### Scenario: An outcome is consumed
- **WHEN** a waiting agent reads a completed journal's outcome
- **THEN** it receives the terminal status and the outcome summary without needing to read the internal notes
