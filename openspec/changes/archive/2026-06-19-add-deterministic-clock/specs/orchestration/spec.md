## MODIFIED Requirements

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
