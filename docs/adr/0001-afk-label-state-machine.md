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
