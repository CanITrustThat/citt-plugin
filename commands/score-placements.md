---
description: Score a placement report (CSV) of an ad platform against a stored list of apps
argument-hint: FILE --profile low|medium|high [--platform android|ios] [--list-version N] [--out DIR]
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt:*), Read
---

Run `${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt score-placements $ARGUMENTS` and relay the printed summary. The command writes `scored.csv` and `summary.json` into the folder it prints; an existing file is kept unless `--force` is given. A file above 2 MiB is split into files with the header line, and each file is scored by its own run.

See the citt skill for every option, the states and the exit codes. Needs lists enabled for the account. Never read or print the token.
