#!/usr/bin/env bash
# lib/cmd-capture.sh: citt capture-sync and citt captures (DESIGN-capture-data 2.5).
# capture-sync downloads completed capture sessions: the GET /capture-sessions feed from a
# changed_after cursor, then each session's file list, then each missing file from its presigned
# storage URL of GET /capture-runs/{id}/download-list (NP-579; up to 32 at once, no token sent) or,
# when presigned URLs are unavailable, through the authenticated API; both with Range resume and a
# sha256 check. Only <file>.part is ever incomplete; a final name exists
# only after its hash matches; the session marker is written last; the state file is renamed into
# place. --install-timer runs the same command from a systemd user timer or a launchd agent, which
# read the token where the plugin stores it (keyring or the 0600 file); no unit holds a token.
# jq programs are single-quoted on purpose (SC2016); a download worker keeps its own RESP and HDRS in
# its subshell (SC2030, SC2031); CODE is set by http() in common.sh (SC2153).
# shellcheck shell=bash disable=SC2034,SC2016,SC2030,SC2031,SC2153

# Layout 1 groups (the default of a layout 1 session); layout 2 groups are the archive names and analysis
# (LAYOUT-V2); a layout 2 session without --groups gets CS_GROUPS_V2_DEFAULT.
CS_GROUPS_ALL="analysis,network,data,video"
CS_GROUPS_V2="analysis,core,large-bodies,frames,video,raw"
CS_GROUPS_V2_DEFAULT="analysis,core"
CS_GROUP_ORDER="analysis network data core large-bodies frames video raw"
CS_SCHEMAS="run session event request ad bid citation app"
CS_RUN_FILES="README.md run.json citations.jsonl app.json"
CS_EPOCH="1970-01-01T00:00:00Z"
CS_OVERLAP_S=900
CS_MIN_EVERY=300
# Seconds before a failed session is tried again, by attempt: 15 min, 1 h, 4 h, then 24 h.
CS_BACKOFF="900 3600 14400 86400"
# NP-1340: a session whose requests got no answer (past the GET retry budget) is tried again by any sync 60 s on; the sync
# goes on with the next session or run and stops after CS_NET_STOP such failures in a row.
CS_NET_WAIT=60
CS_NET_STOP=3

