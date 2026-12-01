---
description: Add apps, Android build files or a CSV to a research project and queue scans
argument-hint: --project NAME (--csv FILE | --apps A,B | PACKAGE|FILE.apk...) [--deep]
allowed-tools: Bash(${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt:*), Read
---

Run `${CLAUDE_PLUGIN_ROOT}/skills/citt/scripts/citt submit $ARGUMENTS`. An argument that is an Android build file (`.apk`, `.xapk`, `.apks`, `.apkm`) is uploaded and added to the project under the package id of the file; relay its line `<file>: <package id> <version>` and, when printed, the line that the file replaced the Google Play build of the app in the project, and on exit 12 run the printed `re-run:` command. Relay the counts and the rows not found, then offer `citt status --project NAME --wait`.

See the citt skill for every option and the exit codes. Never read or print the token.
