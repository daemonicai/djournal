# djournal on-disk format

This document is the source of truth for the journal file format (task 1.2) and
the journal directory layout and task-id scheme (task 1.3). It is referenced by
the `journal-format` and `journal-cli` specs.

## Design constraints

- **Append-only.** A journal file only ever grows; bytes already written are
  never edited or deleted.
- **Single writer.** Only the CLI writes, and only to the baton-holder's own
  journal (plus the orchestrator's one privileged `done-abandoned`).
- **No sidecar index.** The index *is* inline in the file, so it can never
  drift from the content.
- **Slice-bounded reads.** Locating the live handoff, the outcome, or a recent
  entry must cost on the order of the slice size, not the whole file.

## Journal file

A journal is a UTF-8 text file named `<task-id>.djl`. It is a sequence of
**entries**. Each entry is framed by a begin marker line and an end marker
line, with the raw body bytes in between:

```
>>> djx 1 N=<n> AT=<off> PREV=<off|-> START=<n> TO=<addr> TS=<ms> LEN=<bytes>
<body bytes, exactly LEN of them>
<<< djx N=<n> AT=<off>
```

The end marker echoes the entry number and the begin marker's offset (`AT`).
Because the CLI always appends the end marker last, the file's **final line**
is reliably the real end marker — never body text that happens to look like
one — so a reader locates the last entry by reading just that final line and
seeking to its `AT`, then hops the `PREV` chain backward from there. No
forward scan, and body content can never be mistaken for a frame boundary.

### Begin-marker fields

The begin marker is a single line. `>>> djx` is the tag; `1` is the
`marker_version`. The remaining `KEY=value` fields are space-separated:

| field   | meaning                                                                 |
| ------- | ---------------------------------------------------------------------- |
| `N`     | entry number — sequential, unique, monotonically increasing from 1     |
| `AT`    | absolute byte offset of this begin marker (this line's first byte)      |
| `PREV`  | `AT` of the previous entry's begin marker, or `-` for the task start    |
| `START` | entry number of the task-start entry (the backlink target; always `1`)  |
| `TO`    | the addressee, which determines the entry kind (see below)              |
| `TS`    | append timestamp, Unix milliseconds — drives liveness/abandonment       |
| `LEN`   | length of the body in bytes — lets a reader seek past the body exactly  |

`AT` and `PREV` form a backward chain: from the file's tail a reader can hop
marker-to-marker without parsing bodies. `LEN` lets a reader skip a body by
seeking, never scanning it.

### Addressee and entry kind

The entry kind is *derived from* `TO`, never stored separately (one primitive,
distinguished by addressee):

| `TO` value        | kind     | meaning                                          |
| ----------------- | -------- | ------------------------------------------------ |
| `-`               | note     | history / progress / heartbeat; routes to no one |
| `@<role>`         | handoff  | passes the baton to agent `<role>`               |
| `!done-ok`        | terminal | closes the journal, success                       |
| `!done-failed`    | terminal | closes the journal, failure                       |
| `!done-abandoned` | terminal | closes the journal, orchestrator-declared silence |

The `@` / `!` / `-` sigils make the kind classifiable from the marker alone.

### Body conventions

The body is opaque text to the format layer. Coordination patterns live here as
**conventions** the orchestrator parses (never as new orchestrator code):

- A handoff body MAY contain a `blocked-on:` line listing task ids the entry
  depends on, e.g. `blocked-on: t-0001.1 t-0001.2`.
- A note or handoff body MAY contain one or more `spawn:` directives, each
  naming a child role and brief, which the orchestrator turns into a child
  journal.
- A retry brief references the prior closed journal read-only, e.g.
  `retry-of: t-0001.1`.

These are defined in detail alongside the orchestration and task-coordination
work (§4, §5).

## Retrieval, by marker

Every read starts the same way: read the file's final line (the last end
marker), seek to its `AT` to read the last begin marker, then hop the `PREV`
chain backward as far as the slice requires.

- **head** — hop `PREV` from the last entry to the latest handoff (`TO=@…`). If
  the last entry is a terminal, return it instead. Bounded by the distance from
  the tail to the live handoff.
- **outcome** — the last entry, iff it is a terminal. Two short reads (final
  line + begin marker), independent of journal size.
- **show N** — hop the `PREV` chain from the tail until `N` is reached. Cheap
  for recent entries; cost is the number of entries from the tail to `N`.
- **trail** — walk the `PREV` chain from the tail to the task start, collecting
  every entry. For one-journal-per-task this is the whole journal by design.

## Lifecycle

A journal is `open` until a terminal entry (`!done-ok` / `!done-failed` /
`!done-abandoned`) is appended, after which it is `closed`: frozen, immutable,
and referenced read-only by successor journals. Closure is detected by the last
entry's `TO` being a `!`-sentinel — no separate state file.

## Directory layout and task-id scheme

The journal set lives in one directory (default `./journals`, overridable via
`$DJOURNAL_DIR`). It is flat — every journal is a file directly in that
directory:

```
journals/
  t-0001.djl          # a root task
  t-0001.1.djl        # first child of t-0001
  t-0001.2.djl        # second child of t-0001
  t-0001.1.1.djl      # grandchild
  t-0002.djl          # another root task
```

The **task id encodes the spawn tree positionally**:

- A root task (created by triage, §6) is `t-NNNN`, zero-padded, allocated as the
  next integer above the highest existing root.
- A child spawned by `<parent>` is `<parent>.<k>`, where `<k>` is the next
  child index for that parent.

Two properties fall out of this scheme:

1. **Descendant-ness is a string-prefix test** (`isDescendant` in
   `journal.zig`): `a` is an ancestor of `b` iff `b == a` or `b` starts with
   `a` followed by `.`. §5.6 uses this to keep `blocked-on` acyclic by
   constraining dependencies to descendants.
2. **The parent id is the id with its last `.segment` removed**
   (`parentId`), so failure can propagate up the supervision tree (§5.5)
   without any separate parent pointer.