# jq: `ts` turns an RFC 3339 UTC time (any fraction, Z or +00:00) into epoch seconds with the fraction.
CS_JQ_TS='def ts: if . == null or . == "" then 0 else
  (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601)
  + ((capture("\\.(?<f>[0-9]+)") | ("0." + .f) | tonumber) // 0) end;
def then_say($sep; $b): if $b == "" then . elif endswith(".") then . + " " + ($b[:1] | ascii_upcase) + $b[1:]
  + (if ($b | endswith(".")) then "" else "." end) else . + $sep + $b end;
# NP-2073: a value of a run'"'"'s stuck_on (a blocking kind of screen_progress, unchanged or off_app) in the words of the Stuck column
def stuck_kind: tostring as $k | {"permission_dialog": "permission dialog", "connection_error": "connection error", "consent_wall": "consent wall",
  "terms_privacy": "terms or privacy screen", "sign_in": "sign-in screen", "age_gate": "age question", "other_dialog": "dialog",
  "unchanged": "unchanged screen", "off_app": "another app or the home screen"}[$k] // ($k | gsub("_"; " "));'

# TASK-2038 (plan TASK-2027 2.5): `persistent_parts`, the words of a run's record on a persistent phone (RunSummary.persistent) in
# the order of the campaign report line; a null value, an empty list and a false flag print nothing. $ios (the run's platform is
# `ios`): the 3 install keys are Android only (D420), named once as not applicable in their place. Needs JQ_LT and $L.
CS_JQ_PERSIST='
def pin_end: [.server, .address] | map(strings | select(. != "")) | join(" ") | if . == "" then "an unrecorded server" else . end;
def asked: if type != "object" then empty elif .exit == "proxy" then "your proxy file"
  elif (.exit_state | type) == "string" then "exit state \(.exit_state)" elif (.exit_country | type) == "string" then "exit country \(.exit_country)"
  else empty end;
def persistent_parts($ios): if type != "object" then [] else
  ["persistent since \(.since | lt)",
   (if (.gaid | type) == "string" then "GAID \(.gaid)" + (if .gaid_reset == true then " (reset in this run)" else "" end)
    elif .gaid_reset == true then "GAID reset in this run" else empty end),
   ([.exit_server, .exit_address] | map(strings | select(. != "")) | if length > 0 then "exit " + join(" ") else empty end),
   ((.exit_repinned // []) | if type == "array" then .[] else empty end | select(type == "object")
     | "re-pinned \(.from | pin_end) to \(.to | pin_end)" + (if .at then " at \(.at | lt)" else "" end)
       + (if (.reason | type) == "string" and .reason != "" then " (\(.reason))" else "" end)),
   (.exit_requested | asked | "asked \(.)"),
   (if $ios then "evicted, apps installed and options not applied: not applicable on an iPhone" else
     ((.evicted // []) | if type == "array" and length > 0 then "evicted \(length): " + (map(.package | strings) | join(", ")) else empty end),
     (.apps_installed | numbers | if . == 1 then "1 app installed" else "\(.) apps installed" end) end),
   (if .install_kept == true then "install kept" else empty end),
   (if .version_differs == true then "version differs from the scanned build" else empty end),
   (if $ios then empty else (.options_not_applied // []) end | if type == "array" and length > 0 then "options not applied: " + (map(strings) | join(", ")) else empty end),
   (if .chrome_profile_kept == true then "Chrome profile kept" else empty end)] end;'

# --- small helpers -----------------------------------------------------------------

_cs_now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

_cs_size() {
  if [ -e "$1" ]; then wc -c <"$1" | tr -d ' '; else printf '0'; fi
}

# _cs_bytes N: 1234567 -> "1.2 MB" (decimal units).
_cs_bytes() {
  awk -v b="$1" 'BEGIN {
    if (b < 1000) printf "%d B", b
    else if (b < 1e6) printf "%.1f KB", b / 1e3
    else if (b < 1e9) printf "%.1f MB", b / 1e6
    else if (b < 1e12) printf "%.1f GB", b / 1e9
    else printf "%.1f TB", b / 1e12 }'
}

# _cs_dur SECONDS: "45 s", "12 min", "3 h 5 min".
_cs_dur() {
  local s="$1"
  if [ "$s" -lt 60 ]; then
    printf '%s s' "$s"
  elif [ "$s" -lt 3600 ]; then
    printf '%s min' "$((s / 60))"
  elif [ $(((s % 3600) / 60)) -eq 0 ]; then
    printf '%s h' "$((s / 3600))"
  else
    printf '%s h %s min' "$((s / 3600))" "$(((s % 3600) / 60))"
  fi
}

# _cs_n N ONE MANY: "1 file", "3 files".
_cs_n() { if [ "$1" = 1 ]; then printf '1 %s' "$2"; else printf '%s %s' "$1" "$3"; fi; }

# _cs_every TEXT: seconds of "15m", "1h", "900s"; empty when malformed.
_cs_every() {
  case "$1" in
    *s) is_uint "${1%s}" && printf '%s' "${1%s}" ;;
    *m) is_uint "${1%m}" && printf '%s' "$((${1%m} * 60))" ;;
    *h) is_uint "${1%h}" && printf '%s' "$((${1%h} * 3600))" ;;
  esac
  return 0
}

# _cs_minus_overlap TIME: TIME minus 15 minutes, whole seconds, RFC 3339.
_cs_minus_overlap() {
  jq -rn --arg t "$1" --argjson o "$CS_OVERLAP_S" "$CS_JQ_TS"' $t | ts | floor - $o | if . < 0 then 0 else . end | todateiso8601'
}

# _cs_later A B: true when time A is after time B.
_cs_later() {
  jq -en --arg a "$1" --arg b "$2" "$CS_JQ_TS"' ($a | ts) > ($b | ts)' >/dev/null 2>&1
}

_cs_str_sha() {
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -d' ' -f1
  else
    printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1
  fi
}

# _cs_segment NAME: true when NAME is one safe path segment (a run key or a session folder).
_cs_segment() {
  case "$1" in '' | . | .. | */* | *\\* | .citt-sync) return 1 ;; esac
  return 0
}

# _cs_unsafe PATH: true when PATH is absolute, empty, starts with "-" (tar -T reads "-C DIR" as a directory change),
# has a backslash or a "", "." or ".." segment.
_cs_unsafe() {
  case "$1" in /* | -* | *\\* | '') return 0 ;; esac
  case "/$1/" in */../* | */./* | *//*) return 0 ;; esac
  return 1
}

# The plugin version: the copy's VERSION file, else the plugin manifest.
_cs_version() {
  if [ -f "$CITT_LIB/../VERSION" ]; then
    tr -d '\n' <"$CITT_LIB/../VERSION"
  else
    jq -r '.version // "unknown"' "$CITT_LIB/../../../../.claude-plugin/plugin.json" 2>/dev/null || printf 'unknown'
  fi
}

# --- arguments -----------------------------------------------------------------------

CS_DIR=""
CS_META=""
CS_GROUPS="$CS_GROUPS_ALL"
# 1 when --groups was given; CS_EG the groups of the session being synced (CS_GROUPS within its layout).
CS_GROUPS_SET=0
CS_EG=""
# 0 with --no-unpack: layout 2 archives stay in the session folder as downloaded.
CS_UNPACK=1
CS_SINCE=""
# Files downloaded at once: empty for the default of the path (8 presigned, 2 through the API).
CS_PARALLEL=""
# presigned (the default, with the API as the fallback) or api (--via api).
CS_VIA=presigned
# 1 when --via was given, so a timer or cron line repeats it (CITT_CAPTURE_VIA is not repeated).
CS_VIA_OPT=0
CS_PAR_MAX=32
CS_API_PAR_MAX=4
# Seconds before expires_at when a presigned list is fetched again.
CS_EXPIRY_MARGIN=300
CS_RATE=""
CS_DRY=0
CS_VERIFY=0
CS_SCRIPTS=0 # NP-1952: --scripts also downloads each synced run's script outputs (citt script-pull)
CS_EVERY=""
CS_PROJECTS=""
CS_RUNS=""
CS_PIDS=""
CS_RIDS=""
CS_FILTER_Q=""
# --exclude patterns, one per line, sorted and de-duplicated; CS_EXCL_JSON is the same list as JSON.
CS_EXCLUDES=""
CS_EXCL_JSON="[]"
# --session ids as given, sorted; CS_SIDS and CS_SRIDS the resolved session ids and their runs.
CS_SESSIONS=""
CS_SIDS=""
CS_SRIDS=""

# _cs_norm_groups LIST: the groups of both layouts in canonical order (manifest left out); empty when one is unknown.
_cs_norm_groups() {
  local g out=""
  for g in $(printf '%s' "$1" | tr ',' ' '); do
    case " $CS_GROUP_ORDER manifest " in *" $g "*) ;; *) return 0 ;; esac
  done
  for g in $CS_GROUP_ORDER; do
    case ",$1," in *",$g,"*) out="$out${out:+,}$g" ;; esac
  done
  printf '%s' "$out"
}

# _cs_groups_of LAYOUT: the groups a session of LAYOUT gets: --groups within its layout, else its default.
_cs_groups_of() {
  local all="$CS_GROUPS_ALL" g out=""
  if [ "$1" = 2 ]; then
    all="$CS_GROUPS_V2"
    if [ "$CS_GROUPS_SET" = 0 ]; then
      printf '%s' "$CS_GROUPS_V2_DEFAULT"
      return 0
    fi
  fi
  for g in $(printf '%s' "$CS_GROUPS" | tr ',' ' '); do
    case ",$all," in *",$g,"*) out="$out${out:+,}$g" ;; esac
  done
  printf '%s' "$out"
}

# _cs_excluded REL: true when REL matches one --exclude glob (* also matches /).
_cs_excluded() {
  local x
  while IFS= read -r x; do
    [ -n "$x" ] || continue
    # shellcheck disable=SC2254
    case "$1" in $x) return 0 ;; esac
  done <<EOF
$CS_EXCLUDES
EOF
  return 1
}

# _cs_since TEXT: an RFC 3339 time for a date or a UTC time; empty when malformed.
_cs_since() {
  if printf '%s' "$1" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'; then
    printf '%sT00:00:00Z' "$1"
  elif printf '%s' "$1" | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'; then
    printf '%s' "$1"
  fi
}

# _cs_args: the options of this sync as one word per line, for a timer, cron or --watch.
_cs_args() {
  local v
  printf -- '--dir\n%s\n' "$CS_DIR"
  [ "$CS_GROUPS_SET" = 0 ] || printf -- '--groups\n%s\n' "$CS_GROUPS"
  [ "$CS_UNPACK" = 1 ] || printf -- '--no-unpack\n'
  while IFS= read -r v; do [ -z "$v" ] || printf -- '--project\n%s\n' "$v"; done <<EOF
$CS_PROJECTS
EOF
  while IFS= read -r v; do [ -z "$v" ] || printf -- '--run\n%s\n' "$v"; done <<EOF
$CS_RUNS
EOF
  while IFS= read -r v; do [ -z "$v" ] || printf -- '--session\n%s\n' "$v"; done <<EOF
$CS_SESSIONS
EOF
  while IFS= read -r v; do [ -z "$v" ] || printf -- '--exclude\n%s\n' "$v"; done <<EOF
$CS_EXCLUDES
EOF
  [ -z "$CS_PARALLEL" ] || printf -- '--parallel\n%s\n' "$CS_PARALLEL"
  [ "$CS_VIA_OPT" = 0 ] || printf -- '--via\n%s\n' "$CS_VIA"
  [ -z "$CS_RATE" ] || printf -- '--limit-rate\n%s\n' "$CS_RATE"
  [ -z "$CS_SINCE" ] || printf -- '--since\n%s\n' "$CS_SINCE"
}

cmd_capture_sync() {
  local mode=sync dir="${CITT_CAPTURE_DIR:-./citt-captures}" groups="$CS_GROUPS_ALL" every="" since="" g
  CS_VIA="${CITT_CAPTURE_VIA:-presigned}"
  CITT_CMD="citt capture-sync"
  while [ $# -gt 0 ]; do
    case "$1" in
      --dir)
        need_value "$1" $#
        dir="$2"
        shift
        ;;
      --project)
        need_value "$1" $#
        CS_PROJECTS="$CS_PROJECTS$2"$'\n'
        shift
        ;;
      --run)
        need_value "$1" $#
        CS_RUNS="$CS_RUNS$2"$'\n'
        shift
        ;;
      --session)
        need_value "$1" $#
        _cs_segment "$2" || usage_error "--session takes a session id, key or folder such as 8, s0002 or s0002_2026-10-12T1830Z, got: $2"
        CS_SESSIONS="$CS_SESSIONS$2"$'\n'
        shift
        ;;
      --groups)
        need_value "$1" $#
        groups="$2"
        CS_GROUPS_SET=1
        shift
        ;;
      --no-unpack) CS_UNPACK=0 ;;
      --exclude)
        need_value "$1" $#
        [ -n "$2" ] || usage_error "--exclude takes a glob such as network/flows.mitm or 'frames/*'"
        CS_EXCLUDES="$CS_EXCLUDES$2"$'\n'
        shift
        ;;
      --since)
        need_value "$1" $#
        since="$2"
        shift
        ;;
      --parallel)
        need_value "$1" $#
        CS_PARALLEL="$2"
        shift
        ;;
      --via)
        need_value "$1" $#
        CS_VIA="$2"
        CS_VIA_OPT=1
        shift
        ;;
      --limit-rate)
        need_value "$1" $#
        CS_RATE="$2"
        shift
        ;;
      --every)
        need_value "$1" $#
        every="$2"
        shift
        ;;
      --dry-run) CS_DRY=1 ;;
      --verify) CS_VERIFY=1 ;;
      --scripts) CS_SCRIPTS=1 ;;
      --watch | --install-timer | --uninstall-timer | --status | --print-cron)
        [ "$mode" = sync ] || usage_error "use one of --watch, --install-timer, --uninstall-timer, --status and --print-cron"
        mode="${1#--}"
        ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_capture_sync
        exit 0
        ;;
      *) usage_error "unknown option $1" ;;
    esac
    shift
  done
  [ -n "$dir" ] || usage_error "--dir needs a folder"
  CS_GROUPS="$(_cs_norm_groups "$groups")"
  CS_EXCLUDES="$(printf '%s' "$CS_EXCLUDES" | LC_ALL=C sort -u)"
  CS_SESSIONS="$(printf '%s' "$CS_SESSIONS" | LC_ALL=C sort -u)"
  CS_EXCL_JSON="$(jq -nc --arg x "$CS_EXCLUDES" '$x | split("\n") | map(select(. != "")) | unique')"
  case ",$groups," in *,manifest,*) CS_GROUPS="" ;; esac
  [ -n "$CS_GROUPS" ] || usage_error "--groups takes a comma list of analysis, network, data, video (layout 1 sessions) and core, large-bodies, frames, video, raw, analysis (layout 2 sessions), got: $groups"
  if [ -n "$CS_PARALLEL" ] && { ! is_uint "$CS_PARALLEL" || [ "$CS_PARALLEL" -lt 1 ] || [ "$CS_PARALLEL" -gt "$CS_PAR_MAX" ]; }; then
    usage_error "--parallel takes 1 to $CS_PAR_MAX (at most $CS_API_PAR_MAX through the API), got: $CS_PARALLEL"
  fi
  case "$CS_VIA" in presigned | api) ;; *) usage_error "--via takes presigned or api, got: $CS_VIA" ;; esac
  if [ -n "$CS_RATE" ] && ! printf '%s' "$CS_RATE" | grep -qE '^[0-9]+[kKmMgG]?$'; then
    usage_error "--limit-rate takes bytes per second such as 500k or 2M, got: $CS_RATE"
  fi
  if [ -n "$since" ]; then
    CS_SINCE="$(_cs_since "$since")"
    [ -n "$CS_SINCE" ] || usage_error "--since takes a date (2026-10-01) or a UTC time (2026-10-01T08:00:00Z), got: $since"
  fi
  if [ -n "$every" ]; then
    case "$mode" in watch | install-timer | print-cron) ;; *) usage_error "--every goes with --watch, --install-timer or --print-cron" ;; esac
    CS_EVERY="$(_cs_every "$every")"
    [ -n "$CS_EVERY" ] || usage_error "--every takes a duration such as 15m or 1h, got: $every"
    [ "$CS_EVERY" -ge "$CS_MIN_EVERY" ] || usage_error "--every is 5 minutes at least, got: $every"
  fi
  CS_EVERY="${CS_EVERY:-900}"
  if [ "$mode" != sync ] && { [ "$CS_DRY" = 1 ] || [ "$CS_VERIFY" = 1 ]; }; then
    usage_error "--dry-run and --verify go with a plain sync"
  fi
  case "$dir" in /*) ;; *) dir="$PWD/${dir#./}" ;; esac
  [ ! -d "$dir" ] || dir="$(cd "$dir" && pwd)"
  CS_DIR="${dir%/}"
  CS_META="$CS_DIR/.citt-sync"
  g="$CS_RATE"
  [ -z "$g" ] || HTTP_EXTRA_ARGS="--limit-rate"$'\n'"$g"
  case "$mode" in
    sync) _cs_sync ;;
    status) _cs_status ;;
    install-timer) _cs_install ;;
    uninstall-timer) _cs_uninstall ;;
    print-cron) _cs_cron ;;
    watch) _cs_watch ;;
  esac
}

# --- lock ----------------------------------------------------------------------------

CS_LOCKDIR=""

_cs_unlock() {
  [ -z "$CS_LOCKDIR" ] || rm -rf "$CS_LOCKDIR" 2>/dev/null || true
}

# _cs_lock: flock on <meta>/lock where flock exists, else a mkdir lock with a pid file whose
# process is checked; false when another sync holds it.
_cs_lock() {
  if command -v flock >/dev/null 2>&1 && ! { [ "${CITT_TEST_MODE:-}" = 1 ] && [ "${CITT_SYNC_NO_FLOCK:-}" = 1 ]; }; then
    exec 9>>"$CS_META/lock" || die 1 "cannot open $CS_META/lock"
    flock -n 9
    return
  fi
  local d="$CS_META/lock.d" p
  if ! mkdir "$d" 2>/dev/null; then
    p="$(cat "$d/pid" 2>/dev/null)"
    if is_uint "$p"; then
      kill -0 "$p" 2>/dev/null && return 1
    elif [ -z "$(find "$d" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
      return 1
    fi
    rm -rf "$d"
    mkdir "$d" 2>/dev/null || return 1
  fi
  printf '%s' "$$" >"$d/pid"
  CS_LOCKDIR="$d"
  trap '_cs_unlock; _citt_cleanup' EXIT
  return 0
}

# --- state ---------------------------------------------------------------------------

CS_ST=""

# _cs_state_load: the state into a private working copy at $CS_ST (a fresh one when absent).
_cs_state_load() {
  CS_ST="$(tmpfile state.json)"
  if [ -s "$CS_META/state.json" ]; then
    jq -e 'type == "object"' "$CS_META/state.json" >/dev/null 2>&1 \
      || die 1 "$CS_META/state.json is not valid JSON; move it away to start a full sync"
    cp "$CS_META/state.json" "$CS_ST"
  else
    jq -n '{state_schema: 1, host: null, account: null, filters: null, high_water: null, runs_high_water: null,
      sessions: {}, runs: {}, failures: {}}' >"$CS_ST"
  fi
}

# _cs_st FILTER [jq args...]: applies a jq filter to the working copy.
_cs_st() {
  local f="$1"
  shift
  jq "$@" "$f" "$CS_ST" >"$CS_ST.new" || die 1 "cannot update the sync state"
  mv -f "$CS_ST.new" "$CS_ST"
}

# _cs_save: the working copy renamed into place (never in a dry run).
_cs_save() {
  [ "$CS_DRY" = 1 ] && return 0
  if ! { cp "$CS_ST" "$CS_META/state.json.tmp" && mv -f "$CS_META/state.json.tmp" "$CS_META/state.json"; }; then
    die 1 "cannot write $CS_META/state.json"
  fi
}

# --- filters -------------------------------------------------------------------------

# _cs_resolve_projects: CS_PIDS from CS_PROJECTS (ids as given, names through GET /projects).
_cs_resolve_projects() {
  local p ids listed=0 list
  list="$(tmpfile projects.json)"
  CS_PIDS=""
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if is_uint "$p"; then
      CS_PIDS="$CS_PIDS$p"$'\n'
      continue
    fi
    if [ "$listed" = 0 ]; then
      call GET "$CITT_V1/projects"
      cp "$RESP" "$list"
      listed=1
    fi
    ids="$(jq -r --arg n "$p" '[.projects[] | select(.name == $n) | .project_id] | map(tostring) | join(" ")' "$list")" \
      || die 1 "unexpected response from the server"
    case "$ids" in
      '') die 4 "no project named \"$p\" among your projects" ;;
      *' '*) die 5 "several projects named \"$p\": ids $(printf '%s' "$ids" | sed 's/ /, /g'); give the id with --project" ;;
    esac
    CS_PIDS="$CS_PIDS$ids"$'\n'
  done <<EOF
$CS_PROJECTS
EOF
  CS_PIDS="$(printf '%s' "$CS_PIDS" | sort -n -u)"
}

# _cs_pid_query: "&project_id=N" for each resolved project.
_cs_pid_query() {
  local p q=""
  for p in $CS_PIDS; do q="$q&project_id=$p"; done
  printf '%s' "$q"
}

# _cs_resolve_runs: CS_RIDS from CS_RUNS (ids as given, run keys through GET /capture-runs).
_cs_resolve_runs() {
  local r cursor id all
  all="$(tmpfile runs_all.jsonl)"
  CS_RIDS=""
  [ -n "$(printf '%s' "$CS_RUNS" | tr -d '\n')" ] || return 0
  if printf '%s' "$CS_RUNS" | grep -qv '^[0-9]*$'; then
    cursor=""
    while :; do
      call GET "$CITT_V1/capture-runs?limit=200$(_cs_pid_query)${cursor:+&cursor=$(urlenc "$cursor")}"
      jq -c '.runs[] | {experiment_id, run_key}' "$RESP" >>"$all" 2>/dev/null \
        || die 1 "unexpected response from the server"
      cursor="$(body_field '.next_cursor')"
      [ -n "$cursor" ] || break
    done
  fi
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    if is_uint "$r"; then
      CS_RIDS="$CS_RIDS$r"$'\n'
      continue
    fi
    id="$(jq -r --arg k "$r" 'select(.run_key == $k) | .experiment_id' "$all" | head -n1)"
    [ -n "$id" ] || die 4 "no capture run $r in your projects (see: citt captures)"
    CS_RIDS="$CS_RIDS$id"$'\n'
  done <<EOF
$CS_RUNS
EOF
  CS_RIDS="$(printf '%s' "$CS_RIDS" | sort -n -u)"
}

_cs_filters_json() {
  jq -nc --arg p "$CS_PIDS" --arg r "$CS_RIDS" --arg g "$CS_GROUPS" --argjson x "$CS_EXCL_JSON" --arg s "$CS_SESSIONS" --argjson u "$CS_UNPACK" \
    '{projects: ($p | split("\n") | map(select(. != "") | tonumber)), runs: ($r | split("\n") | map(select(. != "") | tonumber)), groups: $g, exclude: $x,
      sessions: ($s | split("\n") | map(select(. != "")))} + (if $u == 0 then {no_unpack: true} else {} end)'
}

# _cs_resolve_sessions FEED FROM_START: CS_SIDS and CS_SRIDS from CS_SESSIONS, matched by id, session key or folder
# against the feed rows, then the sessions and failures of the state, within --run. An id that matches
# nothing exits 4 when the feed was read from the start (else it has not changed since the last sync);
# a key of sessions in several runs exits 5.
_cs_resolve_sessions() {
  local feed="$1" full="$2" w n ids runs
  CS_SIDS=""
  CS_SRIDS=""
  while IFS=$'\t' read -r w n ids runs; do
    [ -n "$w" ] || continue
    case "$n" in
      0)
        [ "$full" = 0 ] || die 4 "no capture session $w in your projects$([ -z "$CS_RIDS" ] || printf ' in run %s' "$(printf '%s' "$CS_RIDS" | paste -sd, - | sed 's/,/, /g')")$([ -z "$CS_SINCE" ] || printf ' changed after %s' "$CS_SINCE") (see: citt captures)"
        ;;
      1)
        CS_SIDS="$CS_SIDS$ids"$'\n'
        CS_SRIDS="$CS_SRIDS$runs"$'\n'
        ;;
      *)
        die 5 "several sessions match $w: $(paste -d' ' <(printf '%s\n' "$ids" | tr ',' '\n') <(printf '%s\n' "$runs" | tr ',' '\n') | awk '{ printf "%s%s (run %s)", (NR > 1 ? ", " : ""), $1, $2 }'); give --run or the session id"
        ;;
    esac
  done < <(jq -r -n --slurpfile st "$CS_ST" --arg want "$CS_SESSIONS" --arg rids "$CS_RIDS" '
    ($want | split("\n") | map(select(. != ""))) as $want
    | ($rids | split("\n") | map(select(. != ""))) as $only
    | [inputs | {id: (.session_id | tostring), run: (.run_id | tostring), folder: (.folder // "")}]
      + [($st[0].sessions // {}) | to_entries[] | {id: .key, run: (.value.run_id | tostring), folder: (.value.folder // "")}]
      + [($st[0].failures // {}) | to_entries[] | {id: .key, run: (.value.run_id | tostring), folder: (.value.folder // "")}]
    | map(select(($only | length) == 0 or (.run as $r | $only | index($r)))) as $all
    | $want[] as $w
    | ($all | map(select(if ($w | test("^[0-9]+$")) then .id == $w
        else .folder == $w or (.folder | sub("_[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{4}Z$"; "")) == $w end))
      | unique_by(.id) | sort_by(.id | tonumber)) as $m
    | [$w, ($m | length), ($m | map(.id) | join(",")), ($m | map(.run) | join(","))] | @tsv' "$feed")
  CS_SIDS="$(printf '%s' "$CS_SIDS" | sort -n -u)"
  CS_SRIDS="$(printf '%s' "$CS_SRIDS" | grep -v '^null$' | sort -n -u)"
}

# --- downloads -----------------------------------------------------------------------

CS_FCODE=0
CS_FMSG=""
# NP-1340: curl's exit code, message and the failure class of a file that got no answer (CS_FCODE 9).
CS_FRC=""
CS_FREASON=""
CS_FCLASS=""
CS_FRETRIED=0

_cs_retry_after() {
  local ra
  if [ "${CITT_TEST_MODE:-}" = 1 ]; then
    printf '0'
    return
  fi
  ra="$(hdr Retry-After)"
  if is_uint "$ra" && [ "$ra" -le 300 ]; then printf '%s' "$ra"; else printf '5'; fi
}

# --- presigned lists (NP-579) ----------------------------------------------------------
# A session's presigned list is kept in $_CITT_TMP: dl.SID (rel, size, sha256, url per line), dlexp.SID
# (expires_at in epoch seconds), dlat.SID (when it was fetched), dlgen.SID (a counter raised by every
# refresh) and dlmeta.SID (run id, run key and folder). The s3down.SID directory marks a session whose
# remaining files go through the API; its creator prints the one line for the session. Workers refresh it under the dlock.SID directory, so one expiry refreshes the
# list once for every worker of the session.

CS_DL_MSG=""

# _cs_dlist_get SESSION RUN_ID RUN_KEY FOLDER: GET /capture-runs/RUN/download-list?sessions=SESSION into
# dl.SESSION and dlexp.SESSION. Returns 0 on a list, 1 when presigned URLs are unavailable (CS_DL_MSG
# names why), 2 after 11 answers of 429 and 3 on 401.
_cs_dlist_get() {
  local sid="$1" rid="$2" rk="$3" folder="$4" waits=0 exp
  while :; do
    http GET "$CITT_V1/capture-runs/$rid/download-list?sessions=$sid&groups=$(urlenc "$CS_EG")"
    case "$CODE" in
      2??) break ;;
      401) return 3 ;;
      429)
        waits=$((waits + 1))
        [ "$waits" -le 10 ] || return 2
        sleep "$(_cs_retry_after)"
        ;;
      000)
        CS_DL_MSG="had no answer"
        return 1
        ;;
      *)
        CS_DL_MSG="could not answer"
        return 1
        ;;
    esac
  done
  exp="$(jq -r "$CS_JQ_TS"' .expires_at // empty | ts | floor' "$RESP" 2>/dev/null)"
  if ! is_uint "$exp" || ! jq -e '.files | type == "array"' "$RESP" >/dev/null 2>&1; then
    CS_DL_MSG="answered an unreadable list"
    return 1
  fi
  if ! jq -r --arg pre "$rk/$folder/" '.files[] | select((.path | type) == "string" and (.url | type) == "string"
      and (.path | startswith($pre))) | [(.path | ltrimstr($pre)), (.size | tostring), .sha256, .url] | @tsv' \
    "$RESP" >"$_CITT_TMP/dl.$sid.new" 2>/dev/null; then
    CS_DL_MSG="answered an unreadable list"
    return 1
  fi
  mv -f "$_CITT_TMP/dl.$sid.new" "$_CITT_TMP/dl.$sid"
  # NP-1952: the run's stored script outputs, their own entries of the list (never among the session files)
  jq -r --arg rid "$rid" --arg rk "$rk" '.script_outputs[]? | select((.script_run_id | type) == "number")
    | [$rid, (if (.session | type) == "string" then "\($rk)/\(.session)" else $rk end), (.script_run_id | tostring), .bundle, (.size | tostring), .sha256] | @tsv' "$RESP" \
    >"$_CITT_TMP/so.$rid" 2>/dev/null || rm -f "$_CITT_TMP/so.$rid"
  printf '%s' "$exp" >"$_CITT_TMP/dlexp.$sid"
  now_s >"$_CITT_TMP/dlat.$sid"
  return 0
}

# _cs_s3_down SESSION REASON: the rest of SESSION goes through the API; the first worker prints the line.
_cs_s3_down() {
  if mkdir "$_CITT_TMP/s3down.$1" 2>/dev/null; then
    err "$CITT_CMD: session $1: the remaining files downloaded through the API, at most $CS_API_PAR_MAX at once ($2)"
  fi
  return 0
}

# _cs_api_take / _cs_api_give: one of the CS_API_PAR_MAX slots of the session in CS_API_SEM, so API file
# requests stay at the API cap while more presigned workers run (NP-579 round 2). No-op when CS_API_SEM is
# empty (the worker count is already within the cap).
CS_API_SEM=""
CS_API_SLOT=""
_cs_api_take() {
  local i
  CS_API_SLOT=""
  [ -n "$CS_API_SEM" ] || return 0
  while :; do
    i=0
    while [ "$i" -lt "$CS_API_PAR_MAX" ]; do
      if mkdir "$CS_API_SEM.$i" 2>/dev/null; then
        CS_API_SLOT="$CS_API_SEM.$i"
        return 0
      fi
      i=$((i + 1))
    done
    sleep 0.05
  done
}
_cs_api_give() {
  [ -z "$CS_API_SLOT" ] || rmdir "$CS_API_SLOT" 2>/dev/null
  CS_API_SLOT=""
  return 0
}

# _cs_dl_url SESSION REL SIZE SHA: the presigned URL of REL in the current list, empty when it is absent
# or listed with another size or sha256.
_cs_dl_url() {
  awk -F '\t' -v r="$2" -v n="$3" -v h="$4" '$1 == r && $2 == n && $3 == h { print $4; exit }' "$_CITT_TMP/dl.$1" 2>/dev/null
  return 0
}

# _cs_dl_refresh SESSION GEN: a new list unless another worker already replaced generation GEN.
# Returns 0 when the list is newer than GEN.
_cs_dl_refresh() {
  local sid="$1" gen="$2" cur rc=0 i=0 meta
  until mkdir "$_CITT_TMP/dlock.$sid" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 3000 ] || return 1
    sleep 0.1
  done
  cur="$(cat "$_CITT_TMP/dlgen.$sid" 2>/dev/null)"
  if [ "$cur" = "$gen" ]; then
    meta="$(cat "$_CITT_TMP/dlmeta.$sid")"
    # shellcheck disable=SC2086
    if _cs_dlist_get "$sid" $meta; then
      printf '%s' "$((gen + 1))" >"$_CITT_TMP/dlgen.$sid"
    else
      rc=1
    fi
  fi
  rmdir "$_CITT_TMP/dlock.$sid"
  return "$rc"
}

# _cs_fetch SESSION REL SIZE SHA FINAL [URL]: downloads one file to FINAL.part with resume, checks the
# size and the sha256 (and the ETag of an API answer), then renames it to FINAL. URL is the presigned
# URL of the file; empty: the API path. On failure sets CS_FCODE (an exit code) and CS_FMSG.
_cs_fetch() {
  local sid="$1" rel="$2" size="$3" sha="$4" final="$5" s3url="${6:-}" part url have got e total tries=0 bad=0 waits=0 tagbad
  local s3fail=0 refreshed=0 gen now exp at
  part="$final.part"
  url="$CITT_V1/capture-sessions/$sid/file?path=$(urlenc "$rel")"
  # The URL of the current list: another worker may have fetched a new one.
  [ -z "$s3url" ] || s3url="$(_cs_dl_url "$sid" "$rel" "$size" "$sha")"
  if ! mkdir -p "$(dirname "$final")" 2>/dev/null; then
    CS_FCODE=1
    CS_FMSG="cannot create $(dirname "$final")"
    return 1
  fi
  while :; do
    have="$(_cs_size "$part")"
    if [ "$have" -gt "$size" ]; then
      rm -f "$part"
      have=0
    fi
    tagbad=0
    # The presigned path: a fresh list before an expired URL; after 5 failed requests, the API.
    if [ -n "$s3url" ] && [ -e "$_CITT_TMP/s3down.$sid" ]; then s3url=""; fi
    if [ -n "$s3url" ] && [ "$refreshed" = 0 ] && { [ "$have" -lt "$size" ] || [ ! -e "$part" ]; }; then
      now="$(now_s)"
      exp="$(cat "$_CITT_TMP/dlexp.$sid" 2>/dev/null)"
      gen="$(cat "$_CITT_TMP/dlgen.$sid" 2>/dev/null)"
      at="$(cat "$_CITT_TMP/dlat.$sid" 2>/dev/null)"
      is_uint "$at" || at=0
      if { ! is_uint "$exp" || [ $((now + CS_EXPIRY_MARGIN)) -ge "$exp" ]; } && { [ "$gen" = 0 ] || [ $((now - at)) -ge 60 ]; }; then
        refreshed=1
        if ! _cs_dl_refresh "$sid" "$gen"; then
          CS_FCODE=8
          CS_FMSG="$rel: the presigned download list expired and could not be fetched again; the next sync tries again"
          return 1
        fi
        s3url="$(_cs_dl_url "$sid" "$rel" "$size" "$sha")"
      fi
    fi
    if [ -n "$s3url" ] && { [ "$have" -lt "$size" ] || [ ! -e "$part" ]; }; then
      tries=$((tries + 1))
      HTTP_OUT="$part"
      HTTP_RESUME=1
      HTTP_AUTH=0
      HTTP_CLIENT_HDR=0
      HTTP_RETRY=no
      http GET "$s3url"
      case "$CODE" in
        200 | 206) ;;
        416)
          rm -f "$part"
          [ "$tries" -ge 5 ] || continue
          CS_FCODE=8
          CS_FMSG="$rel: the storage host refused the byte range (416)"
          return 1
          ;;
        400 | 403)
          # An expired or refused signature: one fresh list; a refusal after it sends the rest of the
          # session through the API (NP-579 round 2).
          if [ "$refreshed" = 0 ] && [ ! -e "$_CITT_TMP/s3down.$sid" ]; then
            refreshed=1
            gen="$(cat "$_CITT_TMP/dlgen.$sid" 2>/dev/null)"
            if _cs_dl_refresh "$sid" "$gen"; then
              s3url="$(_cs_dl_url "$sid" "$rel" "$size" "$sha")"
              [ -n "$s3url" ] || err "$CITT_CMD: session $sid: $rel downloaded through the API (absent from the fresh presigned list)"
              continue
            fi
          fi
          _cs_s3_down "$sid" "the storage refused the download after a fresh list"
          s3url=""
          tries=0
          continue
          ;;
        000 | 5??)
          s3fail=$((s3fail + 1))
          if [ "$s3fail" -ge 5 ]; then
            _cs_s3_down "$sid" "the storage could not answer 5 times"
            s3url=""
            tries=0
          fi
          continue
          ;;
        *)
          err "$CITT_CMD: session $sid: $rel downloaded through the service (the storage could not answer)"
          s3url=""
          tries=0
          continue
          ;;
      esac
      [ -e "$part" ] || : >"$part"
      # The ETag of a stored object is its MD5, never the sha256: the size and the sha256 decide.
      e=""
      if [ "$CODE" = 206 ]; then total="$(hdr Content-Range | sed -n 's|^bytes [0-9]*-[0-9]*/\([0-9]*\)$|\1|p')"; else total="$(hdr Content-Length)"; fi
      ! is_uint "$total" || [ "$total" = "$size" ] || tagbad=1
    elif [ "$have" -lt "$size" ] || [ ! -e "$part" ]; then
      tries=$((tries + 1))
      HTTP_OUT="$part"
      HTTP_RESUME=1
      _cs_api_take
      http GET "$url"
      _cs_api_give
      case "$CODE" in
        200 | 206) ;;
        416)
          rm -f "$part"
          [ "$tries" -ge 5 ] || continue
          CS_FCODE=8
          CS_FMSG="$rel: the server refused the byte range (416)"
          return 1
          ;;
        429)
          waits=$((waits + 1))
          if [ "$waits" -le 10 ]; then
            sleep "$(_cs_retry_after)"
            continue
          fi
          CS_FCODE=6
          CS_FMSG="the service streams 4 files at a time per account and refused $rel 10 times (429); lower --parallel or stop other downloads"
          return 1
          ;;
        401)
          CS_FCODE=3
          CS_FMSG="not signed in or the token expired; run: citt auth"
          return 1
          ;;
        403)
          CS_FCODE=3
          CS_FMSG="$rel: refused (403); the session belongs to a project you no longer own"
          return 1
          ;;
        000)
          CS_FCODE=9
          CS_FRC="$NET_RC"
          CS_FREASON="$NET_REASON"
          CS_FCLASS="$(_net_class)"
          CS_FRETRIED="$RETRIED"
          CS_FMSG="the service could not be reached ($CS_FCLASS$([ "$RETRIED" = 0 ] || printf '; retried %s times' "$RETRIED")) during $rel; the next sync resumes it from $(_cs_bytes "$(_cs_size "$part")")"
          return 1
          ;;
        404)
          CS_FCODE=8
          CS_FMSG="$rel is no longer in the session's file list (404); the next sync lists the session again"
          return 1
          ;;
        *)
          CS_FCODE=8
          CS_FMSG="$rel: the server could not answer"
          return 1
          ;;
      esac
      [ -e "$part" ] || : >"$part"
      e="$(hdr ETag | sed -e 's|^W/||' -e 's/"//g')"
      [ -z "$e" ] || [ "$e" = "$sha" ] || tagbad=1
      # The total the server declares (Content-Range of a 206, Content-Length of a 200) is the listed size.
      if [ "$CODE" = 206 ]; then total="$(hdr Content-Range | sed -n 's|^bytes [0-9]*-[0-9]*/\([0-9]*\)$|\1|p')"; else total="$(hdr Content-Length)"; fi
      ! is_uint "$total" || [ "$total" = "$size" ] || tagbad=1
    fi
    got="$(_cs_size "$part")"
    if [ "$tagbad" = 0 ] && [ "$got" -lt "$size" ]; then
      if [ "$tries" -ge 5 ]; then
        CS_FCODE=9
        CS_FRC="$NET_RC"
        CS_FREASON="$NET_REASON"
        CS_FCLASS="the answer stopped after $(_cs_bytes "$got")"
        CS_FMSG="the download of $rel stopped at $got of $size bytes; the next sync resumes it"
        return 1
      fi
      # No progress: the server ignored the range; start the file over.
      [ "$got" -gt "$have" ] || rm -f "$part"
      continue
    fi
    if [ "$tagbad" = 0 ] && [ "$got" -eq "$size" ] && [ "$(sha256_of "$part")" = "$sha" ]; then
      mv -f "$part" "$final" || {
        CS_FCODE=1
        CS_FMSG="cannot write $final"
        return 1
      }
      return 0
    fi
    rm -f "$part"
    bad=$((bad + 1))
    if [ "$bad" -ge 2 ]; then
      CS_FCODE=11
      if [ "$tagbad" = 1 ]; then
        CS_FMSG="$rel differs from the server's list twice (ETag ${e:-none}, ${total:-?} bytes; listed sha256 $sha, $size bytes); nothing was kept"
      else
        CS_FMSG="sha256 of $rel differs from the server's list twice (listed $sha); nothing was kept"
      fi
      return 1
    fi
  done
}

