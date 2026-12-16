---
description: Read a stored list of apps per profile and platform, and download its CSV and ad platform files
argument-hint: --profile low|medium|high --platform android|ios [--project NAME --csv --format dv360|google-ads|meta|ttd|xandr]
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt:*), Read
---

Run `${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt list $ARGUMENTS` and relay the result. Without `--csv` or `--format` the command prints the list id, the version, the row count and the rows per state and writes no file. With `--csv` or `--format` and a project, the files are under ./citt-exports/<project>/lists/. On exit 12 run the printed re-run command.

See the citt skill for every option, the columns and the exit codes. Needs lists enabled for the account. Never read or print the token.
