# djournal agent protocol

This is the harness-agnostic guide to *driving* djournal: how a worker agent and
a scheduling harness use the `djournal` CLI to coordinate. It is the source of
truth for the protocol. For the on-disk format and the exact marker/convention
syntax, see [`format.md`](./format.md) — this guide references those definitions
rather than restating them.

The runtime is not a workflow engine. It is **a basic agent running in a harness
with `djournal` as its only coordination tool**. All the intelligence lives in
the journals; the harness loop is mechanical, and each agent does one step and
hands the baton on.

## Model in one paragraph

A *task* is one append-only *journal* (`<task-id>.djl`). Each journal has, at any
moment, a single **baton-holder** — the agent its latest *handoff* is addressed
to — and only that agent may append, and only to that journal. An agent
coordinates by **reading** other journals and **writing** only its own. A journal
ends when someone appends a **terminal** (`done-ok` / `done-failed` /
`done-abandoned`), after which it is frozen. Parallelism is many journals, never
many writers in one. See [`format.md`](./format.md) for the entry/marker format
and the task-id scheme (`t-0001`, child `t-0001.1`, grandchild `t-0001.1.1`).

## The CLI you use

```
djournal triage --to <role> [request]     # open a new root journal (entry point)
djournal append <id> --as <role> <kind> [body]   # append; prints the entry number
djournal head <id>                         # the live handoff (or terminal, if closed)
djournal show <id> <n>                     # one entry by number
djournal trail <id>                        # the full trail, task-start → tail
djournal outcome <id>                      # a closed journal's terminal block
```

`append` kinds (exactly one): `--note` · `--to <role>` · `--done-ok` ·
`--done-failed` · `--done-abandoned`. The journal directory defaults to
`./journals` and is overridable with `$DJOURNAL_DIR`.

**Body input.** If a body is given on the command line it is used as-is;
otherwise the body is read from **stdin**, captured verbatim (including any
trailing newline). This makes `append` compose with pipes and here-documents —
handy for a note that is the output of a script:

```
# pipe a command's output as the note
./run-tests.sh | djournal append t-0001 --as ci --note

# here-document for a multi-line note
djournal append t-0001 --as planner --note <<'EOF'
spawn: @r1 gather sources
spawn: @r2 gather data
EOF
```

Read verbs (`head` / `show` / `trail` / `outcome`) likewise compose on the
output side: piping into a reader that closes early (`… | head -1`) exits
cleanly rather than erroring.

## Conventions quick-reference

These are body conventions — plain text inside an entry that the harness parses.
Canonical definitions are in [`format.md`](./format.md); one example each:

| convention        | where         | example                                  | meaning |
| ----------------- | ------------- | ---------------------------------------- | ------- |
| `@role` / `-` / `!done-*` | addressee | (the `--to` / `--note` / `--done-*` flag) | handoff / note / terminal |
| `spawn:`          | note or handoff body | `spawn: @researcher gather sources` | ask the harness to create a child journal |
| `blocked-on:`     | handoff body  | `blocked-on: t-0001.1 t-0001.2`          | don't run me until these journals close |
| `retry-of:`       | child brief   | `retry-of: t-0001.1`                     | this attempt references a prior, frozen one |
| `attempt:`        | child brief   | `attempt: 2`                             | which attempt this is (default 1) |

A `blocked-on` dependency MUST be a **descendant** of the journal declaring it
(by the dotted id scheme); the harness refuses non-descendant dependencies,
which keeps the dependency graph acyclic.

## The worker-agent protocol

When the harness spins you up, it tells you which journal you hold the baton for
(say `t-0001`) and gives you the handoff entry as your prompt. Your turn is:
**read your baton → optionally recover context → do one step → take exactly one
closing action.** You only ever append to *your* journal, and only while you hold
its baton.

### 1. Read your baton

```
djournal head t-0001
```

This returns the live handoff addressed to you — that is your instruction.

### 2. Recover context (resume after a crash)

If the journal already has progress notes from an earlier, interrupted run, read
them before redoing work:

```
djournal trail t-0001        # everything so far, in order
djournal show t-0001 4       # one specific entry
```

Write checkpoint notes (next step) liberally so a resumed you — or a reader —
can tell what was already done.

### 3. Record progress (optional, repeatable)

The body may be passed inline **or piped on stdin** — `djournal` reads regular
stdin whenever no inline body is given, so a note can be the literal output of a
command:

```
djournal append t-0001 --as planner --note "designed schema; starting codegen"
./run-tests.sh 2>&1 | djournal append t-0001 --as coder --note   # note = the test output
```

Notes are history and heartbeat. They do **not** change who holds the baton, so
the harness will not reroute on them.

### 4. Take exactly one closing action

End your turn with **one** of:

- **Hand off** — pass the baton to the next agent:
  ```
  djournal append t-0001 --as planner --to coder "implement the design in entry 2"
  ```
- **Fan out** — record one `spawn:` directive per child, then a handoff that
  blocks on them so you pause until they finish (see join):
  ```
  djournal append t-0001 --as planner --note "spawn: @r1 gather sources
  spawn: @r2 gather data"
  djournal append t-0001 --as planner --to planner "integrate
  blocked-on: t-0001.1 t-0001.2"
  ```
