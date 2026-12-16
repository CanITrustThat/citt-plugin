---
description: Start a network capture run of an Android or iOS app on a lab device
argument-hint: APP --project NAME|ID --duration 3h --state CA [--language TAG] [--location LAT,LNG] [--location-always] [--mock-wifi] [--mock-wifi-private] [--mock-cell] [--grant-permissions] [--set-pref FILE.xml:KEY=TYPE:VALUE]... [--credential NAME]... [--credential-instruction TEXT] [--phone NAME|ID] [--wait]
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt:*), Read
---

Run `${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt capture-start $ARGUMENTS` and relay the run line and the Next: commands.

APP may be a Google Play link with a `referrer` parameter (https, `market://` or `intent://` form); pass it in quotes. Each session of such a run installs the app from the Play Store with that install referrer in place of the scanned build; it runs on Android lab phones, without `--web-url` and `--no-play-fallback`.

`--set-pref FILE.xml:KEY=TYPE:VALUE` (repeatable, at most 20 entries in 5 files) writes VALUE under KEY into the app's SharedPreferences file FILE.xml (in the app's shared_prefs folder) before the app starts in each session, on Android lab phones; TYPE is bool, int, long, float or string, and `{package}` in FILE is the app's package id. Pass each option's value in quotes. Name the file and the key the app reads (find them with `citt code-search`); each session's result is in `run.json` under `sessions[].persona.set_prefs` and on its `capture-watch` line.

`--credential NAME` (repeatable) lets the session type a credential the user saved with `citt credentials add NAME`, to sign in to the user's own account in the app; `--credential-instruction TEXT` says how, with the names in it, such as "sign in with NETFLIX_USER and NETFLIX_PASSWORD". The run needs `--goal`. Never write a value in the instruction, the goal or any argument; when a name is not saved, the command exits 7 with the saved names.

See the citt skill for every option and the exit codes. Never read or print the token.
