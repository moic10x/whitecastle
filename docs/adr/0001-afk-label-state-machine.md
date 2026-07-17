# AFK label state machine as the loop's state and idempotency mechanism

The loop needs a way to know, at each stateless tick, what work exists and what
stage it is in — and to be safe to re-run. We decided that GitHub `AFK:*` labels
(`AFK:implement` → `AFK:review` → `AFK:blocked`, plus "no AFK label + open PR =
awaiting human merge") ARE the state machine and the idempotency token, replacing
the predecessor's `RALPH-REVIEW:` marker commits and PR-scan discovery.

## Considered options

- **Marker commits (Sandcastle's `RALPH-REVIEW:`).** State lives in git history;
  discovery means scanning commits/PRs. Invisible to `gh` label queries, fragile
  under rebase/force-push, and pollutes history with bookkeeping commits.
- **PR-scan discovery.** Infer state by scanning open PRs and their contents each
  tick. Expensive, ambiguous, and hard to make idempotent.
- **AFK labels (chosen).** State is a first-class, queryable GitHub object.

## Why labels

- **Queryable and cheap.** `gh issue list --label AFK:implement` is the entire
  queue read — the oldest match is the next unit of work.
- **Idempotent by construction.** A tick's first act is a relabel; a crashed or
  double-fired tick re-reads the same label and converges rather than
  double-acting. This is what lets one clock trigger fire both phases in parallel
  safely.
- **Human-editable and visible.** The operator drives and overrides the loop by
  editing labels in the GitHub UI; teammates can see exactly what the loop is
  doing without reading commit trailers.
- **History stays clean.** No bookkeeping commits; labels survive force-push.

## Consequences

The loop can only act on issues an operator (or a prior tick) has labeled — an
unlabeled issue is invisible, which is the intended safety property. Bounce-back
and the two-strike `AFK:blocked` rule are expressed purely as relabels plus
comments, so the whole lifecycle is reconstructable from GitHub state alone.

## Amendment: a greppable marker makes the two-strike rule countable

The two-strike rule needs the review tick to count how many times an issue has
already been bounced back. Labels alone cannot carry that count — the state
machine only records *where* an issue is, not *how many round-trips* it took to
get there — so the count has to be recovered from issue comments. Counting "the
explanatory comments left by earlier review ticks" was not reliably executable:
the same issue also carries the implement phase's mandated PR-number comment and
any number of human comments, and nothing distinguished a bounce-back from those.
A tick could over- or under-count and either block too early or ping-pong
forever.

We fix this with a fixed, machine-recognizable prefix on every bounce-back
comment: `<LABEL_PREFIX>-BOUNCE:` (e.g. `AFK-BOUNCE:`). It is derived from the
same configured `LABEL_PREFIX` that names the labels, keeping all GitHub-visible
naming unified. The review prompt writes it as the first characters of every
bounce-back comment and defines "count the prior bounce-backs" as counting issue
comments whose body begins with that exact prefix. Two or more prior markers
sends the issue to `AFK:blocked` instead of bouncing again.

Only genuine bounce-backs (relabel to `implement`) carry the marker. The
implement phase's PR-number comment is explicitly told never to use it, the
terminal `AFK:blocked` hand-off comment omits it, and human comments never match
— so the marker count equals the number of real round-trips and nothing else.

Considered alternatives: a hidden HTML comment token (invisible in the UI, but
harder for an operator to eyeball and no cheaper to query) and a dedicated
per-bounce label like `AFK:bounced-once`/`AFK:bounced-twice` (pollutes the label
namespace and multiplies the state machine's states). A plain-text prefix is the
lightest thing that is both human-visible and exactly greppable.

## Amendment: the same marker guard, mirrored onto the implement phase

The two-strike rule fixed review's ping-pong, but implement has the matching
failure mode from the other direction. An implement tick that ends `BLOCKED`
already relabels its issue away from `${LABEL_PREFIX}:implement` (so a single
trigger cannot immediately re-pick and re-block it), but nothing stopped the
same issue being relabeled back to `${LABEL_PREFIX}:implement` — an operator
believing the underlying blocker was fixed — and blocking again on the next
attempt, and the one after that, indefinitely. Each attempt is a full tick: a
clone, a sandbox, an agent invocation, burning tokens on the same stuck issue
every trigger while starving the rest of the queue (issue #34).

We mirror the review phase's fix exactly, with its own marker so the two
counts never collide: `${LABEL_PREFIX}-STUCK:` as the first characters of
every implement-phase blocker comment (a dependency block, missing context, or
an unrecoverable test failure). Before doing any implementation work on the
selected issue, the tick counts prior comments beginning with that marker —
never the implement phase's own PR-number comment, a review phase
`${LABEL_PREFIX}-BOUNCE:` comment, or a human comment. Two or more prior
markers means this attempt would be the third: the tick relabels straight to
`${LABEL_PREFIX}:blocked` with an unmarked terminal comment and ends
`LOOP_STATUS: BLOCKED`, without touching source, branching, or attempting the
work at all.

The two markers stay distinct (`-BOUNCE:` vs. `-STUCK:`) rather than sharing
one prefix because they count different things — round-trips between the two
phases vs. repeated blocked attempts within one phase — and conflating them
would let one phase's history under- or over-count the other's.