- **Join** — the `blocked-on:` handoff above *is* the join: the harness keeps you
  un-runnable until every listed journal is closed, then reroutes to you. When you
  run again, read each child's `outcome` and proceed (see supervision).
- **Retry** — if you are supervising a failed child, spawn a fresh child whose
  brief references the frozen one and bumps the attempt:
  ```
  djournal append t-0001 --as planner --note "spawn: @worker rebuild retry-of: t-0001.1 attempt: 2"
  ```
- **Terminate** — close the journal with its public return value (inline or via
  stdin — e.g. pipe a generated summary):
  ```
  djournal append t-0001 --as coder --done-ok "parser implemented; all tests pass"
  djournal append t-0001 --as coder --done-failed "blocked: upstream API removed"
  ./summarize.sh | djournal append t-0001 --as coder --done-ok   # summary from stdin
  ```

### Supervision and the retry budget

A parent that joined on children handles **all three** child outcomes. When it
runs again it reads each child:

```
djournal outcome t-0001.1      # done-ok / done-failed / done-abandoned + summary
```

- `done-ok` → consume the summary and proceed.
- `done-failed` / `done-abandoned` → decide: retry, compensate, proceed with the
  successes, or escalate.

The **retry budget is yours** (the parent's), per sub-task. Read the failed
child's `attempt:` (`djournal show t-0001.1 1`). If `attempt < budget`, spawn a
retry (attempt + 1). If the budget is exhausted, **escalate** by closing your own
journal `--done-failed`; your parent, blocked on you, then handles it.

### The single-writer rule

You MAY read any journal (`head` / `show` / `trail` / `outcome`) to coordinate.
You MUST append only to the journal you hold the baton for. To "tell" another
task something, you don't write into its journal — you write into *yours*, and
the harness routes from there. The only write anyone makes into a journal they
don't own is the harness's `done-abandoned` (below).

## The orchestrator / harness loop

The harness is a mechanical loop — a script, a scheduler, or a thin
"orchestrator agent"; the choice is yours. It holds **no** coordination state of
its own (all state is in the journals) and recomputes everything each tick. One
tick:

1. **Scan** — list the journals (every `*.djl` in the journal directory).
2. **Read each open journal's head** — `djournal head <id>`. If it returns a
   terminal, the journal is closed; skip it.
3. **Evaluate runnability** — if the live handoff body has `blocked-on: …`, the
   journal is runnable only when every listed dependency is closed. Check each
   with `djournal outcome <dep>` (non-empty ⇒ closed). A dependency that is not a
   descendant is illegal — refuse to route, don't deadlock silently.
4. **Create children** — for each `spawn: @role brief` directive in the journal's
   trail not yet created, create the child journal (the harness is the **sole
   creator**). Child ids are positional: the k-th spawn directive in a journal
   becomes `<id>.<k>`, so re-deriving them each tick and skipping existing ones
   is idempotent. Create one with:
   ```
   djournal append <id>.<k> --to <role> <brief>
   ```
   (appending to a fresh id creates it with that task-start handoff).
5. **Route** — for each runnable journal whose live handoff is addressed to a
   role you can spin up (your agent registry), start that agent and give it the
   handoff entry as its prompt.
6. **Abandon** — if a routed journal has made no progress past a liveness
   threshold (compare now against its latest entry's timestamp) **and** its agent
   is no longer alive, close it once:
   ```
   djournal append <id> --as <holder-role> --done-abandoned "no progress; agent gone"
   ```
   This is the only write the harness makes into a journal it doesn't own.

Repeat. The loop never needs to remember anything between ticks — the journals
are the program counter.

## Triage: the entry point

An inbound request becomes the first journal of a new root task:

```
djournal triage --to triager "build a CSV import feature"
# prints e.g. t-0003
```

This opens `t-0003` whose task-start entry is a handoff to `triager` carrying the
request. From there the ordinary loop routes it like any other journal — triage
is just journal creation with an auto-allocated root id.

## Worked example (runnable)

A single task that hands off down a chain and closes. Every line below is a real
command; run them in order against a built `djournal` (set `$DJOURNAL_DIR` to a
scratch dir first).

```
# entry point — triage opens a root journal addressed to the planner
djournal triage --to planner "write a haiku about append-only logs"   # → t-0001

# the harness routes t-0001 to the planner, who hands off to the poet
djournal append t-0001 --as planner --to poet "3 lines, 5-7-5, theme: durability"

# the harness routes to the poet, who finishes and closes the journal
djournal append t-0001 --as poet --done-ok "logs never forget / each line a kept promise / the past stays the past"

# anyone can now read the public return value
djournal outcome t-0001
djournal trail t-0001
```

For fan-out/join, the same shape scales out: the planner records two `spawn:`
notes and a `blocked-on` handoff, the harness creates `t-0001.1` / `t-0001.2`
and routes them, each child closes `--done-ok`, the harness reroutes the planner,
and the planner reads both `outcome`s and closes the parent. See the
task-coordination spec for the full semantics.