# _cs_worker N LIST OUT SESSION SESSDIR: downloads the files of LIST (rel, size, sha, presigned URL or
# empty per line) in a
# background subshell with its own header and error files; one result line per file in OUT.
_cs_worker() {
  local n="$1" list="$2" out="$3" sid="$4" sdir="$5"
  (
    HDRS="$_CITT_TMP/hdrs.$n"
    _CITT_ERR="$_CITT_TMP/err.$n"
    RESP="$_CITT_TMP/resp.$n"
    : >"$HDRS"
    : >"$_CITT_ERR"
    # --fail keeps an error body out of a .part; the speed limit ends a stalled stream for a resume.
    HTTP_EXTRA_ARGS="${HTTP_EXTRA_ARGS}${HTTP_EXTRA_ARGS:+$'\n'}--fail"$'\n'"--speed-limit"$'\n'"1"$'\n'"--speed-time"$'\n'"120"
    local drops=0
    while IFS=$'\t' read -r rel size sha s3url <&4; do
      [ -n "$rel" ] || continue
      if _cs_fetch "$sid" "$rel" "$size" "$sha" "$sdir/$rel" "$s3url"; then
        printf 'ok\t%s\t%s\n' "$rel" "$size" >>"$out"
        drops=0
      else
        printf 'fail\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$CS_FCODE" "$rel" "$CS_FMSG" "$CS_FRC" "$CS_FCLASS" "$(printf '%s' "$CS_FREASON" | tr '\t\n' '  ')" "$CS_FRETRIED" >>"$out"
        case "$CS_FCODE" in
          1 | 3 | 6) break ;;
          9)
            # One dropped stream: go on with the other files; two in a row: the network is down.
            drops=$((drops + 1))
            [ "$drops" -lt 2 ] || break
            ;;
        esac
      fi
    done 4<"$list"
  ) &
}

# --- layout 2 ------------------------------------------------------------------------

# jq: `g1` gives the layout 1 group folder of a member path, as the server's Group::of does: network captures and
# bodies/* under network/, video files under video/, every other path under data/.
CS_JQ_G1='def g1: ascii_downcase as $l
  | if (["session.har", "flows.jsonl", "flows.mitm", "bodies.jsonl", "tls_failures.jsonl", "connections.jsonl", "dns.jsonl"] | index($l)) or ($l | startswith("bodies/")) then "network"
    elif ($l | split("/") | last | test("\\.(mp4|mkv|webm|mov|m4v|ts|h264)$")) then "video" else "data" end;'

CS_STATFMT=""

# _cs_stat DIR PATHS OUT: "path TAB size TAB mtime" in OUT for each file of PATHS (one path relative to DIR per line)
# that exists; mtime in epoch seconds.
_cs_stat() {
  : >"$3"
  [ -d "$1" ] && [ -s "$2" ] || return 0
  if [ -z "$CS_STATFMT" ]; then
    if stat -c %Y / >/dev/null 2>&1; then CS_STATFMT=gnu; else CS_STATFMT=bsd; fi
  fi
  if [ "$CS_STATFMT" = gnu ]; then
    (cd "$1" && tr '\n' '\0' <"$2" | xargs -0 stat -c $'%n\t%s\t%Y' 2>/dev/null) >"$3" || true
  else
    (cd "$1" && tr '\n' '\0' <"$2" | xargs -0 stat -f $'%N\t%z\t%m' 2>/dev/null) >"$3" || true
  fi
  return 0
}

# _cs_v2_list LIST XL ARCH MEM: a layout 2 file list rewritten to the files this sync keeps on disk. MEM gets one
# line per member of a listed archive (path, layout 1 path, archive, size, sha256, 1 when --exclude matches the layout 1
# path); ARCH one line per listed archive with a member left (name, object, size, sha256). Unpacked, LIST holds
# manifest.json, the analysis files and the members at their layout 1 paths (src: their archive); with --no-unpack,
# the archives. XL gets the files left off disk by --exclude; LIST.all the files of both.
_cs_v2_list() {
  local list="$1" xl="$2" arch="$3" mem="$4" p vp a n h x
  jq -r "$CS_JQ_G1"' (.files | map(select(.group != "analysis" and .group != "manifest") | .group)) as $sel
    | (.members // [])[] | select(.archive as $a | $sel | index($a))
    | [.path, ((.path | g1) + "/" + .path), .archive, (.size | tostring), .sha256] | @tsv' "$list" \
    | while IFS=$'\t' read -r p vp a n h; do
      x=0
      if [ -n "$CS_EXCLUDES" ] && _cs_excluded "$vp"; then x=1; fi
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$p" "$vp" "$a" "$n" "$h" "$x"
    done >"$mem"
  jq -r --rawfile m "$mem" '($m | split("\n") | map(select(. != "") | split("\t") | select(.[5] == "0") | .[2]) | unique) as $keep
    | .files[] | select(.group != "analysis" and .group != "manifest") | select(.group as $g | $keep | index($g))
    | [.group, .path, (.size | tostring), .sha256] | @tsv' "$list" >"$arch"
  jq -c --rawfile m "$mem" --rawfile ar "$arch" --argjson up "$CS_UNPACK" '
    ($m | split("\n") | map(select(. != "") | split("\t") | {path: .[1], size: (.[3] | tonumber), sha256: .[4], group: .[2], x: .[5]})) as $mem
    | ($ar | split("\n") | map(select(. != "") | split("\t") | .[0])) as $kept
    | [.files[] | select(.group == "manifest" or .group == "analysis")] as $plain
    | (if $up == 1 then [$mem[] | select(.x == "0") | {path, size, sha256, group, src: .group}]
       else [.files[] | select(.group as $g | $kept | index($g))] end) as $on
    | (if $up == 1 then [$mem[] | select(.x == "1")] else [$mem[] | select(.group as $g | $kept | index($g) | not)] end
       | map(del(.x))) as $x
    | {x: $x, list: (. + {files: ($plain + $on)}), all: (. + {files: ($plain + $on + $x)})}' "$list" >"$list.v2"
  jq -c '.x' "$list.v2" >"$xl"
  jq '.list' "$list.v2" >"$list.tmp" && mv -f "$list.tmp" "$list"
  jq '.all' "$list.v2" >"$list.all"
}

# _cs_unpack SESSDIR NAME OBJECT MEM: the members of archive NAME that --exclude leaves, extracted from SESSDIR/OBJECT,
# each checked against its manifest size and sha256 and moved to its layout 1 path; then OBJECT is deleted. On
# failure nothing of the archive is kept, and CS_FCODE and CS_FMSG are set.
_cs_unpack() {
  local sdir="$1" name="$2" obj="$3" ml="$_CITT_TMP/unpack.$3.members" tmp="$1/.unpack.$3" p vp a n h x z=""
  awk -F '\t' -v a="$name" '$3 == a && $6 == 0' "$4" >"$ml"
  CS_FCODE=1
  case "$obj" in
    *.tar.gz) z=-z ;;
    *.tar) ;;
    *)
      # A stored file (video.mp4) is its one member.
      IFS=$'\t' read -r p vp a n h x <"$ml"
      if ! { mkdir -p "$(dirname "$sdir/$vp")" && mv -f "$sdir/$obj" "$sdir/$vp"; }; then
        CS_FMSG="cannot write $sdir/$vp"
        return 1
      fi
      return 0
      ;;
  esac
  rm -rf "$tmp"
  mkdir -p "$tmp" || {
    CS_FMSG="cannot create $tmp"
    return 1
  }
  cut -f1 "$ml" >"$ml.names"
  # Only the listed members are extracted; -m dates them now, not at the archive's mtime 0.
  if ! tar -x $z -m -f "$sdir/$obj" -C "$tmp" -T "$ml.names" 2>"$ml.err"; then
    rm -rf "$tmp"
    rm -f "$sdir/${obj:?}"
    CS_FCODE=11
    CS_FMSG="$obj could not be unpacked ($(head -n1 "$ml.err")); nothing of it was kept, the next try downloads it again"
    return 1
  fi
  while IFS=$'\t' read -r p vp a n h x; do
    if [ ! -f "$tmp/$p" ] || [ -L "$tmp/$p" ] || [ "$(_cs_size "$tmp/$p")" != "$n" ] || [ "$(sha256_of "$tmp/$p")" != "$h" ]; then
      rm -rf "$tmp"
      rm -f "$sdir/${obj:?}"
      CS_FCODE=11
      CS_FMSG="$obj: member $p differs from the manifest (listed sha256 $h, $n bytes); nothing of the archive was kept"
      return 1
    fi
  done <"$ml"
  while IFS=$'\t' read -r p vp a n h x; do
    if ! { mkdir -p "$(dirname "$sdir/$vp")" && mv -f "$tmp/$p" "$sdir/$vp"; }; then
      rm -rf "$tmp"
      CS_FMSG="cannot write $sdir/$vp"
      return 1
    fi
  done <"$ml"
  rm -rf "$tmp"
  rm -f "$sdir/$obj"
  return 0
}

# --- one session ---------------------------------------------------------------------

CS_NEW=0
CS_UPD=0
CS_FILES=0
CS_BYTES=0
CS_FAILED_NOW=0
CS_INTEG=0
CS_SERVER_ERR=0
CS_ABORT=0
CS_ABORT_MSG=""
# NP-1340: network failures of this sync, and how many came in a row (a session or run that succeeds resets it).
CS_NET_ERRS=0
CS_NET_STREAK=0
CS_VER_SESS=0
CS_VER_FILES=0
CS_DRY_SESS=0
CS_DRY_FILES=0
CS_DRY_BYTES=0

# _cs_abort CODE MESSAGE: stops the sync after the current step.
_cs_abort() {
  CS_ABORT="$1"
  CS_ABORT_MSG="$2"
}

# _cs_fail SESSION CODE MESSAGE ETAG RUN_ID RUN_KEY FOLDER [CURL_EXIT CURL_MESSAGE]: records a failed session with its next
# try; a network failure (code 9, NP-1340) waits CS_NET_WAIT seconds and keeps curl's exit code and message.
_cs_fail() {
  local sid="$1" code="$2" msg="$3" now attempts wait
  now="$(now_s)"
  attempts="$(jq -r --arg s "$sid" '(.failures[$s].attempts // 0) + 1' "$CS_ST")"
  # shellcheck disable=SC2086
  wait="$(printf '%s\n' $CS_BACKOFF | sed -n "${attempts}p")"
  # shellcheck disable=SC2086
  [ -n "$wait" ] || wait="$(printf '%s\n' $CS_BACKOFF | tail -n1)"
  [ "$code" != 9 ] || wait="$CS_NET_WAIT"
  _cs_st '.failures[$s] = ({attempts: $a, exit: $c, last_error: $m, at: $at, next_try_at: ($n | todateiso8601),
           export_etag: $e, run_id: $r, run_key: $k, folder: $f}
           + (if $rc == "" then {} else {curl_exit: ($rc | tonumber), curl_message: $cm} end))' \
    --arg s "$sid" --argjson a "$attempts" --argjson c "$code" --arg m "$msg" --arg at "$(_cs_now_iso)" \
    --argjson n "$((now + wait))" --arg e "$4" --argjson r "${5:-null}" --arg k "$6" --arg f "$7" --arg rc "${8:-}" --arg cm "${9:-}"
  _cs_save
  CS_FAILED_NOW=$((CS_FAILED_NOW + 1))
  if [ "$code" = 11 ]; then CS_INTEG=$((CS_INTEG + 1)); else CS_SERVER_ERR=$((CS_SERVER_ERR + 1)); fi
  err "$CITT_CMD: session $sid${6:+ ($6/$7)}: $msg"
}

