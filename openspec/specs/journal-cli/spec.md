# journal-cli Specification

## Purpose

Defines the CLI as the sole entry-number allocator and atomic appender, and the indexed retrieval verbs (`head`, `show <n>`, `trail`, `outcome`) that return only the requested journal slice via inline markers.

## Requirements

### Requirement: CLI is the sole entry-number allocator

The CLI SHALL be the only component that appends entries and assigns entry numbers. Appending and number allocation SHALL be a single atomic operation per journal, so that numbering is serialized and never collides, even if invoked repeatedly.

#### Scenario: An entry is appended
- **WHEN** an agent appends a body via the CLI
- **THEN** the CLI assigns the next sequential number, writes the entry with its markers and backlink, and reports the assigned number

#### Scenario: Append to a closed journal is refused
- **WHEN** an append is attempted on a closed (terminal) journal
- **THEN** the CLI refuses the append and reports that the journal is closed

### Requirement: Indexed retrieval of journal slices

The CLI SHALL serve retrieval verbs that return only the requested slice, located via the journal's inline markers rather than by reading the whole file: the live handoff (`head`), a single entry by number (`show <n>`), the full trail of a task (`trail`), and the outcome block of a closed journal (`outcome`).

#### Scenario: The live handoff is requested
- **WHEN** `head` is requested for a journal
- **THEN** the CLI returns the latest unfulfilled handoff entry, or the terminal entry if the journal is closed

#### Scenario: The outcome is requested
- **WHEN** `outcome` is requested for a closed journal
- **THEN** the CLI returns the terminal entry's status and summary only

#### Scenario: A growing journal stays cheap to read
- **WHEN** a slice is requested from a journal with many entries
- **THEN** the cost of returning it is bounded by the size of the requested slice and its markers, not the full journal
