#!/usr/bin/env bash
# lib/help.sh: the --help synopsis of every command (DESIGN-11 "Command reference").
# shellcheck shell=bash disable=SC2034

help_auth() {
  cat <<'EOF'
citt auth [--start | --wait | --status] [--file]

Checks the stored token with GET /usage; when there is none or it expired, runs the device
flow: prints a link to open in a browser, then waits for the approval (600 s at most).
  --start   print the link and return
  --wait    wait for the approval of the link printed by --start
  --status  report whether a token is stored and where it is read from, without a request
  --file    keep the token only in the 0600 file ~/.config/citt/device_token, not in the
            system keyring: for a host without a desktop session, whose keyring is locked
            (a capture-sync timer). Every command then reads that file before the keyring.
EOF
}

help_whoami() {
  cat <<'EOF'
citt whoami [--json]

The signed-in account: email, user type, analysis track and plan, then the research
entitlement and the number of projects you own (GET /me). --json adds that body as
"research".
EOF
}

help_logout() {
  cat <<'EOF'
citt logout

Removes the stored token (keyring item and file) and the record of a --file sign-in.
EOF
}

help_submit() {
  cat <<'EOF'
citt submit (--project NAME | --project-id N) (--csv FILE | --apps A[,B...] | PACKAGE|FILE...)
            [--deep] [--fresh] [--rescan] [--prompt TEXT | --prompt-file FILE] [--timeout SEC]
            [--idempotency-key KEY] [--json]
citt submit PACKAGE [--json]

Adds apps to the project (created when the name is new) and queues their scans.
Without a project, a Pay as you go account rule-scans one Android app into its project
"Free scans" (3 a day and 30 a month in the plan, then from the prepaid balance).
Packages are Android package ids, Google Play URLs, App Store URLs or numeric App Store ids
(the last two are iOS apps).
FILE is an Android build file on this computer (.apk, .xapk, .apks, .apkm; 500 MiB at most), for
an app that is not in a store: citt submit ./app.apk --project NAME. The file is uploaded, the
service reads its package id and version, and the app is added to the project under that
package id and scanned; findings, status, exports and the other commands then take the package
id. Files and packages can be mixed. The scan of a file counts as the scan of a store app.
One build per package id in a project: a later submit of a file of the same app replaces the
earlier build (2 files of one app in one command are refused), and a
file of an app the project has from Google Play replaces that build (the command says so; the
app's findings and status in the project are then those of the file).
An .ipa file is not taken here; ask about it with citt prompt FILE.
A plain submit of an app already in the project queues nothing.
  --deep     also prepare the decompiled code; counted as deep_scan only while the loaded rule pack
             has deep rules, otherwise as the same scan without --deep (citt usage says which)
  --fresh    download the app again and scan it, also when it is already in the project (usage counted);
             an app added from a file has no download: submit the newer file instead
  --rescan   scan apps already in the project again from their stored APK with the current rule pack;
             no download, no usage counted; apps already scanned with it are listed as up to date;
             with --deep, prepare the decompiled code from the stored APK; deep_scan per app queued
             only while the rule pack has deep rules, otherwise free
  --prompt   run a custom prompt after the scan (implies --deep)
  --timeout  seconds to wait for the service to check each uploaded file (default 540); after it
             the command exits 12 with the command to run again, which sends no byte twice
EOF
}

help_projects() {
  cat <<'EOF'
citt projects [--json]

Your projects with app counts by status and active jobs.
EOF
}

help_status() {
  cat <<'EOF'
citt status [--project NAME | --project-id N] [--wait] [--timeout SEC] [--json]

Apps by status, jobs by kind and status, and failures. --wait polls until no job is active
(default timeout 540 s, then exit 12 with the command to re-run).
Without a project, a Pay as you go account's "Free scans".
EOF
}

help_apps() {
  cat <<'EOF'
citt apps [--project NAME | --project-id N] [--status S] [--family F] [--severity S]
          [--regime R [--regime-status S]] [--q TEXT] [--json | --csv]

The apps of a project with a summary of their key findings.
Without a project, a Pay as you go account's "Free scans".
EOF
}

help_app() {
  cat <<'EOF'
citt app [--project NAME | --project-id N] PACKAGE [--platform android|ios] [--out FILE] [--json]

The per-app JSON of the app's latest scan. --out writes it byte for byte.
Without a project, a Pay as you go account's "Free scans".
EOF
}

help_findings() {
  cat <<'EOF'
citt findings (--project NAME | --project-id N) [--rule ID] [--family F] [--severity S[,S...]]
              [--source rule|llm_prompt] [--app PACKAGE] [--verdict V|none] [--limit N] [--all]
              [--json | --csv]

Findings ordered by severity, app, rule and subject; subjects are printed as found.
--all follows every page.
EOF
}

help_scrutinize() {
  cat <<'EOF'
citt scrutinize FINDING_ID... [--project NAME | --project-id N] [--prompt TEXT]
                [--wait] [--timeout SEC] [--job-id N[,N...]]
                [--as-typed | --accept-suggested] [--json]

Queues LLM scrutiny of the findings. --wait polls until each finding has the verdict of its
job. --job-id waits for jobs queued earlier without queueing new ones.
--prompt TEXT goes to the free check POST /questions/check first: a suggested change prints the
suggested instruction, queues no job and exits 15. --accept-suggested queues the suggested
instruction, --as-typed the instruction as typed.
EOF
}

help_verdict() {
  cat <<'EOF'
citt verdict FINDING_ID --verdict confirmed|false_positive|cleared --reason TEXT
             [--cite PATH[#LOCATOR]]... [--cite capture:SESSION/REQUEST]...
             [--project NAME | --project-id N] [--json]

Records a Researcher verdict on the finding in the project: no model run, nothing charged.
It is the current verdict of the finding over any scrutiny until cleared; --verdict cleared
hands the current verdict back to the latest scrutiny. The project is needed only when the
finding is in several of your projects. A request equal to the latest Researcher verdict
writes nothing and prints "Already recorded".
  --reason  the record of the decision, 1 to 2000 characters
  --cite    a file of the build's prepared tree, with an optional locator after the last #
            (src/a.java#38), or a captured request of the app (capture:12/34); repeatable
EOF
}

help_feedback() {
  cat <<'EOF'
citt feedback TEXT | --file PATH | - [--json]

Sends feedback to the CITT team from the signed-in account, as one body of free text.
Markdown is recommended. Give the body one way: TEXT (every word given, joined by one space), --file PATH
(the file's full content, any extension) or - (stdin). The body is UTF-8 text, not empty, at most
1,048,576 bytes (1 MiB), sent unchanged. Any account may send feedback, at most 20 in 24 hours;
nothing is charged. Prints "Feedback sent (id N). Thank you."
  --file  read the body from a file
  --json  print the response {id, created_at}
  --      end the options: every word after it is TEXT, even one that starts with -
EOF
}

help_prompt() {
  cat <<'EOF'
citt prompt TARGET "QUESTION" [--platform android|ios] [--schema FILE] [--native] [--wait] [--timeout SEC]
            [--as-typed | --accept-suggested] [--json]
citt prompt --thread N ["QUESTION"] [--schema FILE] [--native] [--wait] [--timeout SEC]
            [--as-typed | --accept-suggested] [--json]
citt prompt (--project NAME | --project-id N) --apps all|A[,B...] (TEXT | --file FILE) [--native] [--older]
            [--as-typed | --accept-suggested] [--json]

TARGET is a build file (an existing .apk, .xapk, .apks, .apkm or .ipa), a store link, or a
package id. A file is uploaded in 32 MiB chunks; a re-run after an interruption resumes the
upload from the server's offset. Prints the thread id; --wait prints the answer, its citations,
findings and data.
  --platform  the platform of a package id (default android)
  --thread    ask a follow-up in thread N; with --wait and no question, wait for its last turn
  --schema    a JSON Schema file; the answer then carries data matching it
  --native    decompile the build's native binaries first (citt native); the question waits
              for that run and its answer reads the output
  --wait      poll until the turn is answered (default timeout 540 s, then exit 12)
The project form runs a prompt over a project's decompiled apps; answers become findings with
source llm_prompt.
A question reads the captures that are in the database, newest first, and the answer states the
date range of the sessions it read and how many older sessions it left out. --older (project
form) first restores the apps' older captures from the archive, which takes longer the first
time, and then queues the question.

Every question goes to the free check POST /questions/check first, which costs nothing and
suggests a wording a static reading can answer. A suggested change prints the suggested question
with `Q>` on every one of its lines, then one line per change, creates no job and exits 15. Its
header states how many lines the question is: take exactly that many lines after the header, strip
one `Q>` from each and join them with a newline to recover the question. Later `Q>` lines of the
output, in a re-run line or in an answer, are outside it.
  --accept-suggested  submit the suggested question in the same run
  --as-typed          submit the question as typed; the check is recorded, except with --thread,
                      whose turn route takes no check_id
A check that fails, times out, is over its daily limit or is not deployed, and a question over
4,000 characters, print one line and the question is submitted as typed.
EOF
}

help_export_results() {
  cat <<'EOF'
citt export-results (--project NAME | --project-id N) --apps all|A[,B...] [--out DIR] [--keep-zip]
                    [--export-id N] [--timeout SEC] [--json]

Writes <out>/results/<platform>/<package>.json and manifest.json, verified against the export
manifest. <out> defaults to ./citt-exports/<project>. --export-id resumes an export.
EOF
}

help_export_sources() {
  cat <<'EOF'
citt export-sources (--project NAME | --project-id N) --apps A[,B...] [--out DIR] [--keep-zip]
                    [--export-id N] [--timeout SEC] [--json]

Writes <out>/sources/<platform>/<package>/{app.json, <package>.apk, tree/}. List the apps:
sources exports can be several GB.
EOF
}

help_owners() {
  cat <<'EOF'
citt owners (--project NAME | --project-id N) [--add EMAIL]... [--remove EMAIL]... [--confirm [--ack-version V]] [--json]

Lists the owners, or adds and removes them in argument order.
  --confirm      an --add first prints the warning about what the person will see and invites no one; with --confirm
                 it invites and records the confirmation (who, when, the warning's version)
  --ack-version  confirm a newer warning than the one this plugin prints, after reading it (the command prints it)
EOF
}

help_usage() {
  cat <<'EOF'
citt usage [--json]

This month's usage and limits for rule scans, Deep scans and questions.
EOF
}

help_devices() {
  cat <<'EOF'
citt devices [--json]
citt devices persist NAME|ID [--off] --reason TEXT [--json]

The first form lists your lab phones: status, whether each phone you own is persistent (since when, who switched it
on and why), its exit pin, and a cleanup owed after a switch-off. A phone of another account shows dashes.
The second form switches a phone you own: persistent (it keeps its apps, Chrome profile, advertising ID and exit pin
between runs), or with --off back to reset between runs (the phone's worker then removes the kept apps, clears Chrome
and drops the exit pin before its next run).
  NAME|ID   the phone's name or device id as citt devices lists it
  --reason  why, 1 to 200 characters; recorded with the switch
  --off     switch persistence off
Exit 4: no such phone among the lab phones open to you; exit 2: a missing or refused reason.
EOF
}

help_captures() {
  cat <<'EOF'
citt captures [--state S[,S...] | --state active] [--project NAME|ID]... [--mine] [--sort finished] [--limit N] [--cursor C] [--json]

The network capture runs of your projects, newest first: state, app, phone, sessions done of
planned, the sessions held on one screen (Stuck), flags, the estimated end and who booked the run.
States: queued, starting, running, stopping, done, done_with_gaps, stopped, failed, imported; active is the first four.
Stuck is the number of the run's sessions that were held on one screen, with the kind of screen (2 age question,
1 consent wall), a dash for none and empty while a session of the run has no record yet; --json has the two
fields stuck_sessions and stuck_on on every run. The run state is not changed by a stuck session.
A failed run whose app was not installed from the Play Store can have a screenshot of the phone at the
failed install step: one line under the table names the file and the command that downloads it
(citt capture-sync --run ID), and --json has run_files on each failed run.
  --mine   only the runs you booked
  --sort finished   the run that ended last first, then the runs that have not ended (newest id first); adds an Ended column in
                    your local time, a dash for a run not ended; --cursor takes the value the previous page printed
                    a run that ends while you page moves to the head and is on no page of that pass; a new listing
                    from the first page (no --cursor) shows it
EOF
}

help_search() {
  cat <<'EOF'
citt search TEXT (--days N | --from DATE [--to DATE]) [--project NAME|ID]... [--inside-words]
            [--limit N] [--cursor C] [--inline | --out FILE.csv [--max-rows N]] [--load-older] [--timeout S] [--json]
citt search --query 'QUERY' [--hosts-file FILE] [--days N | --from WHEN [--to WHEN]] [--project NAME|ID]...
            [--inside-words TEXT] [--facet FIELD]... [--top N] [--limit N] [--cursor C]
            [--inline | --out FILE.csv [--max-rows N]] [--json]
citt search --query 'QUERY' [--hosts-file FILE] [range] [--project NAME|ID]... --counts host|app|host,app
            [--out FILE.csv] [--json]
citt search --query 'QUERY' [--hosts-file FILE] [range] [--project NAME|ID]... --export FILE.csv.gz
            [--order newest|oldest] [--timeout S]
citt search --export-id N --export FILE.csv.gz [--timeout S]
citt search --cancel-export N [--json]
citt search --fields [--json]

Finds captured requests (url, headers, body) across the capture sessions of your projects whose
capture started in the range, newest session first. With TEXT the range has no default: --days 30 is the
usual search. Words and camelCase parts match (AppLovinSdk finds applovin and sdk); a quoted text
or several words match as written. Use citt capture-sync instead to keep whole sessions on disk.
  --days N        the last N days, ending now; printed commands carry the resulting --from and --to
  --from, --to    a date (2026-10-20, the whole day in UTC) or an RFC 3339 time; --to defaults to now
  --project       a project name or id, repeatable; default all projects you can read
  --inside-words  also find the text inside longer words (sdk in appsflyersdk): much slower, a search
                  that reports progress each 15 s; start with --days 1, then 3, then 7; the
                  service states its longest range and refuses a wider one with exit 2
  --limit N       the inline page, 1 to 200 (default 50)
  --inline        always print one page inline, with the next-page command
  --out FILE.csv  write the whole result from --cursor on to FILE.csv (default when the result is
                  over one page: a citt-search-*.csv file in the working directory); prints the path,
                  the row count, the columns and the first 5 rows. Pick the CSV to count, group
                  or filter many rows (by app, host, run) with a tool rather than read them.
  --max-rows N    the row cap of the CSV (default 5000); the rows past it are counted with the
                  command that writes them
  --load-older    restore the sessions of the range whose requests are in the archive (the stderr
                  notice gives their count and the estimated time), follow the restore each 15 s,
                  then search; exit 12 after --timeout (default 540 s) with the re-run command
  --json          one citt.plugin.search/1 document: rows, next, total, older, restoring; with --query also
                  query_info (the query as searched, the range, warnings) and incomplete; with --facet, facets
  --query QUERY   field conditions in place of TEXT: host:idsync.rlcdn.com, -host:cdn.cookielaw.org,
                  sent:advertising_id recipient:data_broker, param[gdpr_consent]:*, status:4xx, app:com.example.game,
                  combined with AND (or a space), OR, NOT, a leading - and parentheses; a bare word matches as TEXT.
                  The range is optional (default the last 30 days ending now); --from and --to also take now and
                  now-7d (units min, h, d, w), and --days N is --from now-Nd. Warnings and their fixes print on
                  stderr; a query that mixes AND and OR without parentheses exits 2 with both readings as commands
                  A query is at most 8,000 characters (a list of up to 500 values per field)
  --hosts-file FILE  one domain per line (# comments and blank lines allowed; subdomains are included), searched as
                  domain:(a.com OR b.com ...), joined with --query by AND; up to 500 domains; --query is optional with it.
                  --out, --inline and --facet read at most 500 hosts, and a few dozen domains can pass that: for such a
                  list, --export FILE.csv.gz and --counts host,app have no host limit
  --inside-words TEXT  with --query: adds contains:"TEXT", the text inside longer words, beside the other conditions
  --facet FIELD   with --query or TEXT: after the rows, the top values of FIELD with their apps and requests (10, or
                  --top N up to 100): day, host, app, recipient, sent, signal, status, method, type, project,
                  tracking, exit.state, phone; repeatable, up to 5; the last line states what the counts cover
  --fields        the search fields of --query, with their other names, a description and an example
  --counts BY     with --query: complete counts of all groups, BY host (requests, sessions, apps per host), app
                  (requests, sessions, hosts per app) or host,app (requests, sessions per pair), with no rows; up to 50
                  groups print as a table, more go to a citt-counts-*.csv file (or --out FILE.csv); the last line states
                  the totals. A search with a condition on request contents (path:, param[...], a word) that matches
                  more than 150,000 requests exits 2 with the counted search as a try: command
  --export FILE.csv.gz  with --query: all matching rows, with no row cap, written on the server and downloaded to
                  FILE.csv.gz (the CSV columns, gzip; SHA-256 checked); progress each 15 s on stderr. The run is kept
                  in FILE.csv.gz.citt-export: the same command follows the running export, or downloads a finished one,
                  in place of starting over. After --timeout (default 540 s) exit 12, after Ctrl-C exit 130 (TERM 143): the
                  export keeps running on the server, and the printed command follows it. Over 5,000,000 rows the
                  export stops (exit 13) and prints the command for the rest of the range. A failed export with rows keeps
                  them: the file is downloaded, exit 13 with the command for the rest; with no file, exit 8. Sessions in
                  the archive exit 13, stated on the last line with the --load-older command that exports them
  --order ORDER   with --export: newest (default) or oldest sessions first; an export cut short then covers the
                  oldest part of the range
  --export-id N   with --export FILE.csv.gz: follow and download export N, whatever its search
  --cancel-export N  cancel export N on the server (or remove the file of a finished one)
Exit 12: --inside-words or --load-older still running after --timeout; the hits found so far are
printed and the stderr line gives the re-run command.
The CSV is read in pages of 50 rows; a page that passes the server's time limit is asked again once, and a page
that meets no connection or a server restart is asked again for about 75 s.
Exit 13: a later page passed it twice or failed after its retries; the CSV keeps the rows written,
and the Stopped early line gives the reason and the command for the next rows (a page refused for
a sign-in or a usage limit keeps the rows too and exits 3 or 6).
Exit 13 with --query: the last page read ended at the server's time limit before it read all sessions (a
query with no host, app, recipient or identifier); the Searched N of M sessions line gives the next command.
EOF
}

help_capture_sync() {
  cat <<'EOF'
citt capture-sync [--dir DIR] [--project NAME|ID]... [--run KEY|ID]... [--session ID]... [--groups LIST]
                  [--exclude GLOB]... [--no-unpack] [--since DATE] [--parallel N] [--via api] [--limit-rate RATE]
                  [--dry-run | --verify] [--scripts] [--json]
citt capture-sync [--dir DIR] [options] --watch [--every 15m]
citt capture-sync [--dir DIR] [options] --install-timer [--every 15m]
citt capture-sync [--dir DIR] (--status | --uninstall-timer | --print-cron [--every 15m])

Downloads the capture sessions completed since the last sync into DIR/<run key>/<session>/,
with the run's README.md, run.json and checksums.sha256. Files come from presigned storage URLs,
or through the API when those are unavailable. Each file is checked against its sha256;
an interrupted file resumes on the next sync. Runs without a model or tokens.
The screenshot of the phone at a failed Play Store install step is a file of the run outside its
sessions, DIR/<run key>/run-files/<name>.png: downloaded for the failed runs that changed since the
last sync and for a run named with --run that DIR does not have yet, also for a run with no session.
A layout 2 session is stored as a few archives (core.tar.gz, large-bodies.tar, frames.tar,
video.mp4, raw.tar.gz) and manifest.json; each archive is one download, unpacked into the
session folder at the paths of a layout 1 session (network/session.har, data/frames/...).
  --dir           the sync folder (default $CITT_CAPTURE_DIR, else ./citt-captures)
  --project       only these projects; --run only these runs
  --session       only these sessions: an id, a key such as s0002 (with --run when several runs
                  have it) or a folder; repeat for more sessions
  --groups        layout 1 sessions: analysis,network,data,video (default all four);
                  layout 2 sessions: core,large-bodies,frames,video,raw,analysis (default
                  analysis,core); one list may name both, each session gets its layout's names
  --exclude       leave out session files whose path inside the session folder matches GLOB
                  (network/flows.mitm, 'data/frames/*'; * also matches /); repeat for more
                  patterns; layout 2: applied at unpack, an archive left with no file is skipped
  --no-unpack     keep layout 2 archives as downloaded, in the session folder
  --since         a date or UTC time for the first sync (default: every session)
  --parallel      files (layout 2: archives) downloaded at once, 1 to 32 (default 8); through the
                  API 1 to 4 (default 2)
  --via api       download every file through the API instead of its presigned storage URL
  --limit-rate    bandwidth cap passed to curl, such as 2M
  --dry-run       list the sessions, files and bytes to download; write nothing
  --scripts       also download each run's script outputs (as citt script-pull RUN does) into
                  DIR/<run key>/script-outputs/<name>@<version>/; without it the sync lists them with
                  their size and sha256 and leaves them out
  --verify        hash the local files of the synced sessions (of --run when given) again and download
                  any that differ (layout 2: the archive of a differing file); the cursor, filters and
                  recorded groups stay as they are. A plain sync hashes only files whose size or
                  modification time differ from the session's .citt-session.json
  --watch         sync every --every (5 min at least) until stopped
  --install-timer run this sync every --every from a systemd user timer (Linux) or a launchd agent
                  (macOS) with the plugin's sign-in; re-run after a plugin update
  --status        last run, sessions downloaded, failures and the timer
  --print-cron    print a crontab line for other systems
EOF
}

help_capture_options() {
  cat <<'EOF'
citt capture-options APP --project NAME|ID [--platform android|ios] [--duration D] [--json]

What a capture run of APP (an Android package id, an iOS bundle id or a Google Play link in the project) can use:
whether the package is allowed, the lab devices of its platform with their device id, status and active runs, the stated
limits of its captures (iOS: Apple's own hosts are not decrypted; a device in proxy mode misses connections that ignore the proxy),
the exit states and the exit countries (per NordVPN region) with their server counts, one line per exit state
whose servers ipinfo.io places in another state (Exit state OR: NordVPN's OR servers are placed in California by
ipinfo.io ...), whether the app's run takes --set-pref (App preferences (--set-pref): available), whether
the service takes --proxy-file (Proxy exit: available), the session lengths, the duration range, the default profile, whether the lab launcher is online, and the measured size per captured hour.
  --duration   also print the estimated download size of a run this long (90m, 3h, 2d)
  --platform   android or ios: the app of that platform when the project holds the id for both (default: the Android app)
EOF
}

help_capture_start() {
  cat <<'EOF'
citt capture-start APP | --web-url URL --project NAME|ID --duration D (--state XX | --country CC | --proxy-file PATH|-) [--platform android|ios] [--split S] [--phone NAME|ID]
                   [--age N] [--tracking allow|refuse] [--navigator independent|stuck|unsure [--help-wait MINUTES]]
                   [--state-fallback] [--passthrough HOST[,HOST...]] [--reset-gaid] [--language TAG] [--location LAT,LNG] [--location-always] [--mock-wifi] [--mock-wifi-private] [--mock-cell] [--grant-permissions] [--no-play-fallback] [--wait [--timeout SECONDS]] [--json]
                   [--goal TEXT] [--bring-me-in TEXT]... [--conclusion TEXT] | [--prompts-file FILE] [--allow-signup]
                   [--set-pref FILE.xml:KEY=TYPE:VALUE]...
                   [--credential NAME]... [--credential-instruction TEXT]

Starts a network capture run of APP (an Android package id, an iOS bundle id or a Google Play link in the project)
on a lab device of its platform, or of a web funnel (--web-url) on an Android lab phone, and prints the run id, run key, phone, state, planned sessions, estimated end and
the commands to follow, stop and download it. Durations take <n>m, <n>h or <n>d.
  --web-url URL  in place of APP: a web-funnel session with no app under test, in the project, on an Android lab phone: the
               phone's browser (Chrome) is the app; each session clears Chrome's data (no cache, cookies or account from an
               earlier session), opens URL and passes Chrome's first-run screens before its clock starts, answers cookie banners
               by --tracking, and ends at a payment form, an ID upload or a selfie screen; it needs a goal (--goal or a
               --prompts-file with a goal), which the navigator answers the pages from; every request of the phone is in
               session.har; https with a DNS host, no user name or password, port 443 only; the start line names the funnel
  APP as a Google Play link with a referrer parameter, in quotes: 'https://play.google.com/store/apps/details?id=PACKAGE&referrer=REFERRER',
               'market://details?id=PACKAGE&referrer=REFERRER' or 'intent://play.google.com/d?id=PACKAGE&referrer=REFERRER#Intent;...;end;'
               (the click link of an ad), each also with the part after the scheme percent-encoded once more; the service reads
               the package id and the referrer from the link. Each session of such a run uninstalls the app, installs it
               from its Play Store listing with that referrer, so the app gets the referrer from the Play Install Referrer
               service, and starts it. The scanned build is not installed: the version is the one the Play Store serves
               that day, in run.json sessions[].persona.install_referrer and on each capture-watch session line; requests
               that contain the referrer or the value of its gclid, gbraid or utm_campaign key are flagged
               (install_referrer_sent). Android apps only; not with --web-url or --no-play-fallback; an app the Play
               Store does not list or does not install on the phone has no such run. A link without a referrer starts
               the run of its package id. The parameter name is referrer in lower case, as the Play Store reads it:
               a link with Referrer= or REFERRER= has no install referrer
  --duration   run length, 1m to 7d
  --state      US exit state code, such as CA (see: citt capture-options); the run is captured on a NordVPN server of that state or fails naming it; where ipinfo.io places the server in another state, the session records that region
  --state-fallback  with --state: allow another state when the booked one connects nothing; the run then shows it
  --passthrough  hosts (DNS names or IPv4 addresses, at most 20) the proxy passes through unread: they are not decrypted and their
                 traffic content is not captured; no wildcard, port, scheme or path; repeatable
  --reset-gaid gives the phone a new advertising ID once, before the first session; the run page and run.json show the ID before and after;
               Android phones only (an iOS device has no advertising ID reset)
  --platform   android or ios: the app of that platform when the project holds the id for both (default: the Android app)
  --country    exit country code, such as SG (see: citt capture-options); a US exit needs --state
  --language   device language of the phone for every session, a tag such as zh-Hans-CN or es-US from the options'
               device_locales; independent of the exit, whose time zone stays (default: the exit's language)
  --location   phone location of every session, LAT,LNG in decimal degrees, such as 39.7392,-104.9903; apps can detect it as
               simulated; independent of the exit, whose time zone stays; a session where the phone's real location is
               readable by apps does not start the app; the app's declared ACCESS_FINE_LOCATION and
               ACCESS_COARSE_LOCATION are granted before the app starts (pm grant), recorded as
               persona.location.permission pregranted and not_declared (default: no location is set)
  --location-always
               with --location: the app gets the "Allow all the time" location permission (background location) at the
               session start, Android phones only (default: location while the app is in use)
  --mock-wifi  the app reads mocked Wi-Fi networks, one connected and the others in the scan list; Android phones only;
               with --location, the connected network is the nearest open public Wi-Fi venue within 100 m (a cafe, shop,
               library, station or city hotspot from OpenStreetMap, All The Places, LinkNYC or city open data), with the
               BSSIDs a source recorded for it, else synthesized ones; the scan list holds the other venues, the networks
               WiGLE has mapped within 200 m (residential ones included) and 2 random networks; with no open venue within
               100 m the connected network is random; without --location, or with nothing mapped within 200 m, 3 random
               networks with 12-letter names are used; each capture-watch session line names the venue and its source,
               or why random networks were used; the values are in run.json sessions[].persona.radio, and requests that
               send them are flagged (default: the phone's own Wi-Fi state)
  --mock-wifi-private
               the connected network is a private (residential) network WiGLE has mapped within 100 m of --location,
               secured ones first; Android phones only; implies --mock-wifi and needs --location; with none within 100 m
               the network is chosen as with --mock-wifi (venue, else random), and the reason (persona.radio.wifi_prefer_reason, such
               as no_private_within_100m) is shown on each capture-watch session line (default: public networks only)
  --mock-cell  with --location: the app reads a real LTE cell tower near the location (OpenCelliD) as the serving cell, with 2
               neighbour cells; searched within 5, 10, then 50 km; a session with no tower within 50 km runs without a
               cell and its capture-watch line says so; Android phones only; the values are in run.json
               sessions[].persona.radio (default: the phone's own cell state)
  --grant-permissions  before the app starts in each session, the app is granted (pm grant) the permissions of this list its
               manifest declares: Phone (READ_PHONE_STATE), Notifications (POST_NOTIFICATIONS), Physical activity
               (ACTIVITY_RECOGNITION), and with --mock-wifi also Nearby devices (NEARBY_WIFI_DEVICES, BLUETOOTH_SCAN,
               BLUETOOTH_CONNECT, BLUETOOTH_ADVERTISE); its battery use is set to Unrestricted; every other declared
               permission is not granted and is listed with its group (location follows --location and --location-always);
               each session's result is in run.json sessions[].persona.permissions and its capture-watch line; Android phones
               only (default: no permission is granted before the app starts)
  --set-pref FILE.xml:KEY=TYPE:VALUE
               before the app starts in each session, VALUE is written under KEY into the app's SharedPreferences file
               FILE.xml, in the app's shared_prefs folder on the rooted lab phone (the file is created when the app has
               not written it yet; its other entries are kept); TYPE is bool (true|false), int, long, float or string;
               repeat the option for more keys, at most 20 in 5 files; {package} in FILE is the app's package id
               (getSharedPreferences("name", ...) is name.xml, the default file is {package}_preferences.xml). You name
               the file and the key the app reads: find them in its code with citt code-search and citt code-file.
               FILE ends at the first ":", KEY at the first "=" after it, TYPE at the next ":", and VALUE is the rest
               as typed (it may be empty for a string and may contain ":", "=", spaces and quotes; put the option's
               value in quotes in the shell). A key that contains = and a file name that contains : cannot be given.
               Each session's result is in run.json sessions[].persona.set_prefs: verified (the values read back after
               the write), existed (the file was there before), previous, after_session (the value at the end of the
               session: an app that writes the key itself changes it), files_after (the app's preference files at the
               end), and on its capture-watch line. Plain SharedPreferences XML only: an EncryptedSharedPreferences
               file and a Jetpack DataStore file are refused with the reason; string sets and iOS are not available.
               The app is not read by the option: a file or key the app never reads gives verified true and an
               unchanged app. Android phones only (default: nothing is written)
  --proxy-file your own proxies as the exit, one per line: http://user:pass@host:port, socks5://user:pass@host:port or
               host:port:user:pass (http); - reads stdin; # comments and blank lines skipped; at most 100 entries; a literal
               {session} in the user is replaced with a new id each session. Each session tries the entries first to last and
               uses the first that passes the exit check and the leak test. Replaces --state, --country and --state-fallback
  --split      session length (default: the options' default, or the longest that fits)
  --phone      phone name or device id; without it the first free phone; a busy phone queues; a phone that does not run
               the app's native code (Runs app no in citt capture-options) takes no run of it: the run moves before it
               starts to an online phone that runs it, or ends at booking (exit 7) when none of them is online
  --no-play-fallback
               a scanned build that Google Play refuses with its licence page ("Get this app from Play") is not installed
               from the Play Store: the run ends on the page (default: the app is installed from the Play Store on the same
               phone and the run goes on; the run warning and run.json state both versions); the start line ends
               "no Play Store fallback". An uploaded build (citt submit FILE) is installed from the uploaded file. Play
               links and the Play Store fallback do not apply to it.
  --age        persona age, 5 to 99 (default: the project's profile)
  --tracking   allow or refuse (default: the project's profile)
  --navigator  independent (never asks), stuck or unsure: the Visual LLM asks for a human
  --help-wait  minutes the Visual LLM waits for a human after asking, 0 to 30 (default 10)
  --wait       follow the run as citt capture-watch does, up to --timeout (default 540)
  --goal TEXT  orchestrated session: what the session is to reach, at most 4,000 characters; without --duration the run is one
               30-minute session
  --bring-me-in TEXT  orchestrated session: a situation in which the navigator stops and asks you, at most 300 characters;
               repeatable, at most 20
  --conclusion TEXT  orchestrated session: what the session conclusion is to answer, at most 4,000 characters
  --prompts-file FILE  the three prompts as JSON {"goal": text or null, "bring_me_in": [text], "conclusion": text or null},
               in place of --goal, --bring-me-in and --conclusion
  Any prompt makes the run an orchestrated session; its navigator asks when stuck
  unless --navigator is given, and the start line says "orchestrated: yes" with the number of bring-me-in bullets.
  --allow-signup  orchestrated session with a goal: the session may create an account on the app with a generated lab address
               and password; payment stays off; the start line ends "sign-up allowed"
  --credential NAME  orchestrated session with a goal: the session may type the saved credential NAME (citt credentials) to
               sign in to an account of yours in the app under test; repeatable, one per value, such as
               --credential NETFLIX_USER --credential NETFLIX_PASSWORD. The session gets the names and descriptions, and
               the value is typed on the phone only, into a field of the app under test or of the web funnel; no
               value is typed on a payment screen. A name you have not saved exits 7 with your saved names. Without a
               goal the run starts and types nothing ("not typed: session has no goal"). The value is replaced with
               [credential NAME] in the session's files; tokens the app gets after the sign-in stay in the capture.
               Android phones (default: no credential, and the session signs in to no existing account)
  --credential-instruction TEXT  how the session uses them, in your words, such as
               "sign in with NETFLIX_USER and NETFLIX_PASSWORD"; name the credentials, never write a value here
A re-run of the same command within 24 hours sends the same idempotency key and returns the
same run; any other command starts a new run.
EOF
  printf '%s\n' "$CITT_TRACKING_NOTE"
}

help_capture_watch() {
  cat <<'EOF'
citt capture-watch RUN [--timeout SECONDS] [--zero-on-end] [--json]

Follows a capture run (id or run key) and prints a line per state change and per finished
session, and one line with the reason for a session whose store the service retries (storage
pending, up to 72 hours after the run ends). Exits 0 on done, 13 on done_with_gaps, 14 on stopped, 8 on failed. After --timeout
(default 540) it exits 12 with re-run: citt capture-watch RUN; a re-run prints only sessions
not printed before. When the run needs a human it prints the reason, the screen, the deadline
and the Live page link and exits 16; a re-run does not stop again for the same request.
A session of a run booked with --state whose NordVPN server ipinfo.io places in another state is
preceded by the line   exit: OR booked, ipinfo region California. A session of a run with --set-pref ends its
line with the keys and files written, read back verified or not verified, and the keys kept at the end of the
session. A run with sessions held on one screen ends with one sentence, such as: 2 of 2 sessions were held on one
screen: an age question (the screen line). The app's traffic past that screen is not in these sessions; the
run state and the exit code stay as they are.
A run started with --credential prints what its sessions did with each credential, one line per key and one
per event, each once: Credential NAME: typed at TIME into "FIELD" in PACKAGE, or Credential NAME: not typed:
REASON; the line is printed again with "; N replacements in the session files" once the value is replaced in
the files. Credentials: challenge sent to you (the app asked for a code: see citt help-requests), sign-in
rejected, files held and files released have a line each. No value is printed. --json has the rows in
credential_uses ([] for a run without credentials). A run without credentials prints none of these lines.
For a run started with --proxy-file, each ended session is preceded by one line per skipped
entry (  #2 skipped: 407 proxy auth (line 4)) and the exit line (  exit: proxy_ca.txt #1,
203.0.113.7, Denver, Colorado, US, AS7922 ... (ipinfo.io), registry US; 1.4 GB through your proxy).
  --zero-on-end   exit 0 once the run is in any ended state (done, done_with_gaps, stopped, failed, imported) after printing its
                  end record; 12 after --timeout, 16 on needs_human and 8 on a server error stay
EOF
}

help_help_requests() {
  cat <<'EOF'
citt help-requests [--state LIST] [--limit N] [--json]
citt help-requests --watch [--timeout SECONDS] [--json]

Lists the help requests of the capture runs you launched, newest first, with their state (open,
answered, missed, expired), deadline and, for open ones, the Live page link.
After the table, one line per open request whose typed answer the phone did not type: the reason in
words, the next step and the command that answers again.
  --state      comma list of open, answered, missed, expired
  --limit      1 to 200 (default 50)
  --watch      poll every 15 s; print each new open request once with its link and exit 16;
               after --timeout (default 540) exit 12 with re-run: citt help-requests --watch
EOF
}

help_help_answer() {
  cat <<'EOF'
citt help-answer REQUEST "TEXT" [--json]
citt help-answer REQUEST --type "TEXT" [--json]

Sends a typed answer to an open bring-me-in help request (REQUEST is the Id from citt help-requests
or capture-watch): the session's orchestrator receives "Researcher instruction: TEXT" and acts on
it, for example "use the monthly plan", "skip this step" or "continue". 1 to 1000 characters.
With --type the phone types TEXT into the input field on screen (an email address, a phone number,
a name, a code); no model receives it and the output prints only its length.
The text is typed exactly as you give it, phone numbers and email addresses included; what you type is your responsibility.
When the phone does not type the text, the request stays open and takes another answer, and
citt help-requests prints the reason. The reasons (answer_refusal in --json) and their sentences:
  no_field                     The phone found no input field on screen, so nothing was typed.
  dump_failed                  The phone could not read the screen, so nothing was typed.
  focus_denied                 The phone was not showing the app under test (another app or a system window was in front, or the focus could not be read), so nothing was typed.
  send_failed                  The phone could not send the text to the field, so nothing was typed.
  not_in_field                 The text was sent, and the field did not show it afterwards.
  screen_changed               The screen changed while the text was being typed, so the text may have been typed before the change.
  underage_value_refused       The text is an age or birth date under the lowest age a session enters (18, or 25 for a dating app), so it was not typed.
  credential_mismatch_refused  This run signs up with its own address, and the text is another address, so it was not typed.
  phone_number_refused         A phone number was not typed by this phone's software version. Phone numbers are typed as given once the phone has the current version.
  card_number_refused          The text is a payment card number, or the field asks for one, so it was not typed.
  other                        The phone typed nothing.
A request the Visual LLM opened on a fixed trigger is answered by take-over on the Live page.
Exit 5 when the request is closed, answered already or takes no typed answer; 4 when it is not
among your requests.
EOF
}

help_mailbox() {
  cat <<'EOF'
citt mailbox create [--local PART] [--domain DOMAIN] [--project ID] [--app PACKAGE] [--run ID] [--session ID]
                    [--note TEXT] [--password-stdin | --no-password] [--json]
citt mailbox list [--json]
citt mailbox show ADDRESS|CREDENTIAL_ID [--reveal] [--json]
citt mailbox email EMAIL_ID --html FILE

Lab mail addresses on pelmu.me (Mailboxes on the dashboard); addresses made before 2026-11-03
are on pinegrovemail.com and keep receiving. create makes an address by hand: a generated
first.last name, or --local PART; --domain pinegrovemail.com puts it on the older domain;
optional links to a project and app, or
to a run (its project and app follow) and one of its sessions; a note. A 16-character password
is generated and stored for the account; --password-stdin stores your own (first line of
stdin), --no-password none. Mail to the address shows at once, and mail to an address of a
session stays linked to that session with no time limit.
list prints every address of your account. show prints one address, its links and each email
with the time after the session, the masked sender and subject (links, codes and every word
holding a digit masked), the snippet length, the code length and whether it has a link; no
snippet, code or link is printed. --reveal puts the password on the clipboard (pbcopy, wl-copy
or xclip) or else in a mode-600 file under ~/.config/citt/revealed, writes the codes, links and
snippets to a mode-600 file there, and prints only "copied" or the file paths (each reveal is
recorded). Never pass a password, a code or a message to a model or a prompt.
email --html saves an email's HTML part (else its text part as HTML) to a new mode-600 FILE; the
file's Content-Security-Policy blocks remote images and tracking pixels when it is opened.
Exit 5 when the address is taken or received mail before it was created here (choose another
address, or contact support to link that mail to a session); 4 when the run, project or address
is not among yours; 3 when Mailboxes are not available on this account (contact support).
EOF
}

help_inbox() {
  cat <<'EOF'
citt inbox [--kind all|address|phone] [--json]
citt inbox PHONE_ID [--reveal] [--json]
citt inbox ADDRESS|CREDENTIAL_ID [--reveal] [--json]

The Inbox of the dashboard: the lab addresses and phone numbers your sessions signed up with,
newest first, with kind, state, app, session, persona age, the newest message time and the
newest code length. A number prints as its last 4 digits (•••• 3807) and a code as its length
([code, 6 digits]); --json removes the number and gives each code as its length. PHONE_ID
prints one number: provider, kind, state, end, renewal, the account it belongs to, run,
session, cost so far, and per text only its time, masked sender, length, whether it has a link
and its code length; no text is printed. --reveal puts the codes (newest first) on the
clipboard (pbcopy, wl-copy or xclip) or else in a mode-600 file, writes the texts to a mode-600
file under ~/.config/citt/revealed, and prints only where they went. Never pass a number, a
code or a text to a model or a prompt. An address or credential id is citt mailbox show.
Exit 3 when the Inbox or lab phone numbers are not available on this account (contact
support); 4 when they are not available right now, or the number is not among yours.
EOF
}

help_capture_stop() {
  cat <<'EOF'
citt capture-stop RUN [--json]

Stops a capture run (id or run key). A running run goes to stopping: the phone ends the current
session and uploads it. A queued run ends unstarted. A run that has ended prints its final state.
EOF
}

help_native() {
  cat <<'EOF'
citt native PACKAGE (--project NAME|ID | --project-id N) [--platform android|ios] [--wait] [--timeout SEC] [--json]
citt native PROJECT_APP_ID [--wait] [--timeout SEC] [--json]

Starts the native code run of the app's stored build: Binary Ninja decompiles its native
binaries (.so libraries, iOS frameworks and executables) into the build's sources. Prints the
task id, the binaries to decompile, the skipped ones with their reason, and the progress. A build
that already has a run (open, done or done with gaps) gets that run back; nothing new is queued.
  --platform  android or ios, when the package is in the project for both
  --wait      follow the run: a line per change (done of total, binaries being decompiled, place
              in the queue, estimated end, decompiler offline); exits 0 on done, 13 on done with
              gaps, 8 on failed, 14 on cancelled; after --timeout (default 540) exits 12 with a
              re-run: line
A number without --project is a project app id, as an answer's "citt native N" line gives it.
EOF
}

help_tasks() {
  cat <<'EOF'
citt tasks [--project NAME|ID | --project-id N] [--app PACKAGE [--platform P]] [--kind K[,K...]]
           [--running | --failed] [--mine] [--watch [--timeout SEC]] [--limit N] [--cursor C] [--json]

Submissions, newest first: one row per scan request, Ask, thread turn, kids check, capture run
or group, export, native code run or legacy scan, with its status and progress, who sent it and
from where (web, plugin, api), when (local time) and how long it took. Without a project: every
project of the account.
  --kind     rule_scan, deep_scan, question, thread_turn, kids_check, capture, capture_group,
             export, native_code, legacy_scan
  --running  queued and running tasks only;  --failed  failed tasks only;  --mine  your own
  --watch    after the table, a line per task that changes, until none is queued or running
             (default timeout 540 s, then exit 12)
EOF
}

help_task() {
  cat <<'EOF'
citt task ID [--cancel] [--watch [--timeout SEC]] [--json]

One task: kind, status with progress and queue place, who submitted it and from where, times in
local time, the reason of a failure with the next step, the result link on the dashboard, its
parts (apps, checklist parts, sessions, binaries) and its timeline.
  --cancel cancel the task first (a native code run, a capture or capture group, a question that
           waits for native code); work already done stays; with --watch, follow it to its end
  --watch  print new timeline events until the task ends; exits 0 on done, 13 on done with
           gaps, 8 on failed, 14 on cancelled, 12 after --timeout (default 540)
EOF
}

help_atlas_app() {
  cat <<'EOF'
citt atlas-app PACKAGE [--sdks | --clusters] [--limit N] [--cursor C] [--all] [--json]

The app's atlas profile from the research corpus: its detected SDKs grouped by category with a
confidence, and its owner/key config-ID clusters (raw values, hidden-network clusters first).
  --sdks      page the full SDK list instead of the profile
  --clusters  page the full cluster list instead of the profile
  --limit N   page size (backend default 50, max 200)
  --cursor C  the cursor a previous page printed
  --all       follow every page
An app with no analyzed build prints the reason and how to submit it. Needs an atlas-enabled account.
EOF
}

help_atlas_sdk() {
  cat <<'EOF'
citt atlas-sdk NAME [--apps [--category C] [--installs-min N]] [--limit N] [--cursor C] [--all] [--json]

The SDK's corpus counts (builds and apps carrying it). --apps lists the apps that carry it with
their store metadata and the detection confidence.
  --apps           list the apps carrying the SDK
  --category C     with --apps, only apps in this Play-store category
  --installs-min N with --apps, only apps with at least N installs
  --limit/--cursor/--all  page the results
A name not in the corpus prints the reason and a next action. Needs an atlas-enabled account.
EOF
}

help_atlas_cluster() {
  cat <<'EOF'
citt atlas-cluster (ID | --hidden-network) [--limit N] [--cursor C] [--all] [--json]

One config-ID cluster by its opaque ID: the raw value, its term, the app and developer counts,
whether it is a hidden network, and its member apps. --hidden-network lists the hidden-network
family instead.
  --hidden-network  list the hidden-network clusters (no ID)
  --limit/--cursor/--all  page the member apps (or the family)
Needs an atlas-enabled account.
EOF
}

help_atlas_search() {
  cat <<'EOF'
citt atlas-search QUERY [--limit N] [--cursor C] [--all] [--json]

Search the atlas app corpus by package, title or developer. Each result shows the package, title,
developer, Play-store category, installs band, whether it has an analysis, and the matched field.
  --limit/--cursor/--all  page the results
A no-match prints the reason and a next action. Needs an atlas-enabled account.
EOF
}

help_atlas_url() {
  cat <<'EOF'
citt atlas-url KEYWORD [--limit N] [--cursor C] [--all] [--json | --csv]

Search the URLs and strings indexed in every app build for a keyword or substring (a tracking host,
an endpoint path, a bucket name, any substring). Each result is an app whose latest build contains a
matching value, with the package, title, developer, category, installs band, and one matched value.
The keyword must be at least 4 characters; the raw indexed values are shown as found. A matching app
contains the URL; it does not own it. This is the raw layer beneath the config-ID clusters, noisy by
design.
  --limit/--cursor/--all  page the results (a broad keyword can return many apps)
  --csv                   write the full matching set as CSV to stdout (up to 10k rows)
A no-match, an unavailable service and a too-broad keyword each print the reason and a next action.
Needs an atlas-enabled account.
EOF
}

help_atlas_cohort() {
  cat <<'EOF'
citt atlas-cohort <subcommand> [selector...] [options]

Select a cohort of apps by a fact (an SDK, a package-path prefix, a host, a permission, an identifier,
a cert field, a manifest attr) or a boolean --where expression, optionally narrowed by app metadata,
and work with the full raw records Atlas holds. Needs an atlas-enabled account.

Subcommands:
  count    <selector...>              the matched build and app counts and the SDK resolver expansion
  preview  <selector...> [--limit N]  the first rows of the cohort in the chosen profile
  export   <selector...> [options]    submit a bulk export, poll it, download the gzip file
  jobs                                your recent export jobs (for link recovery)
  status   JOB_ID                     one export job's state, and on ready its presigned URLs
  sdk-resolve NAME                    where an --sdk name resolves (catalog or signature set)

Selector flags (repeat to OR within a dimension; different flags AND across dimensions):
  --sdk NAME            an SDK by friendly name (resolved to its ground-truth signatures)
  --package-path PREFIX a class-package prefix (the precise form of --sdk)
  --host H | --url T | --permission P | --component C | --native-lib L | --framework F
  --identifier term[=value] | --manifest-attr term=value | --cert-field term=value
  --where 'EXPR'        a boolean expression over kind:value atoms (mutually exclusive with the flags)
  --any                 OR the top-level flag dimensions instead of AND
App-metadata filters: --category, --installs-band, --min-installs N, --content-rating, --developer,
  --developer-id, --platform, --state, --min-rating-count N, --best-rank-within N, --us-listed/--not-us-listed
  --min-installs N keeps apps with an install count of N or more (apps without one are excluded);
  --min-installs 0 applies no install filter.
Grain and output: --by app|build, --on latest|any-build, --profile identity|adtech|privacy|full,
  --fields a,b | --fields-only a,b, --format csv.gz|jsonl.gz (full is jsonl.gz only)
Export options: --no-wait (submit and return the job id), --job-id N (resume polling a known job),
  --out DIR (where the file lands, default ./citt-cohorts), --timeout S.
The export data is raw and unmasked: developer_email, config IDs and secret-shaped strings are present
as found in the APK bytes. A disabled account, an unavailable service and an empty cohort each print
the reason and a next action.
EOF
}

help_code_search() {
  cat <<'EOF'
citt code-search QUERY [--regex | --literal] [--case-sensitive] [--corpus C]... [--package PKG]...
                 [--build-id ID]... [--path GLOB]... [--context N] [--apps] [--count] [--limit N]
                 [--cursor C] [--all] [--out FILE.csv] [--append] [--max-rows N] [--max-empty-pages N]
                 [--time-limit-ms MS] [--json] [-- QUERY]
citt code-search QUERY --project NAME [--package ID]... [the options above, except --build-id]

Search the decompiled code of every indexed app build for a string or a pattern. The query is a literal
substring by default, or a regular expression with --regex. The match ignores case by default, so
caramelads also finds s4eCaramelAds; search that way first. --case-sensitive narrows a search that
stops at the time limit, and then misses the other casings of the string. A row is one line of one
build: package, corpus, path:line and the matched line.
  --corpus C     restrict to a corpus (repeatable): java resource manifest string asset native js hermes dart
  --package PKG  restrict to exact package names (repeatable); the way to read one app
  --build-id ID  restrict to builds by 64-hex id (repeatable)
  --path GLOB    restrict to files whose path matches GLOB (repeatable, at most 16; a file is kept when
                 one matches): * is any run of characters except /, ** any run, ? one character except /;
                 a GLOB with no / is compared with the file name, one with a / with the whole path
  --context N    also print N lines before and after each matching line (0 to 10), in grep style:
                 PACKAGE  PATH:LINE: TEXT for the match, PACKAGE  PATH-LINE- TEXT for a context line,
                 -- between two matches; with --out the CSV gets context_before and context_after
  --apps         one row per app: PACKAGE, MATCHES, SAMPLE PATH:LINE, SNIPPET (which apps contain QUERY)
  --count        the verified number of matching lines and apps, no rows; its scan cost line is the
                 number of candidate files read, never a result count
  --limit N      rows per page, 1 to 200 (a larger N is capped at 200)
  --cursor C     fetch the page at cursor C
  --all          follow every page to the end, or to --max-rows, with no --cursor value copied by
                 hand; a progress line per page on stderr (rows so far, matches found so far)
  --out FILE.csv write every fetched row to FILE.csv (header package,corpus,path,line,text; with --apps
                 package,matches,builds,corpus,path,line,text,builds_exact, where builds_exact false
                 marks a builds number that is a lower bound); implies --all
  --append       with --out: add the rows to the end of the file, under its header line (a missing or
                 empty file gets the header line first; a file with another header is refused);
                 without --append, --out replaces an existing file, also when the search has no row
  --max-rows N   stop --all or --out after the page with which the rows reach N (default 10000 for line rows; no bound with --apps;
                 0 is no bound: the walk ends with the last page)
  --max-empty-pages N  stop --all or --out after N pages in a row with no row (default 50; 0 is no
                 bound); the next: command continues at that page
  --time-limit-ms MS  the time limit of each request: 30000 without the flag (a page, --count, and each
                 request of --all and --out), 1000 or more, up to 120000; the service may apply a lower limit
                 (its largest is 90000 by default). The limit is a ceiling: a search ends as soon as its files
                 are read. A search with neither --package nor --build-id is read in steps of at
                 most 30000 each.
  --             ends the options: a QUERY that starts with - goes after it
Every answer ends with labelled lines:
  matches: N (exact)   or   matches: at least N   or   matches: none found so far
  apps: the same three forms
  shown: N rows        (or the written line of --out)
  complete: yes        or   complete: no (<reason>)
  next: <the full command to run next>        hint: <a sentence, for example how to narrow>
With --case-sensitive the matches line names the mode: matches: N (exact, case-sensitive).
0 (exact) means absent; none found so far means the search stopped before a match was reached.
A line that starts with next: is a command: run it as printed. A line that starts with hint: is
advice in words. complete: yes means every candidate file was scanned; a count is exact only then. complete: no names
the reason: more rows follow on the next page, the time limit (with its seconds), the row cap of one
search, a part of the index that did not answer, a stop at --max-rows, or a refused page. A page with
more rows prints the command of the next page (--cursor included) and exits 0; --all and --out follow
the pages to complete: yes. A page can have no row and a next: command: the search read files with no
match, or the list of --apps is not ready (its rows are listed by the call that ends the scan, and the
calls before it print the numbers found so far as at least N). --all and --out follow such pages; they
stop after 3 requests in a row with no row, the same cursor and the same numbers (4 with --apps;
exit 12, no next: line: a repeat would end the same way), after --max-empty-pages pages in a row with no row, or at
--max-rows (both exit 0, with the next: command of that page).
An incomplete answer that no cursor continues exits 12: its next: line, when it has one, is the same
search again or the search with the longest time limit of the service, and its hint: line says how to
narrow. After a stop at the time limit the hint: line has the number of files the query has to read
when the service sent it: a longer or rarer string reads fewer, and --package or --corpus limit it
(--count prints the number). A search
with no row prints its cause above the footer, never a bare zero; under --package, --build-id,
--corpus or --path the cause is no match in the apps and paths of this search, and the hint names
the flags of the command that can be dropped.
Rows fetched before a refused page are printed or written, and the next: command continues at that
page. The next: command of --out FILE.csv writes FILE.next.csv, and the next: command of that one
adds to FILE.next.csv with --append, so the rows of every continuation are in one file. After a stop
of an --append run that no cursor continues there is no next: line: the file has the rows, and the
hint: line says how to search from the first page into a new file.
When the results change while --all or --out reads the pages (another search of the same query ran),
the walk starts again from the first page once; after a second change the rows of the current walk
are printed or written with complete: no and exit 12. A single --cursor page of changed results
prints the command without --cursor (exit 7).
Too many searches in a short time, or the most searches at once in progress, are refused with the
wait in seconds and a next action (exit 6); --all and --out wait that time and continue with the same
page, up to 3 waits per page. In the CSV, a
cell that begins with =, +, @ or - is prefixed with a single quote (a spreadsheet formula guard). An
existing --out file keeps its content until the first page is fetched.
--json prints the service body (complete, counts, window, the cursor of the next page); with --all, the
body of the last page with the rows of every page. Needs the code_search entitlement on the account.
A server without context lines or the path filter prints that and the command without the flag
(without both when both were given; exit 8). citt code-file PACKAGE PATH prints a whole file of a row.

The apps of a project, uploaded builds included (--project NAME or --project-id N):
citt code-search QUERY --project NAME [--package ID]... searches the decompiled code of the apps of one
of your projects, each with the build it has in the project; a build you uploaded with citt submit FILE
is searched this way. It needs no code_search entitlement, and the code of the build is read by the
owners of the project only. --package ID names an app of the project (repeatable); without it every app
of the project that has a build is searched, in the order of citt apps, and the footer has the totals
of all of them. --regex, --literal, --case-sensitive, --corpus, --path, --context, --limit, --all, --out,
--append, --max-rows, --max-empty-pages, --count and --json work as above. --limit is the number of rows
of the page over all its apps. --time-limit-ms is at most 60000. --build-id is ignored (a project app
has one build). --apps prints one row per app of the project: PACKAGE, MATCHES, FILES (the files with
a match); --count of an app that stops at the time limit is continued, up to 20 requests per app.
--cursor continues the first --package of the command, and the packages after it are searched from
their first line; the next: command of a page has the packages in that order, so run it as printed.
--cursor needs --package.
When the decompiled code of an app is not ready, the command prints
  Preparing the decompiled code of <package id>; the search starts when it is ready.
and waits for it (at most 30 minutes per command, then exit 12 with the same command as next:). When
the most searches at once are in progress, it waits and asks again, up to 3 times per request (then
exit 6). An app whose code cannot be searched (no build yet, a preparation that failed) prints its
reason and a next: line; in a search of several apps the other apps are still searched, and the answer
ends with complete: no (exit 12). The footer line skipped: N files is the number of files that were
not searched: binary files and files above 32 MiB (citt code-file reads a file); it also has the number
of lines given up at the time limit, when there are any.
--json prints one document with the rows of every app, the totals, and the cursor and the packages of
the next: command.
The corpus of a file of a project app is set by its path (a path under splits/<name>/ is classified by
the rest of the path):
  java      sources/
  manifest  resources/AndroidManifest.xml
  string    resources/res/values*/strings.xml, framework/hermes/strings.txt, framework/js/strings.txt,
            framework/dart/*.strings.txt
  asset     resources/assets/
  resource  every other file under resources/
  hermes    framework/hermes/ (except strings.txt)
  js        framework/js/ (except strings.txt), framework/rn/
  dart      framework/flutter/, framework/dart/ (except *.strings.txt)
  native    binja_output/
A file outside these folders is searched only when no --corpus is given, and its row has the corpus
other. With --project, native code output that is stored apart from the decompiled tree is not searched
(citt code-file reads it). With --project, a search without --regex finds its text at any place of a line
of any length. A --regex search reads a line above 16 KiB (a minified bundle) in pieces: a match of up to
4096 bytes is found at any place of the line, and a line whose only matches are longer can be missed.
Without --project, a search of --package PKG that the index of store builds cannot answer (no build of
PKG in it, code search unavailable, or code search not enabled for the account) prints one more next:
line with the project search, when PKG is an app of one of your projects.
EOF
}

help_code_file() {
  cat <<'EOF'
citt code-file PACKAGE PATH [--lines A-B] [--build-id ID] [--corpus C] [--json] [--out FILE]
citt code-file PACKAGE PATH --project NAME [--lines A-B] [--json] [--out FILE]

Print a file of an indexed app build with its line numbers. PACKAGE and PATH are those of a
citt code-search row. Without --build-id the latest build of the package that has the file is read,
and the other builds with the file are listed.
  --lines A-B    print the lines A to B only (1 or more, A not above B)
  --build-id ID  read the file of this build (64-hex id, as in the footer or in code-search --json)
  --corpus C     the corpus of the file: java resource manifest string asset native js hermes dart
  --out FILE     write the lines to FILE without line numbers; an answer cut at the size limit of one
                 request is continued until the range ends
  --             ends the options: a PATH that starts with - goes after it
The output ends with labelled lines:
  file: PATH (build ID), lines A-B of T
  complete: yes   or   complete: yes (the requested lines)   or   complete: no (<reason>)
  next: <the command of the range that follows>
complete: is about the lines asked for. complete: yes: the whole file was printed. complete: yes (the
requested lines): --lines A-B was printed in full and is a part of the file (T is the number of lines
of the file); when lines follow, next: is the command of the next range of the same length.
complete: no means the answer was cut at the size limit of one request; run the next: command for
the lines that follow (exit 0). A cut with no following range exits 12. An unknown file prints the
reason and the search that lists the paths of the app (exit 4). A server without the file read prints
that and a next action (exit 8). --json prints the service body. Needs the code_search entitlement on
the account.

With --project NAME (or --project-id N) the file is read from the build that PACKAGE has in that
project, an uploaded build included; PATH is the path of a citt code-search --project row. No
code_search entitlement is needed. --build-id and --corpus are ignored. The footer is
  file: PATH (PACKAGE), lines A-B of T
  complete: yes   or   complete: yes (the requested lines)
  next: <the command of the range that follows, with --project>
--json prints one document: package, path, first_line, lines, total_lines. A path with no file prints
the search that lists the paths of the app (exit 4); code that is not prepared yet prints the search
that prepares it (exit 5); a file above the size of one read (32 MiB) prints the export that has it
(exit 7).
EOF
}

# --- customer post-capture scripts (NP-1908, NP-1909) ------------------------------------------

help_scripts() {
  cat <<'HELP'
citt scripts (--project NAME | --project-id N) [--name NAME] [--json]

The script versions of a project: name, version, status, image state (none, building, ready,
failed), whether the version rebuilt its image (build/ changed) or reused the previous one,
when it was pushed, and which version is active. --name lists one script's versions.
HELP
}

help_script_push() {
  cat <<'HELP'
citt script-push DIR (--project NAME | --project-id N) --name NAME [--activate] [--timeout SEC] [--json]

Checks, packs and uploads the script folder DIR as the next version of NAME in the project.
DIR holds citt-script.json (schema citt.script.v1), build/Dockerfile with the files it copies,
and the entrypoint and other files anywhere outside build/. The script runs once per session of
a capture run: its input folder /work/run-output holds that session's files and analysis/
(read-only), its output folder is /work/script-outputs, and it reads CITT_RUN_OUTPUT,
CITT_SCRIPT_OUTPUTS, CITT_RUN_KEY, CITT_SESSION and CITT_SCRIPT_RUN_ID. No secret is offered:
reference data and decryption code ship in the bundle.
Refused before the upload, with the path and the fix (exit 7): symbolic or hard links, FIFOs,
sockets and devices, a folder that is itself a link, names with a backslash or a control
character, names over 255 bytes or paths over 1024, names equal ignoring letter case, more than
10,000 entries, 2 GiB unpacked or 256 MiB packed, a missing manifest or build/Dockerfile, a
manifest with a secrets key.
The archive is a tar.gz with owner 0:0, time 0 and modes 0644 or 0755, so the same folder gives
the same archive. The answer names the version, whether the image is rebuilt or reused, the
image state, the service's warnings, limits lowered to the ceiling, and the next command. A refusal by the service prints the reason code, the path and the fix (exit 7).
NAME takes lowercase letters, digits, dot, underscore and hyphen, starts with a letter or digit,
at most 64 characters.
  --activate   also make this version the project's active version
  --timeout    seconds to wait for the service's check of the bundle (default 540), then exit 12
               with a re-run line that registers the uploaded bundle without uploading it again
HELP
}

help_script_activate() {
  cat <<'HELP'
citt script-activate NAME@VERSION (--project NAME | --project-id N) [--pending] [--json]

Makes NAME@VERSION the project's active script: it runs once after each capture run booked in
the project from now on, against the run's files.
  --pending   also re-point runs booked earlier whose script run has not started
HELP
}

help_script_deactivate() {
  cat <<'HELP'
citt script-deactivate (--project NAME | --project-id N) [--json]

Clears the project's active script: capture runs booked from now on run no script.
HELP
}

help_script_build() {
  cat <<'HELP'
citt script-build NAME@VERSION (--project NAME | --project-id N) [--timeout SEC] [--no-wait] [--json]

Builds the image of NAME@VERSION as a build-only job and follows it every 15 s: image_ready
(exit 0) with the activation command, or the build failure with the build log written to
./script-run-ID-build.log (exit 13). After --timeout (default 540) it exits 12 with
re-run: citt script-status --script-run ID --watch.
  --no-wait   print the job and return
HELP
}

help_script_egress() {
  cat <<'HELP'
citt script-egress (--project NAME | --project-id N) [--json]

The hosts an image build of the project can reach through our proxy: the list every project has
and the additions for this project with their reason. The script run itself has no network.
HELP
}

help_script_status() {
  cat <<'HELP'
citt script-status (RUN [--session S] | --script-run ID) [--watch] [--timeout SEC] [--json]

A script runs once per session of a capture run: its input is that session's folder and its
output one folder per session. citt script-status RUN prints the run's counts per status and one
line per session (session folder, status, the plain sentence and the next command); --json
prints the whole set. --session S (a session folder such as s0001_2026-10-11T2044Z) or
--script-run ID (such as an image build) prints one script run: its state and reason, the queue
position and estimated start in local time while queued, the output size and sha256 once stored,
the evidence and the next command.
Exit 0 while a script run is still open or when all succeeded, 13 for failed, timed_out or skipped
on the script's side, 8 for failed on our side (service_error), 14 for cancelled.
  --watch     poll every 15 s and print each change until every script run of the run (or the one
              named) ends; after --timeout (default 540) exit 12 with the re-run line
HELP
}

help_script_logs() {
  cat <<'HELP'
citt script-logs (RUN [--session S] | --script-run ID) --stream build|run [--out FILE]

Writes the build or run log of one session's script run to FILE (default
./<run_key>-<session>-<stream>.log, or ./script-run-ID-<stream>.log for an image build) and prints
only the path: log text is the script's own output and is never printed to the terminal. A run of
more than one session needs --session S (see: citt script-status RUN).
HELP
}

help_script_pull() {
  cat <<'HELP'
citt script-pull (RUN [--session S] | --script-run ID) [--dir DIR] [--json]

Downloads the output archive of each succeeded session's script run of RUN and unpacks it into
DIR/<run_key>/<session>/script-outputs/<name>@<version>/ (DIR defaults to the current folder),
beside the session folders citt capture-sync writes. --session S pulls one session, --script-run
ID one script run. A session without output is listed with its status and next command; the exit
is 0 when every session with a script run was pulled and 5 when one has no output. Each download
resumes from its .part file, uses the storage link when its host is canitrustthat.com and the
service otherwise, and is checked against the sha256 recorded when the output was stored (exit
11 on a difference). Before anything is unpacked, every member must be a regular file or folder
with a plain relative name (exit 11 otherwise); files are unpacked with your user as owner and
without setuid bits. A second pull of the same output prints the folder and downloads nothing.
A session whose run key or session name is not a plain folder name ([A-Za-z0-9._-], not . or ..)
is listed and not pulled; the other sessions are still pulled and the exit is 11.
HELP
}

help_script_run() {
  cat <<'HELP'
citt script-run RUN --script NAME@VERSION [--session S] [--project NAME | --project-id N] [--json]

Runs NAME@VERSION once for each session of capture run RUN that has no script run yet (or for
session S only: its folder name, such as s0002_2026-11-20T1724Z, or its key, such as s0002),
such as a run booked before the script was active. Each session's script run
starts once that session is stored and analysed; the run's end is not awaited. A session that
has one keeps it and nothing new is created. The project is the run's project unless given.
HELP
}

help_campaign() {
  cat <<'TXT'
citt campaign draft --name NAME (--project P | --project-id N) (--apps A,B | --apps-file FILE) --phones LIST
                    --goal TEXT --duration S --split S (--exit-state ST | --country CC) [--age N]
                    [--tracking allow|refuse] [--template FIELD=VALUE]... [--look-for KIND:VALUE]...
                    [--arm NAME[=REFERRER]]... [--arms-file FILE]
                    [--set-pref FILE.xml:KEY=TYPE:VALUE]...
                    [--rerun-states CSV] [--page-size N] [--platform android|ios]
                    (--deadline TIME | --run-until-stopped) [--zone IANA] --out FILE
citt campaign check FILE
citt campaign create FILE [--start-now [--wait-first] [--timeout S]] [--idempotency-key K]
citt campaign list [--project NAME | --project-id N] [--state STATE]
citt campaign show ID [--app PACKAGE]
citt campaign pause|resume ID
citt campaign stop ID [--now]
citt campaign edit ID [--deadline TIME [--zone IANA] | --run-until-stopped] [--phones LIST]
                      [--rerun-states CSV] [--template FIELD=VALUE]... [--goal TEXT]
                      [--arm NAME[=REFERRER]]... [--remove-arm NAME]...
citt campaign app restore|hold ID PACKAGE
citt campaign review-run ID RUN
citt campaign report ID [--wait] [--timeout S]
citt campaign pull ID [--hits-only] [--out DIR] [--groups G] [--ad-events]
citt campaign watch ID [--timeout S]

A campaign runs apps on lab phones with the capture template until a deadline: CITT plans which
apps run on which phones, books the runs, reviews each run when it ends, books more runs where
more data answers the goal and drops apps it judges done, with the reason of every step in the
campaign report. Your computer can be off meanwhile.
  draft       writes the spec FILE from the flags; exit 2 lists each missing required field.
              --duration and --split take seconds, 30m, 2h or 1d; --split is one of 5m, 15m,
              30m, 1h, 2h, 3h, 6h; --exit-state (or --state) is the US exit state, which a US exit
              needs; --country is an exit country outside the US; --age (5 to 99)
              and --tracking set the profile of the runs (default: the project's last run);
              --template sets any other run option (navigator=independent, help_wait_s=600);
              --deadline is a time with its UTC offset; --zone defaults to this computer's zone
  arms        one campaign compares several setups of the same apps: CITT books every arm of every
              app, and the report has one row per app and arm. --arm NAME adds an arm without a
              referrer (the control arm: its runs install the stored build); --arm NAME=REFERRER
              adds an arm whose runs install the app from the Play Store with that install
              referrer, the decoded value of a Play link's referrer parameter (everything after
              the first = is the referrer, as typed); --arms-file FILE has one arm per line in the
              same forms, with a note after a tab. A campaign takes at most 20 arms; a name has 1
              to 40 letters, digits, underscore, dot and hyphen. A referrer arm runs Android apps
              only and installs the version the Play Store serves that day. One referrer per app:
              list the apps as Play links in --apps-file (one per line) and add --arm NAME=@app,
              the arm whose runs use each app's own referrer. --template install_referrer=...
              exits 2: use --arm. Example, 4 apps and 5 arms, 20 runs or more:
                --arm R0_stored_build --arm 'R1_play_organic=utm_source=google-play&utm_medium=organic'
                --arm 'R2_google_ads=utm_source=google&utm_medium=cpc' ...
              --set-pref FILE.xml:KEY=TYPE:VALUE (the form of citt capture-start, repeatable)
              writes app preferences before the app starts in every run of the campaign
  apps        To run an uploaded build in a campaign, submit the file to the campaign's project
              first (citt submit FILE --project NAME), then name its package id in the campaign.
  check       the spec as CITT reads it: refusals with reason, evidence and next action (exit 7),
              the phones with their status, the latest start of a run, the device hours and
              the profile (age, tracking) the runs take; with arms the line Arms: N (names);
              runs: R or more; device hours needed: H of A available
  create      creates the campaign (exit 3 not enabled for the account, 5 name taken, 7 refused);
              --start-now starts it (or queues it behind your running campaigns); --wait-first
              then waits for the first plan and the first run review and prints the report so far
  show        state, next action, phones (idle ones now), app counts, what the last plan call
              booked (or why it booked nothing), what waits and the phone time while running;
              --app adds one app's state, waves and runs with each decision and its reason;
              the arms of the spec with their referrers, the arms of each wave, the arm of each run
  pause       a paused campaign keeps its slot; resume starts it again at once
  resume      starts a draft or a paused campaign, or a campaign that ended as finished with apps
              left; prints running, or queued with its place in the queue
  stop        exit 14; frees the campaign's slot; runs in flight end as they do, --now stops
              them too
  edit        writes a new spec version; template edits apply to later bookings; FIELD= removes
              a template field; --arm adds an arm and --remove-arm NAME takes one out (the setup
              of an arm name stays the same for the whole campaign)
  app         restore a dropped, refused or held app, or hold one (no new runs of it)
  review-run  reviews an ended run again
  report      the campaign report in Markdown, live while the campaign runs; --wait waits until
              it is final (exit 12 after --timeout, default 540 s, with the re-run line); with
              arms, then the table PACKAGE ARM RUNS ENDED ADS HITS VERDICT, one row per app and arm
  pull        writes campaign.json, decisions.jsonl and report.md into DIR (default
              ./citt-campaigns/ID), then syncs the runs into DIR/runs with citt capture-sync
              (--hits-only: the runs of apps with a hit); exit codes as capture-sync.
              --ad-events writes ad-events.jsonl.gz beside the three files (a header line, one
              line per run, one line per ad, for matching against ad platform reports) and
              syncs no run; it takes no --hits-only or --groups; exit 11 when the file fails
              its check
  watch       prints state changes and decisions with their reasons once each; exit 0 when the
              campaign is done, 12 after --timeout (default 540 s) with the re-run line
Every subcommand takes --json.
TXT
}

# TASK-1948. The name of the list product is CITT_LIST_NAME of lib/cmd-list.sh, which the dispatcher loads for this command.
help_list() {
  cat <<EOF
citt list --profile low|medium|high --platform android|ios [--list-version N]
          [(--project NAME | --project-id N) [--csv] [--format FORMAT]... [--out DIR]
           [--export-id N] [--timeout SEC]] [--wait SEC] [--generation-id N] [--json]

Reads a stored list of apps: the ${CITT_LIST_NAME:-list} of one profile and one platform. Without
--list-version the newest list is read, and the service stores a new version first when its
stored inputs changed; the service generates it in the background and the command waits for
it; --list-version N reads that stored version. Prints the list id, the
version, the generation time, the row count, the rows per list_state (pass, fail,
not_captured, not_assessed) and the column names. Needs lists enabled for the account.
  --json     the whole list as one JSON object: list_id, profile, platform, list_version,
             list_generated_at, row_count, rows_sha256, product_name, certificate_name and rows
             (every row with its 37 columns); with --csv or --format also files
  --csv      write the CSV of the list (one row per app, the 37 columns) to <out>/lists/
  --format   write the file of one ad platform, with the passing apps only; give it once per
             format: dv360, google-ads, meta, ttd, xandr
  --out DIR  the folder of the files; the default is ./citt-exports/<project>
  --wait SEC the longest wait for a list that is generating (default 900); the command then
             exits 12 with a re-run line that has --generation-id N
The files come from a list export of a project, so --csv and --format need --project or
--project-id. The zip hash, every entry name and every file hash are checked before a file is
written; a failed check exits 11 and leaves no file. After --timeout seconds (default 540) the
command exits 12 with a re-run line that has --list-version and --export-id.
To score a placement report against a list: citt score-placements FILE --profile P.
EOF
}

help_score_placements() {
  cat <<'EOF'
citt score-placements FILE --profile low|medium|high [--platform android|ios] [--list-version N]
                      [--id-column HEADER] [--impressions-column HEADER] [--spend-column HEADER]
                      [--queue] [--out DIR] [--force] [--json]

Scores a placement report of an ad platform against a stored list. FILE is a CSV file with a
header line, UTF-8, at most 2 MiB per request: one row per placement with the app identifier
(a package name, a store link, a Google Ads placement, an App Store number or a bundle id) and,
when the report has them, impressions and spend. The text of FILE is sent in one request; the
service reads its columns and answers each row with the app's state on the list.
Writes 2 files into <out> (default: <FILE without its extension>.scored beside FILE):
  scored.csv    the rows of FILE with 11 added columns: platform, identifier, identifier_form,
                the 6 dimension results, fail_reasons and list_state (pass, fail, not_assessed,
                not_captured, not_in_universe)
  summary.json  rows, apps, impressions, the apps, impressions and share per state and per
                failing dimension, the top failing apps with their reasons, list_id,
                list_version, profile and queue (with would_queue)
and prints the summary. An existing scored.csv or summary.json is kept unless --force is given.
  --platform           the platform of the list (android when absent) and of identifiers that
                       fit both platforms
  --list-version N     a stored version of the list; the newest one when absent. A list is stored
                       by citt list --profile P --platform X
  --id-column, --impressions-column, --spend-column
                       the header of a column, when the service does not find it by its name; no
                       column is read as spend unless --spend-column names it
  --queue              asks the service to capture the apps of the report that have no capture.
                       The option is switched on per account; the service refuses it for every
                       other account (exit 3)
Needs lists enabled for the account. A larger report is split into files below 2 MiB, each with
the header line, and each file is scored by its own run.
EOF
}

help_credentials() {
  cat <<'EOF'
citt credentials add NAME [--description TEXT] [--from-env VAR] [--json]
citt credentials list [--json]
citt credentials replace NAME [--description TEXT] [--from-env VAR] [--json]
citt credentials delete NAME [--json]

Saved sign-in values (a user name, a password) that a capture session may type into the app under
test, so a session can sign in to an account of yours. A credential is one name and one value;
save a user name and a password as two, such as NETFLIX_USER and NETFLIX_PASSWORD.
  add       saves the value under NAME (1 to 100 characters, your choice); a name you already have
            exits 5: use replace
  list      prints each name with its description and the times it was added, last replaced and
            last used by a session; no value is printed, by this or any other command
  replace   saves a new value under NAME; sessions that start after it get the new value
  delete    removes NAME; a running session keeps it until it ends
  --description TEXT  a note for you and for the session, such as "the account email"; never
            write the value in it
  --from-env VAR  reads the value from the environment variable VAR
The value is given in one of three ways and never as an argument: typed at the hidden prompt
(run the command in your own terminal; nothing is shown while you type), piped on stdin
(one line break at the end is dropped), or with --from-env VAR. A value has 1 to 400 bytes.
The value is sealed on this machine with openssl before it is sent; it is opened only on the lab
phone side while a session of yours runs, and no page or command shows it again. Sealing needs an
openssl with RSA-OAEP and SHA-256: OpenSSL 3. When the openssl on PATH cannot do it (the
LibreSSL openssl of macOS may not), the command stops and nothing is sent; install OpenSSL 3
(brew install openssl@3) and put its bin folder first on PATH.
Use a credential in a session with citt capture-start ... --goal TEXT --credential NAME
--credential-instruction "sign in with NETFLIX_USER and NETFLIX_PASSWORD".
Exit 4 when replace or delete names a credential you do not have; 5 when add names one you have.
EOF
}