# _cs_neterr WHAT CLASS RETRIES CURL_EXIT CURL_MESSAGE [SESSION RUN]: one network failure of this sync, for the log line
# (`network_errors`), and the count in a row; at CS_NET_STOP in a row the sync stops after the current step.
_cs_neterr() {
  jq -nc --arg at "$(_cs_now_iso)" --arg w "$1" --arg c "$2" --argjson n "${3:-0}" --argjson rc "${4:-0}" --arg m "$5" \
    --arg s "${6:-}" --arg r "${7:-}" \
    '{at: $at, what: $w, class: $c, retries: $n, curl_exit: $rc, curl_message: $m}
     + (if $s == "" then {} else {session_id: ($s | tonumber)} end) + (if $r == "" then {} else {run_id: ($r | tonumber)} end)' \
    >>"$_CITT_TMP/neterrs.jsonl"
  CS_NET_ERRS=$((CS_NET_ERRS + 1))
  CS_NET_STREAK=$((CS_NET_STREAK + 1))
  if [ "$CS_NET_STREAK" -ge "$CS_NET_STOP" ]; then
    _cs_abort 9 "the service could not be reached $CS_NET_STREAK times in a row ($2); the sync stopped; the next sync continues"
  fi
}

# _cs_net_ok: a session or run that got its answers; the count in a row starts again.
_cs_net_ok() { CS_NET_STREAK=0; }

