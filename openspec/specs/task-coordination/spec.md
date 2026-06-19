# task-coordination Specification

## Purpose

Defines how tasks coordinate across journals: fan-out via spawned child journals, join via `blocked-on`, supervision over child terminal outcomes, retry by read-only reference, and failure propagation up the supervision tree.

## Requirements

### Requirement: Fan-out via spawned journals

Parallel work SHALL be expressed by a parent agent spawning multiple child journals, each an independent single-writer journal proceeding on its own clock. There SHALL be no branching within a single journal.

#### Scenario: A parent fans out
- **WHEN** a parent agent needs three sub-tasks done in parallel
- **THEN** it records three spawn directives and the orchestrator creates three independent child journals

### Requirement: Join via blocked-on

A parent SHALL regroup after fan-out by appending a handoff to its own journal that declares `blocked-on` the relevant child journals. The parent SHALL NOT be notified by children; instead the orchestrator observes the children's closure and makes the parent runnable. Children SHALL only ever append to their own journals.

#### Scenario: A parent rejoins after children finish
- **WHEN** a parent's next handoff is blocked-on its children and all those children have closed
- **THEN** the orchestrator runs the parent's next step

### Requirement: Supervision over terminal outcomes

A parent that is blocked on a child SHALL handle every terminal outcome of that child — `done-ok`, `done-failed`, and `done-abandoned`. The parent reads each child's outcome block and decides how to proceed: consume the result, retry, compensate, proceed with the children that succeeded, or escalate.

#### Scenario: A child succeeds
- **WHEN** a blocked parent observes a child closed `done-ok`
- **THEN** the parent reads that child's outcome summary and incorporates the result

#### Scenario: A child fails or is abandoned
- **WHEN** a blocked parent observes a child closed `done-failed` or `done-abandoned`
- **THEN** the parent chooses a recovery strategy rather than silently proceeding

### Requirement: Retry by reference

When a parent retries a failed or abandoned child, it SHALL spawn a fresh child journal whose brief references the prior closed journal read-only, so the new attempt can learn from the previous one without resuming or mutating it. The prior journal SHALL remain frozen.

#### Scenario: A failed child is retried
- **WHEN** a parent retries after a child closed `done-failed`
- **THEN** a new child journal is spawned whose brief points to the prior journal as a read-only reference, and the prior journal is unchanged

### Requirement: Failure propagation up the supervision tree

When a parent cannot handle a child's failure, it SHALL close its own journal with `done-failed`, propagating the failure to its own parent, until an ancestor handles it. A retry chain SHALL be bounded so that failures escalate rather than respawn indefinitely.

#### Scenario: An unhandled failure escalates
- **WHEN** a parent cannot recover from a child's failure
- **THEN** the parent closes its journal `done-failed`, and its own parent then handles the outcome

#### Scenario: A retry budget is exhausted
- **WHEN** the bounded number of retry attempts for a sub-task is reached
- **THEN** the parent escalates instead of spawning a further retry
