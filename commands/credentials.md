---
description: Save, list, replace or delete the sign-in values a capture session may type; a value is never shown
argument-hint: add NAME [--description TEXT] [--from-env VAR] | list | replace NAME [--from-env VAR] | delete NAME
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt:*), Read
---

Run `${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt credentials $ARGUMENTS`.

A credential is one name and one value; a user name and a password are two credentials, such as NETFLIX_USER and NETFLIX_PASSWORD. Never ask the user for a value, never read one, and never pass one as an argument. `add` and `replace` take the value at a hidden prompt, so ask the user to run the command in their own terminal (`citt credentials add NAME`); when the user says the value is in an environment variable, run the command with `--from-env VAR` and the variable's name. `list` prints names, descriptions and times, and no value. A run uses saved credentials with `citt capture-start ... --goal TEXT --credential NETFLIX_USER --credential NETFLIX_PASSWORD --credential-instruction "sign in with NETFLIX_USER and NETFLIX_PASSWORD"`.

See the citt skill for every option and the exit codes. Never read or print the token.