# _cs_session ROW: lists one session's files, downloads what is missing, writes the marker and
# the state. ROW is a feed row or a {session_id, src} row of a retry or a verify. A layout 2 session lists
# manifest.json and its archives; each archive is one download, unpacked at the layout 1 paths unless --no-unpack.
_cs_session() {
  local row="$1" sid feed_etag run_id run_key folder etag list files need res rel size sha lay relisted=0
  sid="$(jq -r '.session_id' <<<"$row")"
  feed_etag="$(jq -r '.export_etag // empty' <<<"$row")"
  run_id="$(jq -r '.run_id // empty' <<<"$row")"
  [ -n "$run_id" ] || run_id="$(jq -r --arg s "$sid" '.sessions[$s].run_id // .failures[$s].run_id // empty' "$CS_ST")"
  lay="$(jq -r '.layout // empty' <<<"$row")"
  [ -n "$lay" ] || lay="$(jq -r --arg s "$sid" '.sessions[$s].layout // 1' "$CS_ST")"
  list="$_CITT_TMP/files.$sid.json"
  while :; do
    CS_EG="$(_cs_groups_of "$lay")"
    if [ -z "$CS_EG" ]; then
      err "$CITT_CMD: session $sid: a layout $lay session, and --groups $CS_GROUPS names none of its groups ($(if [ "$lay" = 2 ]; then printf '%s' "$CS_GROUPS_V2"; else printf '%s' "$CS_GROUPS_ALL"; fi | sed 's/,/, /g')); nothing downloaded for it"
      return
    fi
    http GET "$CITT_V1/capture-sessions/$sid/files?groups=$(urlenc "$CS_EG")"
    cp "$RESP" "$list" 2>/dev/null
    # 409 layout_groups: the session has the other layout than recorded; list it again with that layout's groups.
    if [ "$CODE" = 409 ] && [ "$relisted" = 0 ] && [ "$(jq -r '.error // empty' "$list" 2>/dev/null)" = layout_groups ]; then
      case "$(jq -r '.layout // empty' "$list" 2>/dev/null)" in
        1 | 2)
          if [ "$(jq -r '.layout' "$list")" != "$lay" ]; then
            lay="$(jq -r '.layout' "$list")"
            relisted=1
            continue
          fi
          ;;
      esac
    fi
    break
  done
  case "$CODE" in
    2??) ;;
    401) fail_http ;;
    000)
      # The curl message goes to the state and the log line only (it names the host); the printed line has the class.
      local nl cls curl_msg="$NET_REASON"
      nl="$(_net_line)"
      cls="$(_net_class)"
      _cs_fail "$sid" 9 "${nl%%; check the network*}; the next sync tries it again" "$feed_etag" "$run_id" "" "" "$NET_RC" "$curl_msg"
      _cs_neterr "session $sid file list" "$cls" "$RETRIED" "$NET_RC" "$curl_msg" "$sid" "$run_id"
      return
      ;;
    429)
      _cs_abort 6 "the service refused the file list of session $sid (429); the next sync continues"
      return
      ;;
    403 | 404)
      _cs_fail "$sid" 8 "the session is no longer among your projects' captures" "$feed_etag" "$run_id" "" ""
      return
      ;;
    409)
      _cs_fail "$sid" 8 "the file list of the session is not ready on the server; the next sync fetches it again" "$feed_etag" "$run_id" "" ""
      return
      ;;
    *)
      _cs_fail "$sid" 8 "the server could not answer for the file list of the session" "$feed_etag" "$run_id" "" ""
      return
      ;;
  esac
  run_key="$(jq -r '.run_key // empty' "$list" 2>/dev/null)"
  folder="$(jq -r '.folder // empty' "$list" 2>/dev/null)"
  etag="$(jq -r '.export_etag // empty' "$list" 2>/dev/null)"
  if ! jq -e '.files | type == "array"' "$list" >/dev/null 2>&1; then
    _cs_fail "$sid" 8 "unparseable file list" "$feed_etag" "$run_id" "" ""
    return
  fi
  if [ "$(jq -r '.layout // 1' "$list")" != "$lay" ]; then
    lay="$(jq -r '.layout // 1' "$list")"
    case "$lay" in
      1 | 2) CS_EG="$(_cs_groups_of "$lay")" ;;
      *)
        _cs_fail "$sid" 8 "the file list names layout $lay, which this plugin does not read; update the plugin" "$feed_etag" "$run_id" "" ""
        return
        ;;
    esac
  fi
  if ! _cs_segment "$run_key" || ! _cs_segment "$folder"; then
    _cs_fail "$sid" 11 "unsafe run key or session folder in the file list: $run_key/$folder" "$feed_etag" "$run_id" "" ""
    return
  fi
  # Every path: a safe relative path under a requested group, a size and a sha256. Layout 2: an archive or
  # manifest.json by its object name, or an analysis file; each member a safe path of a listed archive.
  local bad
  if [ "$lay" = 2 ]; then
    bad="$(jq -r --arg g ",$CS_EG,manifest," '([.files[] | select(.group != "analysis" and .group != "manifest") | .group]) as $arch
      | (.files[] | select(
        ((.path | type) != "string") or ((.size | type) != "number") or ((.sha256 | type) != "string")
        or (.sha256 | test("^[0-9a-f]{64}$") | not) or ((.group | type) != "string")
        or (.group as $x | $g | contains("," + $x + ",") | not)
        or (if .group == "analysis" then (.path | startswith("analysis/") | not) else (.path | contains("/")) end)) | (.path | tostring)),
      ((.members // [])[] | select(((.path | type) != "string") or ((.size | type) != "number") or ((.sha256 | type) != "string")
        or (.sha256 | test("^[0-9a-f]{64}$") | not) or (.archive as $a | $arch | index($a) | not)) | (.path | tostring))' "$list" | head -n1)"
  else
    bad="$(jq -r --arg g ",$CS_EG," '.files[] | select(
        ((.path | type) != "string") or ((.size | type) != "number") or ((.sha256 | type) != "string")
        or (.sha256 | test("^[0-9a-f]{64}$") | not)
        or ((.path | split("/")[0]) as $grp | $g | contains("," + $grp + ",") | not)) | (.path | tostring)' "$list" | head -n1)"
  fi
  if [ -z "$bad" ]; then
    while IFS= read -r rel; do
      if _cs_unsafe "$rel" || { [ "$lay" = 1 ] && [ "${rel#*/}" = "$rel" ]; }; then
        bad="$rel"
        break
      fi
      case "/$rel/" in */.citt-session.json/* | *.part/* | /.unpack.*) bad="$rel"; break ;; esac
    done < <(jq -r '.files[].path, ((.members // [])[] | .path)' "$list")
  fi
  if [ -n "$bad" ]; then
    _cs_fail "$sid" 11 "unsafe or malformed entry in the file list: $bad" "$etag" "$run_id" "$run_key" "$folder"
    printf '%s\t%s\n' "$run_id" "$run_key" >>"$_CITT_TMP/touched"
    return
  fi
  # --exclude: matched files leave the list; $list.all keeps the full list for the dropped check.
  local xl="$_CITT_TMP/excl.$sid.json" arch="$_CITT_TMP/arch.$sid" mem="$_CITT_TMP/mem.$sid"
  cp "$list" "$list.all"
  printf '[]' >"$xl"
  : >"$arch"
  : >"$mem"
  if [ "$lay" = 2 ]; then
    _cs_v2_list "$list" "$xl" "$arch" "$mem"
  elif [ -n "$CS_EXCLUDES" ]; then
    jq -r '.files[].path' "$list.all" | while IFS= read -r rel; do
      if _cs_excluded "$rel"; then printf '%s\n' "$rel"; fi
    done >"$xl.txt"
    if [ -s "$xl.txt" ]; then
      jq -c --rawfile x "$xl.txt" '(reduce ($x | split("\n") | map(select(. != "")))[] as $k ({}; .[$k] = true)) as $set
        | [.files[] | select($set[.path]) | {path, size, sha256}]' "$list.all" >"$xl"
      jq --rawfile x "$xl.txt" '(reduce ($x | split("\n") | map(select(. != "")))[] as $k ({}; .[$k] = true)) as $set
        | .files |= map(select($set[.path] | not))' "$list.all" >"$list"
    fi
  fi
  local sdir="$CS_DIR/$run_key/$folder"
  files="$(jq '.files | length' "$list")"
  # What is missing: files whose final copy is absent or differs. A file whose size and mtime equal the marker's
  # is taken as verified without hashing it, except with --verify. A missing member needs its archive.
  need="$_CITT_TMP/need.$sid"
  : >"$need"
  local missing=0 part_have needarch="$_CITT_TMP/needarch.$sid" src st onf="$_CITT_TMP/on.$sid" oldf="$_CITT_TMP/old.$sid.json"
  : >"$needarch"
  jq -r '.files[].path' "$list" >"$onf.paths"
  _cs_stat "$sdir" "$onf.paths" "$onf"
  jq -c '.files // []' "$sdir/.citt-session.json" >"$oldf" 2>/dev/null || printf '[]' >"$oldf"
  while IFS=$'\t' read -r rel size sha src st; do
    case "$st" in
      ok) continue ;;
      check) if [ "$(_cs_size "$sdir/$rel")" = "$size" ] && [ "$(sha256_of "$sdir/$rel")" = "$sha" ]; then continue; fi ;;
    esac
    if [ "$src" != - ]; then
      printf '%s\n' "$src" >>"$needarch"
      continue
    fi
    printf '%s\t%s\t%s\n' "$rel" "$size" "$sha" >>"$need"
    part_have="$(_cs_size "$sdir/$rel.part")"
    [ "$part_have" -le "$size" ] || part_have=0
    missing=$((missing + size - part_have))
  done < <(jq -r --rawfile on "$onf" --slurpfile old "$oldf" --argjson verify "$CS_VERIFY" '
    ($on | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: {size: .[1], mtime: .[2]}}) | from_entries) as $on
    | (($old[0] // []) | map({key: (.path | tostring), value: .}) | from_entries) as $old
    | .files[] | $on[.path] as $o | $old[.path] as $m
    | (if $o == null then "absent"
       elif $verify == 0 and $m != null and $m.mtime != null and $m.size == .size and $m.sha256 == .sha256
         and ($m.mtime | tostring) == $o.mtime and $o.size == (.size | tostring) then "ok"
       else "check" end) as $st
    | [.path, (.size | tostring), .sha256, (.src // "-"), $st] | @tsv' "$list")
  # Archives to unpack: each with a missing member; downloaded unless its verified copy is in the folder.
  local unpack="$_CITT_TMP/unpack.$sid" unbytes=0 aname aobj asize asha
  : >"$unpack"
  while IFS= read -r aname; do
    [ -n "$aname" ] || continue
    IFS=$'\t' read -r aobj asize asha < <(awk -F '\t' -v n="$aname" '$1 == n { print $2 "\t" $3 "\t" $4; exit }' "$arch")
    printf '%s\t%s\n' "$aname" "$aobj" >>"$unpack"
    unbytes=$((unbytes + $(awk -F '\t' -v n="$aname" '$3 == n && $6 == 0 { s += $4 } END { printf "%.0f", s + 0 }' "$mem")))
    if [ -f "$sdir/$aobj" ] && [ "$(_cs_size "$sdir/$aobj")" = "$asize" ] && [ "$(sha256_of "$sdir/$aobj")" = "$asha" ]; then
      continue
    fi
    printf '%s\t%s\t%s\n' "$aobj" "$asize" "$asha" >>"$need"
    part_have="$(_cs_size "$sdir/$aobj.part")"
    [ "$part_have" -le "$asize" ] || part_have=0
    missing=$((missing + asize - part_have))
  done < <(sort -u "$needarch")
  local nneed
  nneed="$(wc -l <"$need" | tr -d ' ')"
  [ "$CS_VERIFY" = 0 ] || {
    CS_VER_SESS=$((CS_VER_SESS + 1))
    CS_VER_FILES=$((CS_VER_FILES + files))
  }

  if [ "$CS_DRY" = 1 ]; then
    if [ "$nneed" -gt 0 ]; then
      printf '%s/%s (session %s): %s, %s\n' "$run_key" "$folder" "$sid" "$(_cs_n "$nneed" file files)" "$(_cs_bytes "$missing")"
      CS_DRY_SESS=$((CS_DRY_SESS + 1))
      CS_DRY_FILES=$((CS_DRY_FILES + nneed))
      CS_DRY_BYTES=$((CS_DRY_BYTES + missing))
    fi
    return
  fi

  # Free space: the missing bytes and the members to unpack, plus 10%.
  if [ $((missing + unbytes)) -gt 0 ]; then
    local avail want
    want=$((missing + unbytes + (missing + unbytes) / 10))
    avail="$(df -Pk "$CS_DIR" 2>/dev/null | awk 'NR == 2 { printf "%.0f", $4 * 1024 }')"
    if is_uint "$avail" && [ "$avail" -lt "$want" ]; then
      _cs_abort 1 "not enough free space in $CS_DIR: $avail bytes free, about $want bytes needed for session $sid ($(_cs_bytes "$avail") free, $(_cs_bytes "$want") needed); free space or choose another --dir"
      return
    fi
  fi
  printf '%s\t%s\n' "$run_id" "$run_key" >>"$_CITT_TMP/touched"
  # NP-1340: the run's run-level files are pending until a sync fetches all of them, whatever later syncs touch.
  if [ -n "$run_id" ] && [ "$CS_DRY" = 0 ]; then
    _cs_st '.runs_pending[$i] = (.runs_pending[$i] // {run_key: $k, since: $at})' --arg i "$run_id" --arg k "$run_key" --arg at "$(_cs_now_iso)"
    _cs_save
  fi

  # The presigned list of the session (NP-579); the API path when it is unavailable or with --via api.
  local par via=api need4="$_CITT_TMP/need4.$sid" dlrc
  if [ "$nneed" -gt 0 ] && [ "$CS_VIA" = presigned ]; then
    rm -f "$_CITT_TMP/dl.$sid" "$_CITT_TMP/dlat.$sid"
    rmdir "$_CITT_TMP/s3down.$sid" 2>/dev/null || true
    if [ -z "$run_id" ]; then
      err "$CITT_CMD: session $sid: downloaded through the API (the session has no run id for a presigned list)"
    else
      printf '%s %s %s' "$run_id" "$run_key" "$folder" >"$_CITT_TMP/dlmeta.$sid"
      printf '0' >"$_CITT_TMP/dlgen.$sid"
      CS_DL_MSG=""
      dlrc=0
      _cs_dlist_get "$sid" "$run_id" "$run_key" "$folder" || dlrc=$?
      case "$dlrc" in
        0) via=presigned ;;
        2)
          _cs_abort 6 "the service refused the presigned download list of session $sid 11 times (429); the next sync continues"
          return
          ;;
        3) fail_http ;;
        *) err "$CITT_CMD: session $sid: downloaded through the API (the presigned download list $CS_DL_MSG)" ;;
      esac
    fi
  fi
  : >"$need4"
  while IFS=$'\t' read -r rel size sha; do
    if [ "$via" = presigned ]; then
      printf '%s\t%s\t%s\t%s\n' "$rel" "$size" "$sha" "$(_cs_dl_url "$sid" "$rel" "$size" "$sha")" >>"$need4"
    else
      printf '%s\t%s\t%s\t\n' "$rel" "$size" "$sha" >>"$need4"
    fi
  done <"$need"
  if [ "$via" = presigned ]; then
    par="${CS_PARALLEL:-8}"
  else
    par="${CS_PARALLEL:-2}"
    if [ "$par" -gt "$CS_API_PAR_MAX" ]; then
      [ -e "$_CITT_TMP/parlowered" ] || [ "$nneed" = 0 ] || err "$CITT_CMD: --parallel $par is lowered to $CS_API_PAR_MAX for downloads through the API"
      : >"$_CITT_TMP/parlowered"
      par="$CS_API_PAR_MAX"
    fi
  fi

  # More workers than the API cap: API file requests (fallback files) take one of 4 slots.
  CS_API_SEM=""
  if [ "$par" -gt "$CS_API_PAR_MAX" ]; then
    CS_API_SEM="$_CITT_TMP/apisem.$sid"
    rmdir "$CS_API_SEM".* 2>/dev/null || true
  fi

  # Downloads, the largest files first, spread over the parallel workers.
  res="$_CITT_TMP/res.$sid"
  : >"$res"
  if [ "$nneed" -gt 0 ]; then
    local i pids=""
    rm -f "$_CITT_TMP/list.$sid".*
    sort -t "$(printf '\t')" -k2,2nr "$need4" | awk -v n="$par" -v base="$_CITT_TMP/list.$sid" '{ print > (base "." ((NR - 1) % n)) }'
    i=0
    while [ "$i" -lt "$par" ]; do
      if [ -s "$_CITT_TMP/list.$sid.$i" ]; then
        _cs_worker "$i" "$_CITT_TMP/list.$sid.$i" "$res" "$sid" "$sdir"
        pids="$pids $!"
      fi
      i=$((i + 1))
    done
    for i in $pids; do wait "$i" 2>/dev/null || true; done
  fi
  local okn okbytes worst="" msg=""
  okn="$(awk -F '\t' '$1 == "ok"' "$res" | wc -l | tr -d ' ')"
  okbytes="$(awk -F '\t' '$1 == "ok" { s += $3 } END { printf "%.0f", s + 0 }' "$res")"
  CS_FILES=$((CS_FILES + okn))
  CS_BYTES=$((CS_BYTES + okbytes))
  # The most serious failure decides: auth, disk, rate limit and network stop the sync.
  local c
  for c in 3 1 6 9 11 8; do
    msg="$(awk -F '\t' -v c="$c" '$1 == "fail" && $2 == c { print $4; exit }' "$res")"
    if [ -n "$msg" ]; then
      worst="$c"
      break
    fi
  done
  case "$worst" in
    3) fail_out 3 "$msg" ;;
    9)
      # NP-1340: one session's files got no answer: recorded with a short wait; the sync goes on.
      local frc fcls freason frel fn
      IFS=$'\t' read -r frel frc fcls freason fn < <(awk -F '\t' '$1 == "fail" && $2 == 9 { print $3 "\t" $5 "\t" $6 "\t" $7 "\t" $8; exit }' "$res")
      is_uint "$frc" || frc=0
      is_uint "$fn" || fn=0
      _cs_fail "$sid" 9 "$msg" "$etag" "$run_id" "$run_key" "$folder" "$frc" "$freason"
      _cs_neterr "session $sid file $frel" "${fcls:-the connection failed}" "$fn" "$frc" "$freason" "$sid" "$run_id"
      return
      ;;
    1 | 6)
      _cs_abort "$worst" "$msg"
      return
      ;;
    11 | 8)
      _cs_fail "$sid" "$worst" "$msg" "$etag" "$run_id" "$run_key" "$folder"
      return
      ;;
  esac
  if [ "$okn" -lt "$nneed" ]; then
    _cs_fail "$sid" 8 "$((nneed - okn)) of $nneed downloads ended without a result" "$etag" "$run_id" "$run_key" "$folder"
    return
  fi
  # Layout 2: each archive with a missing member is unpacked, its members checked, then the archive deleted.
  while IFS=$'\t' read -r aname aobj; do
    [ -n "$aname" ] || continue
    if ! _cs_unpack "$sdir" "$aname" "$aobj" "$mem"; then
      _cs_fail "$sid" "$CS_FCODE" "$CS_FMSG" "$etag" "$run_id" "$run_key" "$folder"
      return
    fi
  done <"$unpack"

  # Every file verified: files the server no longer lists stay on disk and are logged (D23).
  # keep and xkeep go to jq as files: thousands of kept frames exceed one argument's size limit.
  local marker="$sdir/.citt-session.json" now dropped same=0 keep="$_CITT_TMP/keep.$sid" mgroups="$CS_EG" gone kg xkeep="$_CITT_TMP/xkeep.$sid"
  local xrec="[]" gq=",$CS_EG,manifest,"
  printf '[]' >"$keep"
  printf '[]' >"$xkeep"
  local grp='def grp: .group // (.path | split("/")[0]);' ent='{path, size, sha256} + (if .group then {group} else {} end) + (if .mtime then {mtime} else {} end)' 
  # The patterns that left files of this export off disk; none when nothing matched.
  [ "$(jq 'length' "$xl")" = 0 ] || xrec="$CS_EXCL_JSON"
  now="$(_cs_now_iso)"
  mkdir -p "$sdir" || {
    _cs_abort 1 "cannot create $sdir"
    return
  }
  if [ -f "$marker" ]; then
    # Same export: the files of groups outside --groups stay recorded while every one is on disk.
    if [ -n "$etag" ] && [ "$(jq -r '.export_etag // empty' "$marker" 2>/dev/null)" = "$etag" ]; then
      same=1
      gone="$(jq -r --arg g "$gq" "$grp"' .files[]? | select(grp as $x | $g | contains("," + $x + ",") | not) | [.path, grp] | @tsv' "$marker" 2>/dev/null \
        | while IFS=$'\t' read -r rel kg; do [ -f "$sdir/$rel" ] || printf '%s\n' "$kg"; done | sort -u | tr '\n' ',')"
      if jq -c --arg g "$gq" --arg gone ",$gone" "$grp"' (.groups // "" | split(",")) as $had
        | [.files[]? | select(grp as $x | ($g | contains("," + $x + ",") | not)
            and ($had | index($x)) and ($gone | contains("," + $x + ",") | not)) | '"$ent"']' "$marker" >"$keep.tmp" 2>/dev/null; then
        mv -f "$keep.tmp" "$keep"
      fi
      kg="$(jq -r "$grp"' [.[] | grp] | unique | join(",")' "$keep")"
      mgroups="$(_cs_norm_groups "$CS_EG,$kg")"
      [ -n "$mgroups" ] || mgroups="$CS_EG"
      # Excluded files of this export already on disk stay recorded; when all are, no pattern is recorded.
      jq -r --slurpfile x "$xl" '.files[]? | {path, size, sha256} | select(. as $f | any($x[0][]; {path, size, sha256} == $f)) | .path' "$marker" 2>/dev/null \
        | while IFS= read -r rel; do if [ -f "$sdir/$rel" ]; then printf '%s\n' "$rel"; fi; done \
        | jq -R -s -c --slurpfile x "$xl" '(split("\n") | map(select(. != ""))) as $on | [$x[0][] | select(.path as $p | $on | index($p))]' >"$xkeep.tmp"
      if [ -s "$xkeep.tmp" ]; then mv -f "$xkeep.tmp" "$xkeep"; fi
      [ "$(jq 'length' "$xkeep")" != "$(jq 'length' "$xl")" ] || xrec="[]"
    fi
    dropped="$(jq -r --slurpfile l "$list.all" --arg g "$gq" --argjson same "$same" "$grp"' ($l[0].files | map(.path)) as $now | .files[]?
      | select($same == 0 or (grp as $x | $g | contains("," + $x + ","))) | .path
      | select(. as $p | $now | index($p) | not)' "$marker" 2>/dev/null)"
    if [ -n "$dropped" ]; then
      printf '%s\n' "$dropped" | while IFS= read -r rel; do
        [ -e "$sdir/$rel" ] && printf '%s\t%s\n' "$sid" "$run_key/$folder/$rel" >>"$_CITT_TMP/dropped"
      done
    fi
  fi
  # Each file verified now gets its size and mtime, so the next sync hashes only files that changed.
  _cs_stat "$sdir" "$onf.paths" "$onf"
  if ! jq -c --arg at "$now" --arg g "$mgroups" --slurpfile keep "$keep" --slurpfile xkeep "$xkeep" --argjson xrec "$xrec" \
    --rawfile on "$onf" --rawfile arch "$arch" --argjson lay "$lay" --argjson up "$CS_UNPACK" \
    '($on | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: (.[2] | tonumber)}) | from_entries) as $mt
    | {session_id, run_key, folder, export_etag, groups: $g, exclude: $xrec, verified_at: $at}
    + (if $lay == 2 then {layout: 2, unpacked: ($up == 1),
        archives: [$arch | split("\n")[] | select(. != "") | split("\t") | {path: .[1], group: .[0], size: (.[2] | tonumber), sha256: .[3]}]} else {} end)
    + {files: ([.files[] | {path, size, sha256} + (if .group then {group} else {} end) + (if $mt[.path] then {mtime: $mt[.path]} else {} end)]
        + $keep[0] + $xkeep[0])}' \
    "$list" >"$marker.tmp" || ! mv -f "$marker.tmp" "$marker"; then
    rm -f "$marker.tmp"
    _cs_abort 1 "cannot write $marker"
    return
  fi
  local known prev_etag bytes
  known="$(jq -r --arg s "$sid" 'if .sessions[$s] then "1" else "0" end' "$CS_ST")"
  prev_etag="$(jq -r --arg s "$sid" '.sessions[$s].export_etag // empty' "$CS_ST")"
  bytes="$(jq '[.files[].size] | add // 0' "$marker")"
  files="$(jq '.files | length' "$marker")"
  if [ "$known" = 0 ]; then
    CS_NEW=$((CS_NEW + 1))
  elif [ "$okn" -gt 0 ] || [ "$prev_etag" != "$etag" ]; then
    CS_UPD=$((CS_UPD + 1))
  fi
  _cs_st '.sessions[$s] = ({export_etag: $e, run_id: $r, run_key: $k, folder: $f, groups: $g, exclude: $x, files: $n, bytes: $b, verified_at: $at}
            + ($m[0] | if .layout == 2 then {layout, unpacked, archives} else {} end))
          | del(.failures[$s])' \
    --arg s "$sid" --arg e "$etag" --argjson r "${run_id:-null}" --arg k "$run_key" --arg f "$folder" --arg g "$mgroups" \
    --argjson x "$xrec" --argjson n "$files" --argjson b "$bytes" --arg at "$now" --slurpfile m "$marker"
  _cs_save
  _cs_net_ok
  [ "${CITT_JSON:-0}" = 1 ] || [ "$nneed" = 0 ] \
    || printf 'Session %s: %s/%s, %s, %s\n' "$sid" "$run_key" "$folder" "$(_cs_n "$okn" file files)" "$(_cs_bytes "$okbytes")"
}

# --- run-level files -----------------------------------------------------------------

# _cs_run_get PATH DEST: one run-level file into DEST.tmp, renamed on success. Sets CS_RG to "ok",
# "same", "absent" (404), "net" (no response) or "err".
CS_RG=""
_cs_run_get() {
  local path="$1" dest="$2"
  HTTP_OUT="$dest.tmp"
  http GET "$path"
  case "$CODE" in
    2??)
      if [ -f "$dest" ] && cmp -s "$dest.tmp" "$dest"; then
        rm -f "$dest.tmp"
        CS_RG=same
      else
        mv -f "$dest.tmp" "$dest" && CS_RG=ok
      fi
      ;;
    404)
      rm -f "$dest.tmp"
      CS_RG=absent
      ;;
    401)
      rm -f "$dest.tmp"
      : >"$RESP"
      fail_out 3 "not signed in or the token expired; run: citt auth"
      ;;
    000)
      rm -f "$dest.tmp"
      CS_RG=net
      ;;
    *)
      rm -f "$dest.tmp"
      CS_RG=err
      ;;
  esac
}

# _cs_checksums RUNDIR: checksums.sha256 over the run-level files and every verified session file.
_cs_checksums() {
  local rd="$1" out="$1/checksums.sha256.tmp" f
  : >"$out"
  {
    for f in $CS_RUN_FILES; do
      [ -f "$rd/$f" ] && printf '%s  %s\n' "$(sha256_of "$rd/$f")" "$f"
    done
    if [ -d "$rd/schema" ]; then
      for f in "$rd"/schema/*.schema.json; do
        [ -f "$f" ] && printf '%s  schema/%s\n' "$(sha256_of "$f")" "$(basename "$f")"
      done
    fi
    for f in "$rd"/*/.citt-session.json; do
      [ -f "$f" ] || continue
      jq -r '.folder as $d | .files[] | "\(.sha256)  \($d)/\(.path)"' "$f" 2>/dev/null
    done
    # TASK-1615: the run files (the screenshot of a failed install step), as the zip lists them
    for f in "$rd"/run-files/*; do
      [ -f "$f" ] || continue
      case "$f" in *.tmp) continue ;; esac
      printf '%s  run-files/%s\n' "$(sha256_of "$f")" "$(basename "$f")"
    done
  } | sort -k2 >"$out"
  mv -f "$out" "$rd/checksums.sha256"
}

# _cs_run_files ID RUN_KEY RUN_ETAG: README.md, run.json, citations.jsonl, app.json and the schemas.
_cs_run_files() {
  local id="$1" rk="$2" etag="$3" rd n readme="" s errs=0 rg
  _cs_segment "$rk" || {
    err "$CITT_CMD: run $id has an unsafe run key: $rk"
    CS_INTEG=$((CS_INTEG + 1))
    return
  }
  rd="$CS_DIR/$rk"
  mkdir -p "$rd" || {
    _cs_abort 1 "cannot create $rd"
    return
  }
  # The groups on disk: this call's and those recorded for the run's sessions.
  rg="$(_cs_norm_groups "$CS_GROUPS,$(jq -r --arg i "$id" '[.sessions // {} | .[] | select((.run_id | tostring) == $i) | .groups // empty] | join(",")' "$CS_ST")")"
  [ -n "$rg" ] || rg="$CS_GROUPS"
  for n in $CS_RUN_FILES; do
    _cs_run_get "$CITT_V1/capture-runs/$id/export/$n?groups=$(urlenc "$rg")" "$rd/$n"
    case "$CS_RG" in
      ok) [ "$n" != README.md ] || readme=changed ;;
      same | absent) ;;
      net)
        _cs_run_netfail "$id" "$rk" "$n"
        return
        ;;
      *)
        err "$CITT_CMD: run $rk: $n failed: the server could not answer; the next sync fetches it again"
        errs=$((errs + 1))
        ;;
    esac
  done
  for s in $CS_SCHEMAS; do
    [ -n "$readme" ] || [ -f "$rd/schema/$s.schema.json" ] || readme=missing
  done
  if [ -n "$readme" ]; then
    mkdir -p "$rd/schema"
    for s in $CS_SCHEMAS; do
      _cs_run_get "$CITT_V1/capture-export/schema/$s.schema.json" "$rd/schema/$s.schema.json"
      case "$CS_RG" in
        ok | same | absent) ;;
        net)
          _cs_run_netfail "$id" "$rk" "schema/$s.schema.json"
          return
          ;;
        *) errs=$((errs + 1)) ;;
      esac
    done
  fi
  _cs_checksums "$rd"
  if [ "$errs" -gt 0 ]; then
    CS_SERVER_ERR=$((CS_SERVER_ERR + 1))
    return
  fi
  _cs_st '.runs[$i] = {run_key: $k, run_etag: $e, fetched_at: $at} | del(.runs_pending[$i])' \
    --arg i "$id" --arg k "$rk" --arg e "$etag" --arg at "$(_cs_now_iso)"
  _cs_save
  _cs_net_ok
}

# _cs_run_netfail ID RUN_KEY FILE: a run-level file got no answer (NP-1340): the run stays in runs_pending, the line names
# the run and the failure class, and the sync goes on with the next run.
_cs_run_netfail() {
  local cls nl
  cls="$(_net_class)"
  nl="$(_net_line)"
  _cs_checksums "$CS_DIR/$2"
  _cs_st '.runs_pending[$i] = ((.runs_pending[$i] // {run_key: $k, since: $at}) + {last_error: $m, curl_exit: $rc, at: $at})' \
    --arg i "$1" --arg k "$2" --arg at "$(_cs_now_iso)" --arg m "${nl%%; check the network*}" --argjson rc "${NET_RC:-0}"
  _cs_save
  err "$CITT_CMD: run $2: $3: ${nl%%; check the network*}; the next sync fetches it again"
  _cs_neterr "run $1 $3" "$cls" "$RETRIED" "$NET_RC" "$NET_REASON" "" "$1"
}

# _cs_scripts: NP-1952. The script outputs of a run are their own archive, downloaded apart from the session files. Without
# --scripts the sync lists those of the runs it touched (from their download lists) with size and sha256; with --scripts it
# runs `citt script-pull RUN --dir DIR` for every run of the folder (of --run when given), which writes
# DIR/<run key>/<session>/script-outputs/<name>@<version>/ into each session folder (D16, NP-1965: one script run per
# session). A run with no script run, and a session with no output, is skipped.
CS_SO_LISTED=0
CS_SO_PULLED=0
CS_SO_FAILED=0
_cs_scripts() {
  local f id rk srid b size sha out rc line
  : >"$_CITT_TMP/so.lines"
  if [ "$CS_SCRIPTS" != 1 ]; then
    for f in "$_CITT_TMP"/so.*; do
      if [ ! -f "$f" ] || [ "$f" = "$_CITT_TMP/so.lines" ]; then continue; fi
      while IFS=$'\t' read -r id rk srid b size sha; do
        [ -n "$id" ] || continue
        CS_SO_LISTED=$((CS_SO_LISTED + 1))
        printf 'Script output of %s: %s, %s bytes, sha256 %s; not downloaded; get it: citt script-pull %s --dir %s (or sync with --scripts)\n' \
          "$rk" "$b" "$size" "$sha" "$id" "$(shq "$CS_DIR")" >>"$_CITT_TMP/so.lines"
      done <"$f"
    done
    return 0
  fi
  # shellcheck source=lib/cmd-script.sh disable=SC1091
  [ "$(type -t cmd_script_pull)" = function ] || . "$CITT_LIB/cmd-script.sh"
  for id in $(jq -r --arg rids "$CS_RIDS" '($rids | split("\n") | map(select(. != ""))) as $only
      | [(.runs // {} | keys[]), (.runs_pending // {} | keys[])] | unique[]
      | select(($only | length) == 0 or (. as $i | $only | index($i)))' "$CS_ST"); do
    out="$( (
      CITT_JSON=0 RESP="$_CITT_TMP/so.resp" HDRS="$_CITT_TMP/so.hdrs" HTTP_OUT="" HTTP_RESUME=0 HTTP_EXTRA_ARGS="" \
        HTTP_HEADERS="" HTTP_RETRY=auto HTTP_DEADLINE="" HTTP_MAX_TIME=""
      : >"$HDRS"
      cmd_script_pull "$id" --dir "$CS_DIR"
    ) 2>"$_CITT_TMP/so.err")"
    rc=$?
    # NP-1965: one Wrote line per session pulled (exit 0, or 5 when another session of the run has no output)
    while IFS= read -r line; do
      case "$line" in
        Wrote*)
          CS_SO_PULLED=$((CS_SO_PULLED + 1))
          printf 'Script output: %s\n' "$line" >>"$_CITT_TMP/so.lines"
          ;;
      esac
    done <<<"$out"
    case "$rc" in
      0)
        case "$out" in
          *Wrote*) ;;
        esac
        ;;
      4 | 5) ;; # no script run, or a session with no stored output (its status names why: citt script-status RUN)
      *)
        CS_SO_FAILED=$((CS_SO_FAILED + 1))
        CS_SERVER_ERR=$((CS_SERVER_ERR + 1))
        err "$CITT_CMD: the script output of run $id: $(tail -n1 "$_CITT_TMP/so.err" | sed 's/^citt script-pull: //')"
        ;;
    esac
  done
}

# --- run files (TASK-1615) -----------------------------------------------------------
# A run file is a file of a run outside its sessions: the screenshot of the phone at a Play Store install step that ended
# without the app (kind install_evidence). A run that failed at its first install has no session, so the session feed never
# names it. The lists come from one POST /capture-runs/files-summary per 500 runs (database only), each file from
# GET /capture-runs/ID/run-files/NAME with the bearer token, into <run key>/run-files/NAME.

# _cs_rf_name NAME: true for a name of one path segment made of lower-case letters, digits, ".", "_" and "-" that ends in .png.
_cs_rf_name() {
  case "$1" in '' | .* | -* | */* | *\\* | *[!a-z0-9._-]*) return 1 ;; esac
  case "$1" in *.png) return 0 ;; esac
  return 1
}

