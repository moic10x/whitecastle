# Tick-time-rendered, harness-agnostic prompt templates

Phase prompts live as plain, harness-agnostic markdown in
`.whitecastle/prompts/<phase>.md` with `${VAR}` config references. `loop.sh`
sources the target repo's `config`, renders each template fresh at every tick via
whitelist-restricted `envsubst`, and passes the resulting text to whichever agent
CLI the phase is configured to use (`claude`/`codex`). Prompts are never installed
into `.claude/commands/` and there is no `.gitignore` exception; the agent gathers
its own context in-sandbox by running the commands the prompt names.

## Considered options

- **`.claude/commands/` + dynamic context.** Install prompts as Claude slash
  commands using Claude-only dynamic-context features. Ties the loop to one
  harness (codex can't run them), needs a `.gitignore` exception, and couples
  prompt content to a specific CLI's command format.
- **Setup-time substitution.** Render prompts once during `setup.sh`, committing
  or installing the substituted result. Config changes then require a re-install,
  and the committed prompt drifts from the template.
- **Tick-time render of harness-agnostic templates (chosen).**

## Why tick-time rendering

- **Harness-agnostic.** Templates are ordinary markdown passed as text, so the
  same prompt works under any agent CLI. `IMPLEMENT_AGENT`/`REVIEW_AGENT` can
  differ (e.g. claude implements, codex reviews) with one set of templates.
- **Config changes take effect next tick.** No re-install, no re-render step to
  forget — editing `config` is enough.
- **No Claude-only coupling and no `.gitignore` games.** The payload stays a
  plain directory of files that any repo can commit and audit.

## Consequences

Rendering must use a variable **whitelist** (`envsubst '${LABEL_PREFIX} ...'`),
not bare `envsubst`, so literal `$VAR` prose inside the prompt (e.g. shell
examples like `--body "$BODY"`) survives untouched. `envsubst` (from gettext)
therefore becomes a setup prerequisite. Rendering correctness — no leftover
`${...}` and preserved literal examples — is a testable property of the engine.
