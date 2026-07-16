---
name: kickoff
description: Kick off a multi-agent workstream to tackle GH issues
disable-model-invocation: true
---

Pull GH Issues $ARGUMENTS[which gh issues] for the remote repo tied to working repo. Then coordinate a dynamic workflow with the following cascading phases:

1. Sonnet agents in independent branches using /implement to work through each issue 
2. Opus agents reviewing the recently implemented code in each branch using /code-review

Once you receive the code reviews, delegate a subsequent team of subagents to resolve the findings you believe should be fixed. Lastly, create a PR to close out all the issues.