# _cs_rf_summary IDS_FILE OUT: the run files of the run ids in IDS_FILE (one per line) as lines "id<TAB>run key<TAB>name<TAB>
# size<TAB>sha256" in OUT. Returns 1, with OUT empty, when the service gave no list (an older service, a refusal, no answer):
# nothing of the sync or of the list depends on it.
_cs_rf_summary() {
  local ids="$1" out="$2" part body keep="$RESP" rc=0
  : >"$out"
  [ -s "$ids" ] || return 0
  RESP="$_CITT_TMP/rf.resp"
  while IFS= read -r part; do
    body="$(tmpfile rf_body.json)"
    jq -nc --argjson ids "$part" '{run_ids: $ids}' >"$body"
    http POST "$CITT_V1/capture-runs/files-summary" "$body"
    case "$CODE" in
      2??)
        jq -r '.runs[]? | select(.access == "ok" and (.run_files | type) == "array") | . as $r | .run_files[]
          | select(.kind == "install_evidence" and (.name | type) == "string" and (.sha256 | type) == "string" and (.bytes | type) == "number")
          | [($r.run_id | tostring), $r.run_key, .name, (.bytes | tostring), .sha256] | @tsv' "$RESP" >>"$out" 2>/dev/null || rc=1
        jq -e 'any(.runs[]?; has("run_files"))' "$RESP" >/dev/null 2>&1 || rc=1
        ;;
      *) rc=1 ;;
    esac
  done < <(sort -n -u "$ids" | jq -R -s -c 'split("\n") | map(select(test("^[0-9]+$")) | tonumber) | [range(0; length; 500) as $i | .[$i:$i + 500]] | .[]')
  RESP="$keep"
  return "$rc"
}

# _cs_rf_get ID RUN_KEY: the run files of run ID listed in rf.tsv, each downloaded unless the stored file has the listed
# sha256. A file whose bytes differ from the listed sha256 is not kept (exit 11); a request that fails leaves the run in
# runs_pending, so the next sync asks again.
_cs_rf_get() {
  local id="$1" rk="$2" rid key name size sha dest got failed=0
  [ -s "$_CITT_TMP/rf.tsv" ] || return 0
  _cs_segment "$rk" || return 0
  while IFS=$'\t' read -r rid key name size sha; do
    [ "$rid" = "$id" ] || continue
    _cs_rf_name "$name" || continue
    dest="$CS_DIR/$rk/run-files/$name"
    if [ -f "$dest" ] && [ "$(sha256_of "$dest")" = "$sha" ]; then continue; fi
    mkdir -p "$CS_DIR/$rk/run-files" || {
      _cs_abort 1 "cannot create $CS_DIR/$rk/run-files"
      return
    }
    HTTP_OUT="$dest.tmp"
    http GET "$CITT_V1/capture-runs/$id/run-files/$name"
    HTTP_OUT=""
    case "$CODE" in
      2??)
        got="$(sha256_of "$dest.tmp")"
        if [ "$got" = "$sha" ]; then
          mv -f "$dest.tmp" "$dest"
          [ "${CITT_JSON:-0}" = 1 ] || printf 'Run file: %s/run-files/%s, %s\n' "$rk" "$name" "$(_cs_bytes "$size")"
        else
          rm -f "$dest.tmp"
          err "$CITT_CMD: run $rk: run-files/$name: the downloaded bytes differ from the listed sha256; the file was not kept"
          CS_INTEG=$((CS_INTEG + 1))
          failed=1
        fi
        ;;
      401)
        rm -f "$dest.tmp"
        : >"$RESP"
        fail_out 3 "not signed in or the token expired; run: citt auth"
        ;;
      000)
        rm -f "$dest.tmp"
        _cs_run_netfail "$id" "$rk" "run-files/$name"
        return
        ;;
      *)
        rm -f "$dest.tmp"
        err "$CITT_CMD: run $rk: run-files/$name failed: the server could not answer; the next sync fetches it again"
        CS_SERVER_ERR=$((CS_SERVER_ERR + 1))
        failed=1
        ;;
    esac
  done <"$_CITT_TMP/rf.tsv"
  [ -d "$CS_DIR/$rk/run-files" ] && _cs_checksums "$CS_DIR/$rk"
  if [ "$failed" = 1 ]; then
    _cs_st '.runs_pending[$i] = ((.runs_pending[$i] // {run_key: $k, since: $at}) + {last_error: "a run file was not fetched", at: $at})' \
      --arg i "$id" --arg k "$rk" --arg at "$(_cs_now_iso)"
    _cs_save
  fi
}

