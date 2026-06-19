# orchestration Specification

## Purpose

Defines the orchestrator as a stateless scan-and-route loop: it holds no coordination state, evaluates runnability against `blocked-on` dependencies, creates journals from spawn directives, and abandons silent journals.

## Requirements

### Requirement: Stateless scan and route

The orchestrator SHALL hold no coordination state of its own; all coordination state SHALL live in the journals. On each tick it SHALL scan the set of journals and, for every runnable journal, spin up the agent its live handoff is addressed to and prompt that agent with the handoff entry.

#### Scenario: A live handoff is routed
- **WHEN** the orchestrator finds an open journal whose live handoff is addressed to an agent and whose dependencies are satisfied
- **THEN** it spins up that agent and prompts it with the handoff entry

#### Scenario: A note does not trigger routing
- **WHEN** the latest entry in a journal is a note rather than a handoff
- **THEN** the orchestrator does not route on it; it routes only on the latest unfulfilled handoff

### Requirement: Runnability evaluation with blocked-on dependencies

The orchestrator SHALL treat a journal as runnable only when its live handoff is addressed to an agent AND every `blocked-on` dependency declared by that entry refers to a closed journal. It SHALL evaluate dependencies by reading the dependency journals' outcomes, never by writing to them.

#### Scenario: A blocked journal waits
- **WHEN** a journal's live handoff declares `blocked-on` a journal that is still open
- **THEN** the orchestrator does not run it

#### Scenario: A blocked journal becomes runnable
- **WHEN** every journal listed in a `blocked-on` is closed
- **THEN** the orchestrator marks the waiting journal runnable and routes its handoff

### Requirement: Journal creation from spawn directives

The orchestrator SHALL be the sole creator of journals. When an agent records a spawn directive in its own journal, the orchestrator SHALL create the corresponding child journal with the directive's brief as its task-start entry, so that agents never write into a journal other than their own.

#### Scenario: A child journal is spawned
- **WHEN** an agent records a spawn directive in its journal
- **THEN** the orchestrator creates a new child journal whose task-start entry carries the directive's brief

### Requirement: Abandonment of silent journals

When a journal that has been routed to an agent makes no progress past a liveness threshold and the agent is no longer alive, the orchestrator SHALL declare the journal abandoned by writing a single `done-abandoned` terminal into it. Liveness SHALL be judged from the timestamp of the journal's latest entry. The orchestrator SHALL evaluate "now" for this comparison using the **same clock source that stamps entry timestamps**, so that the elapsed-time comparison is always between two readings of one clock and never drifts between sources. That clock SHALL be injectable, so liveness and abandonment are deterministic under test; in production it is the real wall clock. This is the only write the orchestrator is permitted to make into a journal it does not own.

#### Scenario: A silent journal is abandoned
- **WHEN** a routed journal's latest entry is older than the liveness threshold and its agent is no longer running
- **THEN** the orchestrator appends a single `done-abandoned` terminal, closing the journal

#### Scenario: A progressing journal is not abandoned
- **WHEN** a routed journal continues to receive notes within the liveness threshold
- **THEN** the orchestrator does not abandon it

#### Scenario: Liveness uses one clock source
- **WHEN** the orchestrator compares a journal's latest-entry timestamp against the current time to decide abandonment
- **THEN** both the entry timestamp and the current time derive from the same clock, and that clock is the injectable source (the real wall clock in production), so the decision is deterministic for a given clock reading