# _cs_runs RESET: refreshes the run-level files of every run touched in this sync, of every run in runs_pending (a run
# whose files a sync has not fetched in full, NP-1340), and of every local run whose run_etag moved in
# GET /capture-runs?changed_after=.
_cs_runs() {
  local after hw cursor="" all id rk etag want listfail=0
  all="$(tmpfile runs.jsonl)"
  hw="$(jq -r '.runs_high_water // empty' "$CS_ST")"
  if [ "$1" = 0 ] && [ -n "$hw" ]; then
    after="$(_cs_minus_overlap "$hw")"
  else
    after="${CS_SINCE:-$CS_EPOCH}"
  fi
  while :; do
    if [ -n "$cursor" ]; then
      http GET "$CITT_V1/capture-runs?limit=200&cursor=$(urlenc "$cursor")&changed_after=$(urlenc "$after")$(_cs_pid_query)"
    else
      http GET "$CITT_V1/capture-runs?limit=200&changed_after=$(urlenc "$after")$(_cs_pid_query)"
    fi
    case "$CODE" in
      2??) ;;
      401) fail_http ;;
      000)
        # NP-1340: the touched and pending runs are fetched without the list; the cursor stays.
        local nl
        nl="$(_net_line)"
        err "$CITT_CMD: the run list: ${nl%%; check the network*}; runs that changed are refreshed on the next sync"
        _cs_neterr "run list" "$(_net_class)" "$RETRIED" "$NET_RC" "$NET_REASON"
        listfail=1
        [ "$CS_ABORT" = 0 ] || return
        break
        ;;
      *)
        err "$CITT_CMD: the server could not answer for the run list; run files are refreshed on the next sync"
        CS_SERVER_ERR=$((CS_SERVER_ERR + 1))
        break
        ;;
    esac
    jq -c '.runs[] | {experiment_id, run_key, run_etag, changed_at, state}' "$RESP" >>"$all" 2>/dev/null
    cursor="$(body_field '.next_cursor')"
    [ -n "$cursor" ] || break
  done
  # NP-1340: a run pending for 7 days (its run files refused every day, or the run gone) leaves the pending list.
  local stale
  stale="$(jq -r --argjson now "$(now_s)" "$CS_JQ_TS"' .runs_pending // {} | to_entries[]
    | select((.value.since | ts) < $now - 7 * 86400) | "\(.key)\t\(.value.run_key)"' "$CS_ST")"
  if [ -n "$stale" ]; then
    while IFS=$'\t' read -r id rk; do
      err "$CITT_CMD: run $rk: its run files were not fetched in 7 days; it leaves the pending list"
      _cs_st 'del(.runs_pending[$i])' --arg i "$id"
    done <<<"$stale"
    _cs_save
  fi
  # Targets: touched runs, pending runs and local runs whose run_etag moved; only runs inside --run and of --session.
  want="$(tmpfile run_targets)"
  jq -r -n --slurpfile st "$CS_ST" --rawfile touched "$_CITT_TMP/touched" --arg rids "$CS_RIDS" \
    --arg srids "$CS_SRIDS" --argjson sonly "$([ -n "$CS_SESSIONS" ] && printf 1 || printf 0)" '
    ($rids | split("\n") | map(select(. != ""))) as $only
    | ($srids | split("\n") | map(select(. != ""))) as $sonly_runs
    | ($touched | split("\n") | map(select(. != "") | split("\t") | {id: .[0], key: .[1]})) as $t
    | [inputs] as $listed
    | ($listed | map({key: (.experiment_id | tostring), value: .}) | from_entries) as $by
    | ( [$t[] | select(.id != "") | {id, key: ($by[.id].run_key // .key), etag: ($by[.id].run_etag // "")}]
      + [($st[0].runs_pending // {}) | to_entries[] | {id: .key, key: ($by[.key].run_key // .value.run_key),
         etag: ($by[.key].run_etag // $st[0].runs[.key].run_etag // "")}]
      + [$listed[] | (.experiment_id | tostring) as $i | select($st[0].runs[$i] != null and $st[0].runs[$i].run_etag != .run_etag)
         | {id: $i, key: .run_key, etag: .run_etag}] )
    | unique_by(.id)[] | select(($only | length) == 0 or (.id as $i | $only | index($i)))
    | select($sonly == 0 or (.id as $i | $sonly_runs | index($i)))
    | [.id, .key, .etag] | @tsv' "$all" >"$want" 2>/dev/null
  # TASK-1615: the run files of the failed runs of the list and of the runs of --run; a run with one is a target, so its
  # folder has run.json beside run-files/ (a run that failed at its first install has no session and is in no other list)
  local rfids
  rfids="$(tmpfile rf_ids)"
  jq -r -s --slurpfile st "$CS_ST" --arg rids "$CS_RIDS" --arg srids "$CS_SRIDS" --argjson sonly "$([ -n "$CS_SESSIONS" ] && printf 1 || printf 0)" '
    ($rids | split("\n") | map(select(. != ""))) as $only
    | ($srids | split("\n") | map(select(. != ""))) as $sonly_runs
    # a run of --run that no sync has stored yet is asked too (a run that failed before the last sync is in no run list),
    # and so is a pending run (a run file request that failed)
    | ([.[] | select(.state == "failed") | .experiment_id | tostring] + [$only[] | select($st[0].runs[.] == null)]
       + [($st[0].runs_pending // {}) | keys[]]) | unique[]
    | select(($only | length) == 0 or (. as $i | $only | index($i)))
    | select($sonly == 0 or (. as $i | $sonly_runs | index($i)))' "$all" >"$rfids" 2>/dev/null
  _cs_rf_summary "$rfids" "$_CITT_TMP/rf.tsv" || true
  if [ -s "$_CITT_TMP/rf.tsv" ]; then
    # a run is added to the targets while a listed file is absent from its folder or has another sha256
    local rfneed rname rsha
    rfneed="$(tmpfile rf_need)"
    while IFS=$'\t' read -r id rk rname _ rsha; do
      _cs_rf_name "$rname" || continue
      _cs_segment "$rk" || continue
      if [ ! -f "$CS_DIR/$rk/run-files/$rname" ] || [ "$(sha256_of "$CS_DIR/$rk/run-files/$rname")" != "$rsha" ]; then
        printf '%s\t%s\n' "$id" "$rk" >>"$rfneed"
      fi
    done <"$_CITT_TMP/rf.tsv"
    cp "$want" "$rfneed.have"
    jq -r -R -s --rawfile want "$rfneed.have" --slurpfile listed "$all" '
      ($want | split("\n") | map(select(. != "") | split("\t")[0])) as $have
      | ($listed | map({key: (.experiment_id | tostring), value: (.run_etag // "")}) | from_entries) as $etag
      | [split("\n")[] | select(. != "") | split("\t") | {id: .[0], key: .[1]}] | unique_by(.id)[]
      | select(.id as $i | $have | index($i) | not) | [.id, .key, ($etag[.id] // "")] | @tsv' "$rfneed" >"$rfneed.add" 2>/dev/null
    cat "$rfneed.add" >>"$want"
  fi
  while IFS=$'\t' read -r id rk etag; do
    [ -n "$id" ] || continue
    _cs_run_files "$id" "$rk" "$etag"
    [ "$CS_ABORT" = 0 ] || return
    _cs_rf_get "$id" "$rk"
    [ "$CS_ABORT" = 0 ] || return
  done <"$want"
  # A verify leaves the cursor as it was, and so does a run list that got no answer.
  [ "$CS_VERIFY" = 0 ] || return 0
  [ "$listfail" = 0 ] || return 0
  hw="$(jq -r -s --arg old "$hw" "$CS_JQ_TS"' (map(.changed_at) + [$old] | map(select(. != null and . != "")) | max_by(ts)) // empty' "$all")"
  [ -z "$hw" ] || _cs_st '.runs_high_water = $h' --arg h "$hw"
}

# --- the sync ------------------------------------------------------------------------

_cs_sync() {
  local start reset=0 old after hw feed todo cursor row n
  start="$(now_s)"
  : >"$_CITT_TMP/touched"
  : >"$_CITT_TMP/dropped"
  : >"$_CITT_TMP/neterrs.jsonl"
  if [ "$CS_DRY" = 0 ]; then
    mkdir -p "$CS_META" 2>/dev/null || die 1 "cannot create $CS_META"
    chmod 700 "$CS_META" 2>/dev/null || true
    if ! _cs_lock; then
      printf 'another sync is running for %s; this one exits\n' "$CS_DIR"
      exit 0
    fi
  fi
  need_auth
  call GET "$CITT_V1/me"
  local account
  account="$(body_field '.email')"
  [ -n "$account" ] || die 1 "unexpected response from the server"
  CS_ST=""
  _cs_state_load
  old="$(jq -r '.account // empty' "$CS_ST")"
  if [ -n "$old" ] && [ "$old" != "$account" ]; then
    die 2 "$CS_DIR holds the captures of $old, and the plugin is signed in as $account; sign in as $old (citt auth) or sync into another --dir"
  fi
  old="$(jq -r '.host // empty' "$CS_ST")"
  if [ -n "$old" ] && [ "$old" != "$CITT_HOST" ]; then
    die 2 "$CS_DIR holds captures from another server; sync into another --dir"
  fi
  E_KIND=project
  E_PROJECT_ID="$(printf '%s' "$CS_PROJECTS" | tr '\n' ' ' | sed 's/ *$//')"
  _cs_resolve_projects
  _cs_resolve_runs
  local filters
  filters="$(_cs_filters_json)"
  # A verify neither records its filters nor moves the cursor.
  # A state from before --exclude has no filters.exclude: the same as none.
  if [ "$CS_VERIFY" = 0 ] && ! jq -e --argjson f "$filters" '(.filters | if . == null then null else {exclude: [], sessions: []} + . end) == $f' "$CS_ST" >/dev/null; then
    # New filters: list every session again; sessions already on disk are skipped by export_etag.
    [ "$(jq -c '.filters' "$CS_ST")" = null ] || reset=1
    _cs_st '.filters = $f | .high_water = (if $r == 1 then null else .high_water end) | .runs_high_water = (if $r == 1 then null else .runs_high_water end)' \
      --argjson f "$filters" --argjson r "$reset"
  fi
  _cs_st '.account = $a | .host = $h' --arg a "$account" --arg h "$CITT_HOST"
  _cs_save
  CS_FILTER_Q="$(_cs_pid_query)"
  for n in $CS_RIDS; do CS_FILTER_Q="$CS_FILTER_Q&run_id=$n"; done

  # The feed, from high_water minus the overlap.
  hw="$(jq -r '.high_water // empty' "$CS_ST")"
  if [ -n "$hw" ]; then after="$(_cs_minus_overlap "$hw")"; else after="${CS_SINCE:-$CS_EPOCH}"; fi
  feed="$(tmpfile feed.jsonl)"
  cursor=""
  E_KIND=project
  while :; do
    if [ -n "$cursor" ]; then
      call GET "$CITT_V1/capture-sessions?limit=200&cursor=$(urlenc "$cursor")$CS_FILTER_Q"
    else
      call GET "$CITT_V1/capture-sessions?changed_after=$(urlenc "$after")&limit=200$CS_FILTER_Q"
    fi
    jq -c '.sessions[]' "$RESP" >>"$feed" 2>/dev/null || die 1 "unexpected response from the server"
    cursor="$(body_field '.next_cursor')"
    [ -n "$cursor" ] || break
  done
  if [ -n "$CS_SESSIONS" ]; then
    if [ -n "$hw" ]; then _cs_resolve_sessions "$feed" 0; else _cs_resolve_sessions "$feed" 1; fi
  fi

  # What to process: feed rows, then due retries, then (with --verify) every session on disk of --run;
  # with --session only the resolved sessions.
  todo="$(tmpfile todo.jsonl)"
  jq -c -n --slurpfile st "$CS_ST" --argjson now "$(now_s)" --argjson verify "$CS_VERIFY" --arg rids "$CS_RIDS" \
    --arg sids "$CS_SIDS" --argjson sonly "$([ -n "$CS_SESSIONS" ] && printf 1 || printf 0)" "$CS_JQ_TS"'
    ($rids | split("\n") | map(select(. != ""))) as $only
    | ($sids | split("\n") | map(select(. != ""))) as $sonly_ids
    | [inputs] as $feed | ($feed | map(.session_id | tostring)) as $ids
    | ($feed | map(. + {src: "feed"}))
      + [($st[0].failures // {}) | to_entries[] | select(.key as $k | $ids | index($k) | not)
         | select((.value.next_try_at | ts) <= $now) | {session_id: (.key | tonumber), run_id: .value.run_id, src: "retry"}]
      + (if $verify == 1 then [($st[0].sessions // {}) | to_entries[] | select(.key as $k | $ids | index($k) | not)
         | select(($only | length) == 0 or (.value.run_id | tostring) as $r | $only | index($r))
         | {session_id: (.key | tonumber), run_id: .value.run_id, src: "verify"}] else [] end)
    | map(select($sonly == 0 or (.session_id | tostring) as $s | $sonly_ids | index($s)))
    | reduce .[] as $r ({seen: {}, out: []}; if .seen[$r.session_id | tostring] then . else .seen[$r.session_id | tostring] = true | .out += [$r] end)
    | .out[]' "$feed" >"$todo"

  local seen sid etag src skip pending=0 nowiso lay
  seen="$(tmpfile seen_at)"
  nowiso="$(now_s)"
  while IFS= read -r row <&3; do
    [ "$CS_ABORT" = 0 ] || break
    sid="$(jq -r '.session_id' <<<"$row")"
    etag="$(jq -r '.export_etag // empty' <<<"$row")"
    src="$(jq -r '.src' <<<"$row")"
    skip=0
    if [ "$src" = feed ] && [ "$CS_VERIFY" = 0 ]; then
      lay="$(jq -r '.layout // empty' <<<"$row")"
      [ -n "$lay" ] || lay="$(jq -r --arg s "$sid" '.sessions[$s].layout // 1' "$CS_ST")"
      skip="$(jq -r --arg s "$sid" --arg e "$etag" --arg g "$(_cs_groups_of "$lay")" --argjson xs "$CS_EXCL_JSON" --argjson now "$nowiso" \
        --argjson up "$CS_UNPACK" "$CS_JQ_TS"'
        (.sessions[$s].groups // "" | split(",")) as $have
        | if .sessions[$s].export_etag == $e and ($g | split(",") | all(. as $x | $have | index($x)))
            and (.sessions[$s].exclude // [] | all(. as $p | $xs | index($p)))
            and ((.sessions[$s].layout // 1) != 2 or (.sessions[$s].unpacked == ($up == 1))) and (.failures[$s] == null) then "done"
        elif .failures[$s] != null and .failures[$s].export_etag == $e and ((.failures[$s].next_try_at | ts) > $now) then "wait"
        else "0" end' "$CS_ST")"
      if [ "$skip" = "done" ]; then
        local folder rk
        rk="$(jq -r --arg s "$sid" '.sessions[$s].run_key' "$CS_ST")"
        folder="$(jq -r --arg s "$sid" '.sessions[$s].folder' "$CS_ST")"
        [ "$(jq -r '.export_etag // empty' "$CS_DIR/$rk/$folder/.citt-session.json" 2>/dev/null)" = "$etag" ] || skip=0
      fi
    fi
    case "$skip" in
      done | wait) ;;
      *) _cs_session "$row" ;;
    esac
    [ "$CS_ABORT" = 0 ] || break
    [ "$src" != feed ] || jq -r '.changed_at // empty' <<<"$row" >>"$seen"
  done 3<"$todo"

  if [ "$CS_DRY" = 1 ]; then
    printf 'Would download %s, %s, %s.\n' "$(_cs_n "$CS_DRY_SESS" session sessions)" "$(_cs_n "$CS_DRY_FILES" file files)" "$(_cs_bytes "$CS_DRY_BYTES")"
    return 0
  fi

  # high_water: the latest change processed in feed order.
  local newhw
  newhw="$(jq -R -r -s --arg old "$hw" "$CS_JQ_TS"' split("\n") + [$old] | map(select(. != "")) | (max_by(ts) // empty)' "$seen")"
  [ -z "$newhw" ] || [ "$CS_VERIFY" = 1 ] || _cs_st '.high_water = $h' --arg h "$newhw"
  _cs_save

  [ "$CS_ABORT" != 0 ] || _cs_runs "$reset"
  _cs_save
  [ "$CS_ABORT" != 0 ] || [ "$CS_DRY" = 1 ] || _cs_scripts

  # Summary, log line and exit code.
  local secs code=0 summary nfail
  secs=$(($(now_s) - start))
  nfail="$(jq '.failures | length' "$CS_ST")"
  if [ "$CS_ABORT" != 0 ]; then
    code="$CS_ABORT"
  elif [ "$CS_INTEG" -gt 0 ]; then
    code=11
  elif [ "$CS_NET_ERRS" -gt 0 ]; then
    code=9
  elif [ "$nfail" -gt 0 ] || [ "$CS_SERVER_ERR" -gt 0 ]; then
    code=8
  fi
  summary="$(_cs_n "$CS_NEW" "new session" "new sessions"), $CS_UPD updated, $(_cs_n "$CS_FILES" file files), $(_cs_bytes "$CS_BYTES") in $(_cs_dur "$secs"); $nfail failed"
  local errors dropped
  errors="$(jq -c '[.failures | to_entries[] | {session_id: (.key | tonumber), run_key: .value.run_key, folder: .value.folder,
    error: .value.last_error, exit: .value.exit, attempts: .value.attempts, next_try_at: .value.next_try_at}
    + (if .value.curl_exit != null then {curl_exit: .value.curl_exit, curl_message: .value.curl_message} else {} end)]' "$CS_ST")"
  local neterrs pending
  neterrs="$(jq -s -c '.' "$_CITT_TMP/neterrs.jsonl" 2>/dev/null)"
  [ -n "$neterrs" ] || neterrs='[]'
  pending="$(jq -c '[.runs_pending // {} | to_entries[] | {run_id: (.key | tonumber), run_key: .value.run_key}]' "$CS_ST")"
  dropped="$(jq -R -s -c 'split("\n") | map(select(. != "") | split("\t") | {session_id: (.[0] | tonumber), path: .[1]})' "$_CITT_TMP/dropped")"
  jq -nc --arg at "$(_cs_now_iso)" --argjson code "$code" --argjson new "$CS_NEW" --argjson upd "$CS_UPD" \
    --argjson files "$CS_FILES" --argjson bytes "$CS_BYTES" --argjson secs "$secs" --argjson failed "$nfail" \
    --arg hw "$(jq -r '.high_water // empty' "$CS_ST")" --arg summary "$summary" --arg abort "$CS_ABORT_MSG" \
    --argjson errors "$errors" --argjson dropped "$dropped" --argjson verify "$CS_VERIFY" --argjson neterrs "$neterrs" \
    --argjson pending "$pending" --argjson so_listed "$CS_SO_LISTED" --argjson so_pulled "$CS_SO_PULLED" \
    --argjson so_failed "$CS_SO_FAILED" --argjson so_on "$CS_SCRIPTS" \
    '{at: $at, script_outputs: {scripts: ($so_on == 1), listed: $so_listed, pulled: $so_pulled, failed: $so_failed}, exit: $code, new: $new, updated: $upd, files: $files, bytes: $bytes, seconds: $secs, failed: $failed,
      high_water: (if $hw == "" then null else $hw end), summary: $summary, error: (if $abort == "" then null else $abort end),
      verify: ($verify == 1), failures: $errors, kept_files: $dropped, network_errors: $neterrs, runs_pending: $pending}' >>"$CS_META/log.jsonl"

  if [ "${CITT_JSON:-0}" = 1 ]; then
    tail -n1 "$CS_META/log.jsonl" | jq -c --arg d "$CS_DIR" '{schema: "citt.plugin.capture-sync/1", dir: $d} + .'
  else
    printf '%s\n' "$summary"
    [ ! -s "$_CITT_TMP/so.lines" ] || cat "$_CITT_TMP/so.lines"
    if [ "$CS_VERIFY" = 1 ]; then
      printf 'Verified %s, %s; %s downloaded again.\n' "$(_cs_n "$CS_VER_SESS" session sessions)" "$(_cs_n "$CS_VER_FILES" file files)" "$(_cs_n "$CS_FILES" file files)"
    fi
    if [ -s "$_CITT_TMP/dropped" ]; then
      printf 'Kept %s that the server no longer lists (a re-ingest replaced them): %s\n' \
        "$(_cs_n "$(wc -l <"$_CITT_TMP/dropped" | tr -d ' ')" file files)" "$(cut -f2 "$_CITT_TMP/dropped" | paste -sd, - | sed 's/,/, /g')"
    fi
  fi
  if [ "$nfail" -gt 0 ]; then
    jq -r '.failures | to_entries[] | "session \(.key)\(if .value.run_key != "" and .value.run_key != null then " (\(.value.run_key)/\(.value.folder))" else "" end): \(.value.last_error); next try \(.value.next_try_at), attempt \(.value.attempts)"' "$CS_ST" \
      | while IFS= read -r n; do err "$CITT_CMD: $n"; done
    err "$CITT_CMD: failed sessions are tried again by the next sync after their wait; see: citt capture-sync --dir $(shq "$CS_DIR") --status"
  fi
  [ -z "$CS_ABORT_MSG" ] || err "$CITT_CMD: $CS_ABORT_MSG"
  exit "$code"
}

# --- status --------------------------------------------------------------------------

# _cs_timer_info: one JSON object describing the installed timer, or null.
_cs_timer_info() {
  local meta="$CS_META/timer.json" kind name state="" copy_v plugin_v
  [ -s "$meta" ] || {
    printf 'null'
    return
  }
  kind="$(jq -r '.kind' "$meta")"
  name="$(jq -r '.name' "$meta")"
  case "$kind" in
    systemd)
      state="$(systemctl --user is-active "$name" 2>/dev/null | head -n1)"
      ;;
    launchd)
      if launchctl print "gui/$(id -u)/$name" >/dev/null 2>&1; then state=loaded; else state="not loaded"; fi
      ;;
  esac
  copy_v="$(tr -d '\n' <"$CITT_STATE/sync/bin/VERSION" 2>/dev/null)"
  plugin_v="$(_cs_version)"
  jq -c --arg s "${state:-unknown}" --arg cv "${copy_v:-missing}" --arg pv "$plugin_v" '. + {state: $s, copy_version: $cv, plugin_version: $pv}' "$meta"
}

_cs_status() {
  local st="$CS_META/state.json" log="$CS_META/log.jsonl" timer last
  timer="$(_cs_timer_info)"
  if [ ! -s "$st" ]; then
    if [ "${CITT_JSON:-0}" = 1 ]; then
      jq -nc --arg d "$CS_DIR" --argjson t "$timer" '{schema: "citt.plugin.capture-sync-status/1", dir: $d, synced: false, timer: $t}'
    else
      printf 'No sync has run in %s yet; start one: citt capture-sync --dir %s\n' "$CS_DIR" "$(shq "$CS_DIR")"
      [ "$timer" = null ] || _cs_timer_line "$timer"
    fi
    return 0
  fi
  last="null"
  [ ! -s "$log" ] || last="$(tail -n1 "$log")"
  if [ "${CITT_JSON:-0}" = 1 ]; then
    jq -c --arg d "$CS_DIR" --argjson last "$last" --argjson t "$timer" \
      '{schema: "citt.plugin.capture-sync-status/1", dir: $d, synced: true, account, host, filters, high_water,
        sessions: (.sessions | length), runs: ([.sessions[].run_key] | unique | length), bytes: ([.sessions[].bytes] | add // 0),
        failures: [.failures | to_entries[] | {session_id: (.key | tonumber)} + .value], last_run: $last, timer: $t}' "$st"
    return 0
  fi
  printf 'Folder: %s\n' "$CS_DIR"
  jq -r '"Account: \(.account // "-")"' "$st"
  if [ "$last" != null ]; then
    jq -r '"Last run: \(.at | fromdateiso8601 | strftime("%Y-%m-%d %H:%M UTC")), exit \(.exit): \(.summary)"
      + (if .error then "\nLast error: \(.error)" else "" end)' <<<"$last"
  fi
  local bytes
  bytes="$(jq '[.sessions[].bytes] | add // 0' "$st")"
  jq -r --arg b "$(_cs_bytes "$bytes")" '(.sessions | length) as $n | ([.sessions[].run_key] | unique | length) as $r
    | "Downloaded: \($n) session\(if $n == 1 then "" else "s" end) of \($r) run\(if $r == 1 then "" else "s" end), \($b)"' "$st"
  jq -r '"Changes seen up to: \(.high_water // "none yet")"' "$st"
  jq -r '(.failures | length) as $n | if $n == 0 then "Failures: none" else "Failures: \($n)",
    (.failures | to_entries[] | "  session \(.key)\(if (.value.run_key // "") != "" then " (\(.value.run_key)/\(.value.folder))" else "" end): \(.value.last_error); next try \(.value.next_try_at), attempt \(.value.attempts)") end' "$st"
  _cs_timer_line "$timer"
}

# _cs_timer_line TIMER_JSON: the "Timer:" line of --status.
_cs_timer_line() {
  local timer="$1"
  if [ "$timer" = null ]; then
    printf 'Timer: not installed; install one: citt capture-sync --dir %s --install-timer\n' "$(shq "$CS_DIR")"
  else
    jq -r --arg every "$(_cs_dur "$(jq -r '.every_s' <<<"$timer")")" '
      "Timer: " + (if .kind == "systemd" then "systemd user timer \(.name), every \($every), \(.state)"
        elif .kind == "launchd" then "launchd agent \(.name), every \($every), \(.state)"
        else "crontab line printed \(.installed_at), every \($every) (check: crontab -l)" end)
      + "; script copy \(.copy_version), plugin \(.plugin_version)"
      + (if .copy_version != .plugin_version then "; refresh the copy: citt capture-sync --dir \(.dir) --install-timer" else "" end)' <<<"$timer"
  fi
}

# --- timers --------------------------------------------------------------------------

CS_COPY=""

# _cs_copy: scripts/citt and scripts/lib/ copied to $CITT_STATE/sync/bin, the folder a timer runs.
# A plugin update moves the plugin's folder; the copy stays until --install-timer refreshes it.
_cs_copy() {
  local base="$CITT_STATE/sync" new
  new="$base/bin.new.$$"
  mkdir -p "$new/lib" 2>/dev/null || die 1 "cannot create $base"
  if ! { cp "$CITT_LIB/../citt" "$new/citt" && cp "$CITT_LIB"/*.sh "$new/lib/"; }; then
    rm -rf "$new"
    die 1 "cannot copy the script to $base/bin"
  fi
  _cs_version >"$new/VERSION"
  chmod 755 "$new/citt"
  rm -rf "$base/bin.old"
  [ ! -d "$base/bin" ] || mv "$base/bin" "$base/bin.old"
  mv "$new" "$base/bin" || die 1 "cannot write $base/bin"
  rm -rf "$base/bin.old"
  CS_COPY="$base/bin/citt"
}

# _cs_env: KEY=VALUE lines the timer needs: PATH to curl and jq, the token store, and the test host.
_cs_env() {
  local t d path=""
  for t in curl jq flock sha256sum shasum df; do
    d="$(command -v "$t" 2>/dev/null)" || continue
    d="$(dirname "$d")"
    case ":$path:" in *":$d:"*) ;; *) path="$path${path:+:}$d" ;; esac
  done
  for d in /usr/bin /bin /usr/sbin /sbin; do
    case ":$path:" in *":$d:"*) ;; *) path="$path:$d" ;; esac
  done
  printf 'PATH=%s\n' "$path"
  [ -z "${CITT_STATE_DIR:-}" ] || printf 'CITT_STATE_DIR=%s\n' "$CITT_STATE_DIR"
  if [ "$CITT_OVERRIDDEN" = 1 ]; then
    printf 'CITT_TEST_MODE=1\nCITT_API_OVERRIDE=%s\n' "$CITT_HOST"
  fi
}

# _cs_sdq WORD: a systemd-quoted word (backslash, quote, % and $ escaped).
_cs_sdq() {
  printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g' -e 's/\$/$$/g')"
}

# _cs_sdword WORD: WORD as is when plain, else systemd-quoted.
_cs_sdword() {
  case "$1" in
    '' | *[!A-Za-z0-9._:@,+=-]*) _cs_sdq "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

_cs_xml() { printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

_cs_hash() { _cs_str_sha "$CS_DIR" | cut -c1-12; }

# _cs_preflight KIND: runs `citt usage` the way the timer will run the sync; stops with its reason.
_cs_preflight() {
  local out err_f rc kv
  out="$(tmpfile preflight.out)"
  err_f="$(tmpfile preflight.err)"
  local -a setenv
  setenv=()
  while IFS= read -r kv; do
    [ -z "$kv" ] || setenv+=("$kv")
  done < <(_cs_env)
  if [ "$1" = systemd ]; then
    local -a sargs
    sargs=()
    for kv in ${setenv[@]+"${setenv[@]}"}; do sargs+=("--setenv=$kv"); done
    systemd-run --user --wait --pipe --quiet --collect ${sargs[@]+"${sargs[@]}"} "$CS_COPY" usage </dev/null >"$out" 2>"$err_f"
    rc=$?
  else
    launchctl asuser "$(id -u)" env ${setenv[@]+"${setenv[@]}"} "$CS_COPY" usage </dev/null >"$out" 2>"$err_f"
    rc=$?
  fi
  [ "$rc" -eq 0 ] && return 0
  local reason
  reason="$(grep -m1 '^citt ' "$err_f" | sed 's/^citt [a-z-]*: //')"
  [ -n "$reason" ] || reason="$(head -n1 "$err_f")"
  err "$CITT_CMD: the timer's environment cannot use the plugin's sign-in: ${reason:-exit $rc}"
  err "$CITT_CMD: the timer reads the token from the keyring or $CITT_TOKEN_FILE; a keyring locked outside a login session is the common cause. Nothing was installed. On a host without a desktop session, sign in with citt auth --file (the token goes to $CITT_TOKEN_FILE only, read before the keyring) and install again; or keep a terminal open with: citt capture-sync --dir $(shq "$CS_DIR") --watch"
  case "$rc" in 3 | 9) exit "$rc" ;; *) exit 1 ;; esac
}

_cs_write_timer_meta() {
  jq -nc --arg k "$1" --arg n "$2" --arg u "$3" --argjson e "$CS_EVERY" --arg d "$CS_DIR" --arg at "$(_cs_now_iso)" --arg v "$(_cs_version)" \
    '{kind: $k, name: $n, unit: $u, every_s: $e, dir: $d, installed_at: $at, version: $v}' >"$CS_META/timer.json"
}

_cs_install() {
  local os name h
  os="$(uname -s)"
  h="$(_cs_hash)"
  case "$os" in
    Linux)
      { command -v systemctl >/dev/null 2>&1 && command -v systemd-run >/dev/null 2>&1; } \
        || die 1 "systemd is not available here; print a crontab line instead: citt capture-sync --dir $(shq "$CS_DIR") --print-cron"
      ;;
    Darwin)
      command -v launchctl >/dev/null 2>&1 || die 1 "launchctl is not available; print a crontab line instead: citt capture-sync --dir $(shq "$CS_DIR") --print-cron"
      ;;
    *) die 1 "timers are installed on Linux (systemd) and macOS (launchd); print a crontab line instead: citt capture-sync --dir $(shq "$CS_DIR") --print-cron" ;;
  esac
  mkdir -p "$CS_META" 2>/dev/null || die 1 "cannot create $CS_META"
  chmod 700 "$CS_META" 2>/dev/null || true
  _cs_copy
  local args=() a
  while IFS= read -r a; do args+=("$a"); done < <(_cs_args)
  if [ "$os" = Linux ]; then
    _cs_preflight systemd
    local udir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user" execline kv
    name="citt-capture-sync-$h"
    mkdir -p "$udir" || die 1 "cannot create $udir"
    execline="ExecStart=$(_cs_sdq "$CS_COPY") capture-sync"
    for a in ${args[@]+"${args[@]}"}; do
      if [ "$a" = "$CS_DIR" ]; then execline="$execline $(_cs_sdq "$a")"; else execline="$execline $(_cs_sdword "$a")"; fi
    done
    {
      printf '[Unit]\nDescription=citt capture sync into %s\n\n[Service]\nType=oneshot\n' "$(printf '%s' "$CS_DIR" | sed 's/%/%%/g')"
      while IFS= read -r kv; do printf 'Environment=%s\n' "$(_cs_sdq "$kv")"; done < <(_cs_env)
      printf '%s\nNice=10\n' "$execline"
    } >"$udir/$name.service" || die 1 "cannot write $udir/$name.service"
    printf '[Unit]\nDescription=citt capture sync every %s into %s\n\n[Timer]\nOnActiveSec=60\nOnBootSec=300\nOnUnitActiveSec=%s\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n' \
      "$(_cs_dur "$CS_EVERY")" "$(printf '%s' "$CS_DIR" | sed 's/%/%%/g')" "$CS_EVERY" >"$udir/$name.timer" || die 1 "cannot write $udir/$name.timer"
    systemctl --user daemon-reload || die 1 "systemctl --user daemon-reload failed"
    systemctl --user enable --now "$name.timer" || die 1 "systemctl --user enable --now $name.timer failed"
    _cs_write_timer_meta systemd "$name.timer" "$udir/$name.timer"
    printf 'Installed the systemd user timer %s: citt capture-sync runs every %s into %s.\n' "$name.timer" "$(_cs_dur "$CS_EVERY")" "$CS_DIR"
    printf 'It runs the copy at %s and reads the sign-in token where the plugin stores it; no token is in the units.\n' "$CS_COPY"
    printf 'To keep it running while you are logged out, run once: loginctl enable-linger %s\n' "${USER:-\$USER}"
  else
    _cs_preflight launchd
    local adir="$HOME/Library/LaunchAgents" plist kv
    name="com.canitrustthat.citt.capture-sync.$h"
    plist="$adir/$name.plist"
    mkdir -p "$adir" || die 1 "cannot create $adir"
    {
      printf '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
      printf '<plist version="1.0">\n<dict>\n  <key>Label</key>\n  <string>%s</string>\n  <key>ProgramArguments</key>\n  <array>\n' "$name"
      printf '    <string>%s</string>\n    <string>capture-sync</string>\n' "$(_cs_xml "$CS_COPY")"
      for a in ${args[@]+"${args[@]}"}; do printf '    <string>%s</string>\n' "$(_cs_xml "$a")"; done
      printf '  </array>\n  <key>EnvironmentVariables</key>\n  <dict>\n'
      while IFS= read -r kv; do
        printf '    <key>%s</key>\n    <string>%s</string>\n' "${kv%%=*}" "$(_cs_xml "${kv#*=}")"
      done < <(_cs_env)
      printf '  </dict>\n  <key>StartInterval</key>\n  <integer>%s</integer>\n  <key>RunAtLoad</key>\n  <true/>\n' "$CS_EVERY"
      printf '  <key>ProcessType</key>\n  <string>Background</string>\n'
      printf '  <key>StandardOutPath</key>\n  <string>%s</string>\n  <key>StandardErrorPath</key>\n  <string>%s</string>\n' \
        "$(_cs_xml "$CS_META/launchd.log")" "$(_cs_xml "$CS_META/launchd.log")"
      printf '</dict>\n</plist>\n'
    } >"$plist" || die 1 "cannot write $plist"
    launchctl bootout "gui/$(id -u)" "$plist" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$plist" || die 1 "launchctl bootstrap gui/$(id -u) $plist failed"
    _cs_write_timer_meta launchd "$name" "$plist"
    printf 'Installed the launchd agent %s: citt capture-sync runs every %s into %s.\n' "$name" "$(_cs_dur "$CS_EVERY")" "$CS_DIR"
    printf 'It runs the copy at %s and reads the sign-in token from the login keychain; no token is in the agent.\n' "$CS_COPY"
  fi
  printf 'After a plugin update, run the same --install-timer again to refresh the copy. Status: citt capture-sync --dir %s --status\n' "$(shq "$CS_DIR")"
}

_cs_uninstall() {
  local h udir name plist removed=0
  h="$(_cs_hash)"
  udir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  name="citt-capture-sync-$h"
  if [ -f "$udir/$name.timer" ] || [ -f "$udir/$name.service" ]; then
    systemctl --user disable --now "$name.timer" >/dev/null 2>&1 || true
    rm -f "$udir/$name.timer" "$udir/$name.service"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
    printf 'Removed the systemd user timer %s.\n' "$name.timer"
    removed=1
  fi
  plist="$HOME/Library/LaunchAgents/com.canitrustthat.citt.capture-sync.$h.plist"
  if [ -f "$plist" ]; then
    launchctl bootout "gui/$(id -u)" "$plist" >/dev/null 2>&1 || true
    rm -f "$plist"
    printf 'Removed the launchd agent %s.\n' "$(basename "$plist" .plist)"
    removed=1
  fi
  rm -f "$CS_META/timer.json"
  [ "$removed" = 1 ] || printf 'No timer is installed for %s.\n' "$CS_DIR"
  return 0
}

_cs_cron() {
  local m when line a kv
  m=$((CS_EVERY / 60))
  if [ $((CS_EVERY % 60)) -ne 0 ]; then
    usage_error "cron runs in whole minutes; give --every in minutes or hours"
  elif [ "$m" -lt 60 ]; then
    when="*/$m * * * *"
  elif [ $((m % 60)) -eq 0 ] && [ $((m / 60)) -lt 24 ]; then
    when="0 */$((m / 60)) * * *"
  else
    usage_error "--print-cron takes 5 to 59 minutes or 1 to 23 hours"
  fi
  mkdir -p "$CS_META" 2>/dev/null || die 1 "cannot create $CS_META"
  _cs_copy
  line="$when"
  while IFS= read -r kv; do line="$line ${kv%%=*}=$(shq "${kv#*=}")"; done < <(_cs_env)
  line="$line $(shq "$CS_COPY") capture-sync"
  while IFS= read -r a; do line="$line $(shq "$a")"; done < <(_cs_args)
  line="$line >>$(shq "$CS_META/cron.log") 2>&1"
  _cs_write_timer_meta cron crontab ""
  # cron reads % as a newline.
  printf '%s\n' "$line" | sed 's/%/\\%/g'
}

_cs_watch() {
  local rc ticks=0 a
  local -a args
  args=()
  while IFS= read -r a; do args+=("$a"); done < <(_cs_args)
  [ "${CITT_JSON:-0}" = 0 ] || args+=(--json)
  while :; do
    "$CITT_LIB/../citt" capture-sync ${args[@]+"${args[@]}"}
    rc=$?
    case "$rc" in 2 | 3) exit "$rc" ;; esac
    ticks=$((ticks + 1))
    if [ "${CITT_TEST_MODE:-}" = 1 ] && is_uint "${CITT_SYNC_WATCH_TICKS:-}" && [ "$ticks" -ge "$CITT_SYNC_WATCH_TICKS" ]; then
      exit "$rc"
    fi
    [ "${CITT_JSON:-0}" = 1 ] || printf 'Next sync in %s (Ctrl-C stops).\n' "$(_cs_dur "$CS_EVERY")"
    poll_sleep "$CS_EVERY"
  done
}

# --- citt captures -------------------------------------------------------------------

# _cap_run_files: TASK-1615: run_files on each failed run of the list in $RESP (the screenshot of the phone at a failed
# install step), from one POST /capture-runs/files-summary for the failed runs of the page. The list stays as the service
# sent it when no run failed, when the service has no run files, and when the request fails.
_cap_run_files() {
  local ids list
  ids="$(tmpfile cap_rf_ids)"
  list="$(tmpfile cap_runs.json)"
  jq -r '.runs[]? | select(.state == "failed") | .experiment_id' "$RESP" >"$ids" 2>/dev/null || return 0
  [ -s "$ids" ] || return 0
  cp "$RESP" "$list" || return 0
  if _cs_rf_summary "$ids" "$_CITT_TMP/cap_rf.tsv"; then
    jq -c --slurpfile s "$_CITT_TMP/rf.resp" '($s[0].runs | map(select((.run_files | type) == "array") | {key: (.run_id | tostring), value: .run_files}) | from_entries) as $m
      | .runs |= map(if .state == "failed" then . + {run_files: ($m[.experiment_id | tostring] // [])} else . end)' "$list" >"$list.new" 2>/dev/null \
      && mv -f "$list.new" "$list"
  fi
  cp "$list" "$RESP"
}

cmd_captures() {
  local state="" limit=50 cursor="" mine="" sort=""
  CITT_CMD="citt captures"
  while [ $# -gt 0 ]; do
    case "$1" in
      --state)
        need_value "$1" $#
        state="$2"
        shift
        ;;
      --project)
        need_value "$1" $#
        CS_PROJECTS="$CS_PROJECTS$2"$'\n'
        shift
        ;;
      --limit)
        need_value "$1" $#
        limit="$2"
        shift
        ;;
      --cursor)
        need_value "$1" $#
        cursor="$2"
        shift
        ;;
      --sort)
        need_value "$1" $#
        sort="$2"
        shift
        ;;
      --mine) mine=1 ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_captures
        exit 0
        ;;
      *) usage_error "unknown option $1" ;;
    esac
    shift
  done
  if ! is_uint "$limit" || [ "$limit" -lt 1 ] || [ "$limit" -gt 200 ]; then usage_error "--limit takes 1 to 200"; fi
  case "$sort" in "" | finished) ;; *) usage_error "--sort takes finished (the runs that ended last first, runs not ended after them); got $sort" ;; esac
  need_auth
  E_KIND=project
  E_PROJECT_ID="$(printf '%s' "$CS_PROJECTS" | tr '\n' ' ' | sed 's/ *$//')"
  _cs_resolve_projects
  call GET "$CITT_V1/capture-runs$(query state "$state" mine "$mine" limit "$limit" cursor "$cursor" sort "$sort")$(_cs_pid_query)"
  _cap_run_files
  if [ "$CITT_JSON" = 1 ]; then
    cat "$RESP"
    printf '\n'
    return 0
  fi
  local n
  n="$(jq '.runs | length' "$RESP" 2>/dev/null)" || die 1 "unexpected response from the server"
  if [ "$n" = 0 ]; then
    if [ -n "$state" ] || [ -n "$CS_PIDS" ] || [ -n "$mine" ]; then
      printf 'No capture runs match these filters; all runs: citt captures\n'
    else
      printf 'No capture runs in your projects yet. Start one with citt capture-start, or from an Android app'"'"'s Network section on %s\n' "$CITT_APP_HOST"
    fi
    return 0
  fi
  jq -c --argjson L "$(local_times "$RESP")" --arg sort "$sort" "$JQ_LT$CS_JQ_PERSIST"' '"$CS_JQ_TS"'
    def ended: if $sort == "finished" then [.finished_at | lt] else [] end;
    # NP-2073: the sessions held on one screen, with the kinds; a dash for 0, empty for null. A page of a service without the
    # fields (no row has stuck_sessions) has the table of before, with no Stuck column
    def stuck: if (.stuck_sessions | type) != "number" then "" elif .stuck_sessions == 0 then "-"
      else "\(.stuck_sessions)" + ((.stuck_on // []) | if type == "array" and length > 0 then " " + (map(stuck_kind) | join(", ")) else "" end) end;
    (any(.runs[]; has("stuck_sessions"))) as $has_stuck |
    [["Run", "Key", "State", "App", "Phone", "Sessions"] + (if $has_stuck then ["Stuck"] else [] end) + ["Flags", "ETA"] + (if $sort == "finished" then ["Ended"] else [] end) + ["Booked by"]]
    + [.runs[] | [.experiment_id, .run_key,
        # NP-1493 fix round 2: what follows a reason sentence (a full stop at its end) is its own sentence
        (([(if .device_locale then "device language \(.device_locale)" else empty end),
              (if .device_location then "location \(.device_location.lat),\(.device_location.lng)" else empty end),
              (.device_radio // null | if type != "object" then empty
                 elif .wifi == true and .cell == true then "mocked Wi-Fi and cell tower"
                 elif .wifi == true then "mocked Wi-Fi" elif .cell == true then "mocked cell tower" else empty end),
              (if .grant_permissions == true then "app permissions granted" else empty end),
              (if (.install_referrer | type) == "object" and .install_referrer.referrer then "install referrer \(.install_referrer.referrer)" else empty end),
              (if (.set_prefs | type) == "object" then "app preferences set" else empty end),
              ((.platform == "ios") as $ios | .persistent | persistent_parts($ios) | if length > 0 then join(", ") else empty end),
              (if .exit_redirected == true
             then "captured in \((.exit_states_captured // []) | join(", ")) (booked \(.exit_state_booked // "?"): \(.exit_redirect_why // ((.exit_redirect_reason // "reason not recorded") | sub("^booked [A-Z]{2}, captured in [A-Z]{2}: "; "") | sub("; this session runs in [A-Z]{2}$"; "")))\(if (.exit_states_tried // []) | length > 0 then "; states tried: " + (.exit_states_tried | join(", ")) else "" end))"
             else empty end)] | join("; ")) as $more
        | ((.state // "-") + ({"service": " (CITT side)", "device": " (device side)", "app": " (app side)"}[.failure_cause // ""] // "")
          + (if .status_reason then ": " + .status_reason else "" end)) | then_say("; "; $more)),
        (.app_label // .package_id),
        (.device_name // "-"),
        (if .planned_sessions then "\(.finished_sessions // 0)/\(.planned_sessions)" else "\(.finished_sessions // .sessions // 0)" end)
          + (if (.failed_sessions // 0) > 0 then ", \(.failed_sessions) failed" else "" end),
        (if $has_stuck then stuck else empty end),
        (.flags // 0),
        (if .eta_at then (.eta_at | ts | floor | strftime("%Y-%m-%d %H:%M UTC"))
         elif .overdue_s then "overdue \((.overdue_s / 3600) | floor) h \(((.overdue_s % 3600) / 60) | floor) min"
         else "-" end)]
        + ended
        + [(.booked_by.name // (if .booked_by.user_id then "user \(.booked_by.user_id)" else "-" end))]]' "$RESP" | table
  # TASK-1615: the screenshot of the phone at the failed install step of a failed run, with the command that downloads it
  jq -r '.runs[] | . as $r | (.run_files // [])[] | select(.kind == "install_evidence" and (.name | type) == "string" and (.name | test("^[a-z0-9][a-z0-9._-]*[.]png$")))
    | "Run \($r.experiment_id): screenshot of the phone at the failed install step: \($r.run_key)/run-files/\(.name); get it: citt capture-sync --run \($r.experiment_id)"' "$RESP" 2>/dev/null
  local next
  next="$(body_field '.next_cursor')"
  [ -z "$next" ] || printf '\nMore runs: citt captures%s%s%s%s --cursor %s\n' "${state:+ --state $(shq "$state")}" "${sort:+ --sort $sort}" "${mine:+ --mine}" "$( [ "$limit" = 50 ] || printf ' --limit %s' "$limit")" "$(shq "$next")"
}
