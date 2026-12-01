#!/usr/bin/env bash
# lib/cmd-project-code.sh: the project mode of citt code-search and citt code-file (TASK-1735): the decompiled code of
# the apps of one project, uploaded builds included. citt code-search QUERY --project NAME [--package ID]... posts to
# POST /api/research/v1/project-apps/{id}/code/search (and /code/count for --count and --apps), one sequence of
# requests per app, and prints the tables, the CSV and the footer of the store search (lib/cmd-atlas-code.sh: _code_cmd,
# _code_table, _code_write_csv, _code_footer) with totals over the pages and apps of the command. citt code-file
# PACKAGE PATH --project NAME reads GET /api/research/v1/project-apps/{id}/file. A 202 (the code of the app is being
# prepared) and a 429 (the most searches at once) are waited for and asked again; every refusal prints its reason and
# a next: line. _pc_store_hint is Design 9 of the ticket: a store search of --package that cannot answer prints the
# project search of that package as one more next: line.
# cmd_project_code_search and cmd_project_code_file are called by cmd_code_search and cmd_code_file after their
# option checks and read the options from the local variables of their caller.
# shellcheck shell=bash disable=SC2034,SC2016,SC2015,SC2153,SC2154

# The largest --time-limit-ms of the project routes.
PC_TLM_MAX=60000
# The seconds a command waits in all for the code of its apps to be prepared (CITT_CODE_PREPARE_WAIT_MAX_S).
PC_PREPARE_WAIT_MAX_S=1800
# The most requests of one count of one app that stops at the time limit (CITT_CODE_COUNT_REQUESTS_MAX).
PC_COUNT_REQUESTS_MAX=20
# The waits of one request refused because the most searches at once are in progress.
PC_BUSY_WAITS=3
# The most requests of the lookup of _pc_store_hint, and the most packages it looks up.
PC_HINT_GETS_MAX=20
PC_HINT_PACKAGES_MAX=3

# _pc_project_words: the project as words: project "NAME", or project 7.
_pc_project_words() {
  if [ -n "$PROJECT_NAME" ]; then printf 'project "%s"' "$PROJECT_NAME"; else printf 'project %s' "$PROJECT_ID"; fi
}

# _pc_plural N WORD: "1 app", "2 apps".
_pc_plural() {
  if [ "$1" = 1 ]; then printf '1 %s' "$2"; else printf '%s %ss' "$1" "$2"; fi
}

# _pc_resolve [PACKAGE...]: sets PC_IDS and PC_PKGS, the project apps to read, from the app list of PROJECT_ID. With
# packages: the project app of each, the newest row of a package that is in the project more than once (the rule of
# resolve_app in common.sh); a package that is not in the project exits 4. With none: every app with a build in the
# order of citt apps, the newest row of a package.
_pc_resolve() {
  local list p rows n nobuild dup id pkg seen=" "
  PC_IDS=()
  PC_PKGS=()
  E_KIND=project
  call GET "$CITT_V1/projects/$PROJECT_ID/apps"
  list="$(tmpfile pc_apps)"
  cp "$RESP" "$list"
  jq -e '(.apps | type) == "array"' "$list" >/dev/null 2>&1 || die 1 "unexpected response from the server"
  if [ $# -gt 0 ]; then
    for p in "$@"; do
      case "$seen" in *" $p "*) continue ;; esac
      seen="$seen$p "
      rows="$(jq -c --arg p "$p" '[.apps[] | select(.package_id == $p) | {project_app_id, added_at: (.added_at // "")}]
        | sort_by([.added_at, .project_app_id]) | reverse' "$list")"
      n="$(jq 'length' <<<"$rows")"
      [ "$n" != 0 ] || die 4 "$p is not in $(_pc_project_words); add it: citt submit$(project_arg) $(shq "$p")"
      if [ "$n" -gt 1 ]; then
        err "$CITT_CMD: $p is in the project $n times ($(jq -r 'map(.project_app_id | tostring) | join(", ")' <<<"$rows")); using the newest, project app $(jq -r '.[0].project_app_id' <<<"$rows")"
      fi
      PC_IDS+=("$(jq -r '.[0].project_app_id' <<<"$rows")")
      PC_PKGS+=("$p")
    done
    return 0
  fi
  nobuild="$(jq '[.apps[] | select(has("artifact_id") and .artifact_id == null)] | length' "$list")"
  rows="$(jq -r '[.apps[] | select((has("artifact_id") | not) or .artifact_id != null)]
    | reduce .[] as $x ({order: [], best: {}};
        ($x.package_id | tostring) as $k
        | if .best[$k] == null then .order += [$k] | .best[$k] = $x
          elif [($x.added_at // ""), $x.project_app_id] > [(.best[$k].added_at // ""), .best[$k].project_app_id]
          then .best[$k] = $x else . end)
    | . as $s | $s.order[] | "\($s.best[.].project_app_id)\t\(.)"' "$list")"
  dup="$(jq '[.apps[] | select((has("artifact_id") | not) or .artifact_id != null) | .package_id] | length - (unique | length)' "$list")"
  while IFS=$'\t' read -r id pkg; do
    [ -n "$id" ] || continue
    PC_IDS+=("$id")
    PC_PKGS+=("$pkg")
  done <<EOF
$rows
EOF
  if [ "$nobuild" -gt 0 ]; then
    if [ "$nobuild" = 1 ]; then
      err "$CITT_CMD: 1 app of $(_pc_project_words) has no build and is not searched"
    else
      err "$CITT_CMD: $nobuild apps of $(_pc_project_words) have no build and are not searched"
    fi
  fi
  [ "$dup" = 0 ] || err "$CITT_CMD: $(_pc_plural "$dup" "older row") of a package that is in the project more than once is not searched; the newest row of each package is"
  if [ "${#PC_IDS[@]}" = 0 ]; then
    err "$CITT_CMD: $(_pc_project_words) has no app with a build to search"
    err "next: citt apps$(project_arg)"
    exit 4
  fi
}

# _pc_filters [PACKAGE...]: sets CS_FILTERS, the flags that _code_cmd prints after the query: the project, the query
# mode, the corpora and the packages given here.
_pc_filters() {
  local c
  CS_FILTERS="$(project_arg)"
  [ "$CS_REGEX" != 1 ] || CS_FILTERS="$CS_FILTERS --regex"
  [ "$CS_CASE" != 1 ] || CS_FILTERS="$CS_FILTERS --case-sensitive"
  for c in ${corpora[@]+"${corpora[@]}"}; do CS_FILTERS="$CS_FILTERS --corpus $c"; done
  for c in "$@"; do CS_FILTERS="$CS_FILTERS --package $(shq "$c")"; done
}

# _pc_filters_from INDEX: _pc_filters with the apps of this command from INDEX on.
_pc_filters_from() {
  local i="$1" n="${#PC_PKGS[@]}"
  set --
  while [ "$i" -lt "$n" ]; do
    set -- "$@" "${PC_PKGS[$i]}"
    i=$((i + 1))
  done
  _pc_filters "$@"
}

# _pc_body KIND LIMIT CURSOR FILE: the request body of a search or a count, with the field names of the store search.
_pc_body() {
  jq -nc --arg kind "$1" --arg limit "$2" --arg cursor "$3" --arg q "$query" --arg mode "$mode" \
    --argjson cs "$case_sensitive" --argjson corpora "$PC_CJ" --argjson globs "$PC_GJ" --arg tlm "$time_limit" \
    --argjson ctx "$CS_CTX" \
    '{q:$q, mode:$mode, case_sensitive:$cs, corpora:$corpora}
     + (if $kind == "search" then {limit:($limit|tonumber)} else {} end)
     + (if $tlm != "" then {time_limit_ms:($tlm|tonumber)} else {} end)
     + (if $kind == "search" and $ctx > 0 then {context:$ctx} else {} end)
     + (if ($globs | length) > 0 then {path_globs:$globs} else {} end)
     + (if $cursor != "" then {cursor:$cursor} else {} end)' >"$4"
}

# _pc_call URL BODY_FILE PACKAGE: POSTs until the answer is a 200 (status 0) or a refusal (status 1, PC_FAIL=http).
# A 202 is waited for: one line per app on stderr, the service's retry time (1 to 120 s) per wait, and at most
# PC_WAIT_MAX seconds per command (then status 1, PC_FAIL=preparing). A 429 of the limit on searches at once is
# waited for up to PC_BUSY_WAITS times.
_pc_call() {
  local url="$1" body="$2" pkg="$3" busy=0 ra
  PC_FAIL=""
  while :; do
    http POST "$url" "$body"
    case "$CODE" in
      200) return 0 ;;
      202)
        ra="$(body_field '.retry_after')"
        is_uint "$ra" && [ "${#ra}" -le 3 ] && [ "$ra" -ge 1 ] || ra=5
        [ "$ra" -le 120 ] || ra=120
        if [ "$PC_WAITED" -ge "$PC_WAIT_MAX" ]; then
          PC_FAIL=preparing
          return 1
        fi
        [ "$PC_PREP_SAID" = "$pkg" ] || err "Preparing the decompiled code of $pkg; the search starts when it is ready."
        PC_PREP_SAID="$pkg"
        poll_sleep "$ra"
        PC_WAITED=$((PC_WAITED + ra))
        continue
        ;;
      429)
        ra="$(body_field '.retry_after')"
        if [ "$busy" -lt "$PC_BUSY_WAITS" ] && [ "$(body_field '.error')" = code_search_concurrency_limit ] \
          && is_uint "$ra" && [ "${#ra}" -le 3 ] && [ "$ra" -ge 1 ] && [ "$ra" -le 120 ]; then
          err "$CITT_CMD: the most searches at once are in progress; waiting $ra s, then continuing with the same request"
          poll_sleep "$ra"
          busy=$((busy + 1))
          continue
        fi
        ;;
    esac
    PC_FAIL=http
    return 1
  done
}

# _pc_permanent: true when the refusal in RESP is about this app alone and a second request would get it again (the
# app is gone, has no build, or its code could not be prepared), so the other apps of the command are still searched.
_pc_permanent() {
  [ "$PC_FAIL" = http ] || return 1
  case "$CODE:$(body_field '.error')" in
    404:?* | 409:prepare_failed | 400:invalid_request) return 0 ;;
  esac
  return 1
}

# _pc_wait_words SECONDS: a wait as words: "5 s" below a minute, else whole minutes rounded up ("about 7 minutes");
# nothing when SECONDS is no number from 1 to 99999.
_pc_wait_words() {
  is_uint "$1" && [ "${#1}" -le 5 ] && [ "$1" -ge 1 ] || return 0
  if [ "$1" -lt 60 ]; then
    printf '%s s' "$1"
  elif [ "$1" -le 60 ]; then
    printf 'about 1 minute'
  else
    printf 'about %s minutes' $((($1 + 59) / 60))
  fi
}

# _pc_request_message: the message of a 400 bad_request with the request fields of the service as the options of
# the command, or nothing when the text still names a field (a backtick, or a name with an underscore outside
# double quotes) or an internal. The two messages about the pattern are printed as they are.
_pc_request_message() {
  local m
  m="$(plain_message "$(body_field '.message')")"
  m="${m%.}"
  case "$m" in
    "The pattern is too large:"* | "The pattern is no valid regular expression:"*)
      printf '%s' "$m"
      return 0
      ;;
  esac
  m="$(printf '%s' "$m" | sed -e 's/`path_globs`/--path/g' -e 's/`q`/the QUERY/g' -e 's/`corpora`/--corpus/g' \
    -e 's/`context`/--context/g' -e 's/`limit`/--limit/g' -e 's/`time_limit_ms`/--time-limit-ms/g' \
    -e 's/`cursor`/--cursor/g' -e 's/`mode`/--regex or --literal/g')"
  if printf '%s' "$m" | sed 's/"[^"]*"//g' | grep -Eq '`|[a-z0-9]_[a-z0-9]'; then return 0; fi
  printf '%s' "$m"
}

# _pc_refusal PACKAGE CURSOR: the reason and the next: line of the refusal of a search or count request, then exit.
# CS_FILTERS has the app of the request and the apps after it, so the printed command runs as it is.
_pc_refusal() {
  local pkg="$1" msg="" next="" hint="" rc=1 m w
  if [ "$PC_FAIL" = preparing ]; then
    err "$CITT_CMD: the decompiled code of $pkg is still being prepared"
    err "next: $(_code_cmd same "$CS_TLM" "$2")"
    [ "$CITT_JSON" != 1 ] || { cat "$RESP"; printf '\n'; }
    exit 12
  fi
  m="$(plain_message "$(body_field '.message')")"
  m="${m%.}"
  case "$m" in *'`'*) m="" ;; esac
  w="$(_pc_wait_words "$(body_field '.retry_after')")"
  case "$CODE:$(body_field '.error')" in
    400:bad_cursor)
      msg="the --cursor value does not continue this search (it is from another query or another app, or the code of the app changed)"
      next="$(_code_cmd same "$CS_TLM" "")"
      rc=7
      ;;
    400:invalid_request)
      msg="$pkg has no build in $(_pc_project_words) yet, so there is no code to search"
      next="citt apps$(project_arg) --q $(shq "$pkg")"
      rc=7
      ;;
    400:bad_request)
      m="$(_pc_request_message)"
      msg="the service refused this search request; check the query and the options"
      [ -z "$m" ] || msg="request rejected: $m"
      next="$CITT_CMD --help"
      rc=7
      ;;
    404:?*)
      msg="$pkg is not among the apps of your projects"
      next="citt apps$(project_arg)"
      rc=4
      ;;
    409:tree_archived)
      msg="the decompiled code of $pkg is archived and could not be restored now; try again in a few minutes"
      next="$(_code_cmd same "$CS_TLM" "$2")"
      rc=5
      ;;
    409:prepare_failed)
      # A search starts the preparation again after the wait of the answer; the sentences are the plugin's own.
      msg="the decompiled code of $pkg could not be prepared${m:+: $m}"
      next="$(_code_cmd same "$CS_TLM" "$2")"
      hint="run it again later; if it fails again, send the app name with citt feedback"
      [ -z "$w" ] || hint="run it again in $w; the preparation then starts again"
      rc=5
      ;;
    429:usage_limit_exceeded) fail_http ;;
    429:*)
      msg="too many requests from this account in a short time"
      [ "$(body_field '.error')" != code_search_concurrency_limit ] || msg="the most code searches at once are still in progress after $(_pc_plural "$PC_BUSY_WAITS" wait)"
      next="$(_code_cmd same "$CS_TLM" "$2")"
      hint="run it again in a moment"
      [ -z "$w" ] || hint="run it again in $w"
      rc=6
      ;;
    *) fail_http ;;
  esac
  err "$CITT_CMD: $msg"
  err "next: $next"
  [ -z "$hint" ] || err "hint: $hint"
  [ "$CITT_JSON" != 1 ] || { cat "$RESP"; printf '\n'; }
  exit "$rc"
}

# _pc_num FILTER: a whole number of the answer in RESP, 0 when the field is absent.
_pc_num() {
  local v
  v="$(jq -r "($1) // 0 | if type == \"number\" then floor else 0 end" "$RESP" 2>/dev/null)"
  is_uint "$v" || v=0
  printf '%s' "$v"
}

# _pc_set_norm: the N_* variables that _code_footer, _code_no_match and _code_reason_text read, from the totals.
_pc_set_norm() {
  N_CONTRACT=true
  N_TMAX=""
  N_NORAISE=false
  N_NA=""
  N_NOPROG=false
  N_ENDED=false
  N_APPBOUND=false
  N_CF=""
  N_SCOPE=""
  N_WIN=""
  N_TOTAL=0
  N_ELAPSED=-1
  N_BNL=0
  N_MV="$PC_MATCHES"
  N_AV="$PC_APPS_HIT"
  N_ME="$PC_EXACT"
  N_AE="$PC_EXACT"
  N_COMPLETE="$PC_COMPLETE"
  N_REASON="$PC_REASON"
  N_CURSOR="$PC_CURSOR"
}

# cmd_project_code_search: citt code-search with --project or --project-id.
cmd_project_code_search() {
  local n i=0 id pkg cur lim body rows got pages=0 empty=0 failed_apps=0 reqs app_m app_f app_done rc base
  local first_cursor="$cursor" remaining stop="" stop_i=0 stop_rc=0 files=0 skipped=0 unit=rows verb=written shown=""
  local skipped_lines=0 skip=""
  check_project_flags optional
  if [ -n "$time_limit" ] && [ "$time_limit" -gt "$PC_TLM_MAX" ]; then
    usage_error "--time-limit-ms is at most $PC_TLM_MAX with --project"
  fi
  if [ -n "$cursor" ] && [ "${#packages[@]}" = 0 ]; then
    usage_error "--cursor continues the first --package of the command; give --package ID with --project and --cursor"
  fi
  [ "$apps" = 0 ] || [ -z "$cursor" ] || usage_error "--cursor continues the rows of a search; drop --apps (or drop --cursor)"
  if [ "${#buildids[@]}" -gt 0 ]; then
    err "$CITT_CMD: --build-id is ignored with --project (a project app has one build)"
    CS_DROPS="${CS_DROPS// --build-id/}"
  fi
  PC_WAIT_MAX="${CITT_CODE_PREPARE_WAIT_MAX_S:-$PC_PREPARE_WAIT_MAX_S}"
  is_uint "$PC_WAIT_MAX" && [ "${#PC_WAIT_MAX}" -le 6 ] || PC_WAIT_MAX="$PC_PREPARE_WAIT_MAX_S"
  PC_COUNT_MAX="${CITT_CODE_COUNT_REQUESTS_MAX:-$PC_COUNT_REQUESTS_MAX}"
  is_uint "$PC_COUNT_MAX" && [ "${#PC_COUNT_MAX}" -le 4 ] && [ "$PC_COUNT_MAX" -ge 1 ] || PC_COUNT_MAX="$PC_COUNT_REQUESTS_MAX"
  need_auth
  resolve_project
  _pc_resolve ${packages[@]+"${packages[@]}"}
  n="${#PC_IDS[@]}"
  base="$CITT_V1/project-apps"
  PC_CJ="$(_code_jarr ${corpora[@]+"${corpora[@]}"})"
  PC_GJ="$(_code_jarr ${paths[@]+"${paths[@]}"})"
  PC_WAITED=0
  PC_PREP_SAID=""
  PC_MATCHES=0
  PC_APPS_HIT=0
  PC_EXACT=true
  PC_COMPLETE=true
  PC_REASON=""
  PC_CURSOR=""
  CS_FILTERED=1
  CS_ROWS=0
  CS_STOP=""
  [ -z "$cursor" ] || PC_EXACT=false
  CODE_DATA="$(tmpfile code_data)"
  body="$(tmpfile code_page_body)"
  remaining="$limit"

  while [ "$i" -lt "$n" ]; do
    id="${PC_IDS[$i]}"
    pkg="${PC_PKGS[$i]}"
    cur=""
    [ "$i" != 0 ] || cur="$first_cursor"
    reqs=0
    app_m=0
    app_f=0
    app_done=0
    while :; do
      if [ "$count" = 1 ] || [ "$apps" = 1 ]; then
        _pc_body count "" "$cur" "$body"
        rc=0
        _pc_call "$base/$id/code/count" "$body" "$pkg" || rc=1
      else
        lim="$limit"
        [ "$CS_WALK" = 1 ] || lim="$remaining"
        _pc_body search "$lim" "$cur" "$body"
        rc=0
        _pc_call "$base/$id/code/search" "$body" "$pkg" || rc=1
      fi
      if [ "$rc" != 0 ]; then
        _pc_filters_from "$i"
        if _pc_permanent && [ "$n" -gt 1 ]; then
          # The other apps are still searched; the reason of this one is on stderr, with the command of this app.
          _pc_filters "$pkg"
          (_pc_refusal "$pkg" "$cur") >/dev/null || true
          failed_apps=$((failed_apps + 1))
          app_done=2
          cur=""
          break
        fi
        if [ "$i" = 0 ] && [ "$pages" = 0 ] && [ "$failed_apps" = 0 ]; then _pc_refusal "$pkg" "$cur"; fi
        (_pc_refusal "$pkg" "$cur") >/dev/null || stop_rc=$?
        stop=refused
        break
      fi
      pages=$((pages + 1))
      reqs=$((reqs + 1))
      got="$(_pc_num '.counts.matches.value')"
      app_f=$((app_f + $(_pc_num '.counts.files')))
      skipped=$((skipped + $(_pc_num '.counts.skipped_files')))
      skipped_lines=$((skipped_lines + $(_pc_num '.counts.skipped_lines')))
      if [ "$count" != 1 ] && [ "$apps" != 1 ]; then
        jq -e '.data | type == "array"' "$RESP" >/dev/null 2>&1 || die 1 "unexpected response from the server"
        rows="$(jq '.data | length' "$RESP")"
        jq -c --arg p "$pkg" '.data[] | .package //= $p' "$RESP" >>"$CODE_DATA"
        CS_ROWS=$((CS_ROWS + rows))
        [ "$got" -ge "$rows" ] || got="$rows"
      fi
      app_m=$((app_m + got))
      PC_MATCHES=$((PC_MATCHES + got))
      cur="$(jq -r '(.resume_cursor | strings) // ""' "$RESP" 2>/dev/null)"
      PC_REASON="$(jq -r '(.incomplete_reason | strings) // ""' "$RESP" 2>/dev/null)"
      if jq -e '.complete == true' "$RESP" >/dev/null 2>&1; then
        app_done=1
        cur=""
        break
      fi
      if [ -z "$cur" ]; then
        stop=nocursor
        break
      fi
      if [ "$count" = 1 ] || [ "$apps" = 1 ]; then
        if [ "$reqs" -ge "$PC_COUNT_MAX" ]; then
          stop=count_bound
          break
        fi
        continue
      fi
      if [ "$CS_WALK" != 1 ]; then
        stop=page
        break
      fi
      N_MV="$PC_MATCHES"
      N_ME=false
      _code_progress "$pages"
      if [ "$CS_MAXROWS" -gt 0 ] && [ "$CS_ROWS" -ge "$CS_MAXROWS" ]; then
        stop=max_rows
        break
      fi
      if [ "$rows" = 0 ]; then
        empty=$((empty + 1))
        if [ "$CS_MAXEMPTY" -gt 0 ] && [ "$empty" -ge "$CS_MAXEMPTY" ]; then
          stop=empty_pages
          break
        fi
      else
        empty=0
      fi
    done
    [ "$app_m" = 0 ] || PC_APPS_HIT=$((PC_APPS_HIT + 1))
    files=$((files + app_f))
    if [ "$apps" = 1 ] && [ "$app_done" != 2 ] && [ "$stop" != refused ]; then
      jq -nc --arg p "$pkg" --argjson id "$id" --argjson m "$app_m" --argjson f "$app_f" --argjson fin "$app_done" \
        '{package: $p, project_app_id: $id, matches: $m, files: $f, builds: 1, builds_exact: true, complete: ($fin == 1)}' >>"$CODE_DATA"
      CS_ROWS=$((CS_ROWS + 1))
    fi
    stop_i="$i"
    PC_CURSOR="$cur"
    [ -z "$stop" ] || break
    i=$((i + 1))
    [ "$i" -lt "$n" ] || break
    if [ "$count" != 1 ] && [ "$apps" != 1 ]; then
      if [ "$CS_WALK" = 1 ]; then
        if [ "$CS_MAXROWS" -gt 0 ] && [ "$CS_ROWS" -ge "$CS_MAXROWS" ]; then
          stop=max_rows
          stop_i="$i"
          break
        fi
        N_MV="$PC_MATCHES"
        N_ME=false
        [ "$CS_ROWS" = 0 ] || _code_progress "$pages"
      else
        remaining=$((limit - CS_ROWS))
        if [ "$remaining" -le 0 ]; then
          stop=rest
          stop_i="$i"
          break
        fi
      fi
    fi
  done

  # The verdict: V_COMPLETE, V_REASON, V_NEXT (a command), V_HINT (a sentence) and V_EXIT.
  V_COMPLETE=yes
  V_REASON=""
  V_NEXT=""
  V_HINT=""
  V_EXIT=0
  if [ -n "$stop" ] || [ "$failed_apps" -gt 0 ]; then
    PC_EXACT=false
    PC_COMPLETE=false
    V_COMPLETE=no
  fi
  _pc_set_norm
  if [ -n "$stop" ]; then _pc_filters_from "$stop_i"; else _pc_filters ${packages[@]+"${packages[@]}"}; fi
  case "$stop" in
    refused)
      CS_STOP=refused
      N_REASON=refused
      V_REASON="$(_code_reason_text refused)"
      [ "$count" != 1 ] && [ "$apps" != 1 ] || V_REASON="a request was refused after $i of $(_pc_plural "$n" app)"
      V_NEXT="$(_code_cmd cont "$CS_TLM" "$PC_CURSOR")"
      V_EXIT="$stop_rc"
      ;;
    max_rows)
      CS_STOP=max_rows
      V_REASON="$(_code_reason_text max_rows)"
      V_NEXT="$(_code_cmd cont "$CS_TLM" "$PC_CURSOR")"
      V_HINT="narrow the search with --package, --corpus or --path, or raise --max-rows"
      ;;
    empty_pages)
      CS_STOP=empty_pages
      V_REASON="$(_code_reason_text empty_pages)"
      V_NEXT="$(_code_cmd cont "$CS_TLM" "$PC_CURSOR")"
      V_HINT="narrow the search with --package, --corpus or --path, or raise --max-empty-pages"
      ;;
    page)
      if [ "$PC_REASON" = time_limit ]; then V_REASON="$(_code_reason_text time_limit)"; else V_REASON="$(_code_reason_text more_pages)"; fi
      V_NEXT="$(_code_cmd same "$CS_TLM" "$PC_CURSOR")"
      ;;
    rest)
      V_REASON="the page is full; $(_pc_plural $((n - stop_i)) app) of this search $([ $((n - stop_i)) = 1 ] && printf is || printf are) not searched yet"
      V_NEXT="$(_code_cmd same "$CS_TLM" "")"
      ;;
    count_bound)
      V_REASON="the count stopped after $(_pc_plural "$PC_COUNT_MAX" request) that each ended at the time limit"
      [ "$PC_COUNT_MAX" != 1 ] || V_REASON="the count stopped after 1 request that ended at the time limit"
      if [ -z "$CS_TLM" ] || [ "$CS_TLM" -lt "$PC_TLM_MAX" ]; then V_NEXT="$(_code_cmd same "$PC_TLM_MAX" "")"; fi
      V_HINT="narrow the count with --package, --corpus or --path"
      V_EXIT=12
      ;;
    nocursor)
      V_REASON="$(_code_reason_text "${PC_REASON:-other}")"
      V_HINT="narrow the search with --package, --corpus or --path, then run it again"
      V_EXIT=12
      ;;
    *)
      if [ "$failed_apps" -gt 0 ]; then
        V_REASON="$(_pc_plural "$failed_apps" app) $([ "$failed_apps" = 1 ] && printf was || printf were) not searched; $([ "$failed_apps" = 1 ] && printf 'its reason is' || printf 'their reasons are') printed above the rows"
        V_EXIT=12
      elif [ "$PC_MATCHES" = 0 ]; then
        V_HINT="$(_code_empty_hint)"
      elif [ "$count" = 1 ]; then
        V_NEXT="$(_code_cmd search "" "")"
      fi
      ;;
  esac

  if [ "$CITT_JSON" = 1 ]; then
    jq -nc --slurpfile d "$CODE_DATA" --arg rows "$([ "$count" = 1 ] && printf 0 || printf 1)" \
      --argjson complete "$PC_COMPLETE" --argjson mv "$PC_MATCHES" --argjson exact "$PC_EXACT" --argjson av "$PC_APPS_HIT" \
      --argjson files "$files" --argjson skipped "$skipped" --argjson slines "$skipped_lines" --arg reason "$PC_REASON" --arg cursor "$PC_CURSOR" \
      --arg stop "$stop" --argjson stop_i "$stop_i" --argjson pkgs "$(_code_jarr ${PC_PKGS[@]+"${PC_PKGS[@]}"})" \
      --arg limit "$limit" --arg apps "$apps" \
      '(if $rows == "1" then {data: $d} else {} end)
       + {complete: $complete,
          counts: {matches: {value: $mv, exact: $exact}, apps: {value: $av, exact: $exact}, files: $files,
                   skipped_files: $skipped, skipped_lines: $slines},
          incomplete_reason: (if $complete then null elif $reason != "" then $reason else (if $stop == "" then "apps_not_searched" else $stop end) end),
          resume_cursor: (if $cursor != "" then $cursor else null end),
          resume_packages: (if $stop == "" then null else $pkgs[$stop_i:] end)}
       + (if $rows == "1" and $apps != "1" then {page: {limit: ($limit | tonumber)}} else {} end)'
    _code_json_incomplete
    return "$V_EXIT"
  fi

  if [ "$count" != 1 ]; then
    [ "$apps" != 1 ] || unit=apps
    [ "$append" != 1 ] || verb=added
    if [ -n "$out" ]; then
      _code_write_csv "$out" || _code_out_fail "$out"
      if [ "$CS_ROWS" = 0 ] && [ "$append" = 1 ]; then
        shown="no row added to $out"
      elif [ "$CS_ROWS" = 0 ]; then
        shown="no row written to $out (the file has its header line only)"
      elif [ "$apps" = 1 ]; then
        shown="$CS_ROWS apps $verb to $out"
      else
        shown="$CS_ROWS rows across $(jq -s '[.[].package] | unique | length' "$CODE_DATA") apps $verb to $out"
      fi
    elif [ "$CS_ROWS" != 0 ] && [ "$apps" = 1 ]; then
      jq -s -c '[["PACKAGE","MATCHES","FILES"]]
        + [.[] | [(.package // "-"), ((.matches // 0) | tostring), ((.files // 0) | tostring)]]' "$CODE_DATA" | table
      shown="shown: $CS_ROWS apps"
    elif [ "$CS_ROWS" != 0 ]; then
      _code_table
      shown="shown: $CS_ROWS rows"
    fi
    if [ "$CS_ROWS" = 0 ]; then
      [ -z "$shown" ] || printf '%s\n' "$shown" | clean
      if [ -n "$first_cursor" ] && [ "$PC_COMPLETE" = true ]; then
        printf 'no more matches for "%s" after this --cursor value\n' "$CS_QUERY" | clean
      elif [ -z "$stop" ] && [ "$failed_apps" -gt 0 ]; then
        printf 'no code matches "%s" in the apps that were searched\n' "$CS_QUERY" | clean
      else
        _code_no_match | clean
      fi
      shown=""
    fi
  fi
  [ "$skipped" = 0 ] || skip="$(_pc_plural "$skipped" file) (binary or above 32 MiB; citt code-file reads a file)"
  [ "$skipped_lines" = 0 ] || skip="${skip:+$skip, }$(_pc_plural "$skipped_lines" line) given up at the time limit"
  if [ -n "$skip" ]; then
    shown="${shown:+$shown
}skipped: $skip"
  fi
  _code_footer "$shown" | clean
  return "$V_EXIT"
}

# --- citt code-file --project ----------------------------------------------------------------------

# _pc_file_cmd FIRST LAST: the command that reads the lines FIRST to LAST of the same file. Under --out FILE its file
# is FILE.next, so the lines written stay.
_pc_file_cmd() {
  local o
  o="--lines $1-$2$(project_arg)"
  [ -z "$CF_OUT" ] || o="$o --out $(shq "$CF_OUT.next")"
  [ "$CITT_JSON" != 1 ] || o="$o --json"
  case "$CF_PACKAGE" in -*) set -- dash ;; esac
  case "$CF_PATH" in -*) set -- dash ;; esac
  if [ "$1" = dash ]; then
    printf '%s %s -- %s %s' "$CITT_CMD" "$o" "$(shq "$CF_PACKAGE")" "$(shq "$CF_PATH")"
  else
    printf '%s %s %s %s' "$CITT_CMD" "$(shq "$CF_PACKAGE")" "$(shq "$CF_PATH")" "$o"
  fi
}

# _pc_file_refusal: the reason and the next: line of a refused file read, then exit.
_pc_file_refusal() {
  local msg next rc size cap search
  search="run citt code-search QUERY$(project_arg) --package $(shq "$CF_PACKAGE")"
  case "$CODE:$(body_field '.error')" in
    400:?*)
      msg="this is not the path of a file in the code of $CF_PACKAGE"
      next="$search to list the paths of its matching files, then pass a path as printed there"
      rc=7
      ;;
    404:?*)
      msg="no file at this path in the code of $CF_PACKAGE in $(_pc_project_words)"
      next="$search to list the paths of its matching files, then pass a path as printed there"
      rc=4
      ;;
    409:tree_not_prepared)
      msg="the decompiled code of $CF_PACKAGE is not prepared yet"
      next="$search, which prepares the code and waits for it, then run this command again"
      rc=5
      ;;
    409:tree_archived)
      msg="the decompiled code of $CF_PACKAGE is archived and could not be restored now"
      next="run the same command again in a few minutes"
      rc=5
      ;;
    413:*)
      size="$(body_field '.size')"
      cap="$(body_field '.limit')"
      msg="the file is too large to print"
      if is_uint "$size" && is_uint "$cap"; then msg="$msg ($size bytes; one read has at most $cap bytes)"; fi
      next="run citt export-sources$(project_arg) --apps $(shq "$CF_PACKAGE") to download the files of the app, this one included"
      rc=7
      ;;
    *) fail_http ;;
  esac
  err "$CITT_CMD: $msg"
  err "next: $next"
  [ "$CITT_JSON" != 1 ] || { cat "$RESP"; printf '\n'; }
  exit "$rc"
}

# cmd_project_code_file: citt code-file PACKAGE PATH with --project or --project-id. The file is read whole and
# --lines A-B is cut here.
cmd_project_code_file() {
  local total a b n=0 end span to note="" next="" id text
  check_project_flags optional
  [ -z "$build" ] || err "$CITT_CMD: --build-id is ignored with --project (a project app has one build)"
  [ -z "$corpus" ] || err "$CITT_CMD: --corpus is ignored with --project (the path names the file)"
  need_auth
  resolve_project
  _pc_resolve "$CF_PACKAGE"
  id="${PC_IDS[0]}"
  http GET "$CITT_V1/project-apps/$id/file$(query path "$CF_PATH")"
  [ "$CODE" = 200 ] || _pc_file_refusal
  text="$(tmpfile pc_file_text)"
  total="$(awk 'END { print NR }' "$RESP")"
  a="${first:-1}"
  b="${last:-$total}"
  [ "$b" -le "$total" ] || b="$total"
  if [ "$a" -le "$b" ]; then
    n=$((b - a + 1))
    awk -v a="$a" -v b="$b" 'NR > b { exit } NR >= a { print }' "$RESP" >"$text"
  fi
  if [ "$CITT_JSON" = 1 ]; then
    jq -Rnc --arg p "$CF_PACKAGE" --argjson id "$id" --arg f "$CF_PATH" --argjson a "$a" --argjson t "$total" \
      '{package: $p, project_app_id: $id, path: $f, first_line: $a, lines: [inputs], total_lines: $t, truncated: false}' "$text"
    return 0
  fi
  end=$((a + n - 1))
  if [ -n "$lines" ] && [ "$n" -gt 0 ]; then
    if [ "$a" -gt 1 ] || [ "$end" -lt "$total" ]; then note=" (the requested lines)"; fi
    if [ "$end" -lt "$total" ]; then
      span="$n"
      to=$((end + span))
      [ "$to" -le "$total" ] || to="$total"
      next="$(_pc_file_cmd $((end + 1)) "$to")"
    fi
  fi
  if [ -n "$out" ]; then
    cat "$text" >"$out" 2>/dev/null || _code_out_fail "$out"
    printf '%s lines written to %s\n' "$n" "$out"
  elif [ "$n" -gt 0 ]; then
    awk -v a="$a" -v w="${#end}" '{ printf "%" w "d  %s\n", a + NR - 1, $0 }' "$text"
  fi
  if [ "$n" = 0 ]; then
    printf 'file: %s (%s), no lines in this range; the file has %s lines\n' "$CF_PATH" "$CF_PACKAGE" "$total"
  else
    printf 'file: %s (%s), lines %s-%s of %s\n' "$CF_PATH" "$CF_PACKAGE" "$a" "$end" "$total"
  fi
  printf 'complete: yes%s\n' "$note"
  [ -z "$next" ] || printf 'next: %s\n' "$next"
  return 0
}

# --- Design 9: a store search that cannot answer names the project search ---------------------------

# _pc_lookup PACKAGE...: one line per package that is an app of a project of the caller: the project search of it.
# It reads the project list and, per project, its apps of that package id, with at most PC_HINT_GETS_MAX requests.
# It runs in a subshell with its own answer files; any failure ends it with no line.
_pc_lookup() {
  local plist p id name ref gets=0 done_n=0 w
  RESP="$(tmpfile pc_hint)"
  HDRS="$(tmpfile pc_hint_hdrs)"
  CITT_JSON=0
  HTTP_RETRY=no
  http GET "$CITT_V1/projects"
  ok || return 0
  plist="$(jq -r '[.projects[]? | {id: .project_id, name: (.name // "")}] as $l | $l | sort_by(.id) | reverse | .[]
    | . as $x | "\(.id)\t\([$l[] | select(.name == $x.name)] | length)\t\(.name)"' "$RESP" 2>/dev/null)" || return 0
  [ -n "$plist" ] || return 0
  for p in "$@"; do
    [ "$done_n" -lt "$PC_HINT_PACKAGES_MAX" ] || break
    done_n=$((done_n + 1))
    while IFS=$'\t' read -r id w name; do
      is_uint "$id" || continue
      [ "$gets" -lt "$PC_HINT_GETS_MAX" ] || break
      gets=$((gets + 1))
      HTTP_RETRY=no
      http GET "$CITT_V1/projects/$id/apps$(query q "$p")"
      ok || continue
      jq -e --arg p "$p" 'any(.apps[]?; .package_id == $p)' "$RESP" >/dev/null 2>&1 || continue
      ref="--project $(shq "$name")"
      if [ -z "$name" ] || [ "$w" != 1 ] || [ "$name" != "$(printf '%s' "$name" | clean)" ]; then ref="--project-id $id"; fi
      w=""
      [ "$CS_REGEX" != 1 ] || w="$w --regex"
      [ "$CS_CASE" != 1 ] || w="$w --case-sensitive"
      w="$w $ref --package $(shq "$p")"
      case "$CS_QUERY" in
        -*) printf '%s%s -- %s\n' "$CITT_CMD" "$w" "$(shq "$CS_QUERY")" ;;
        *) printf '%s %s%s\n' "$CITT_CMD" "$(shq "$CS_QUERY")" "$w" ;;
      esac
      break
    done <<EOF
$plist
EOF
  done
}

# _pc_store_hint WHERE [FILE]: after a store search with --package: WHERE err, the search was refused (code search
# unavailable or not enabled for the account); WHERE out, the answer in FILE is complete and no build of the packages
# is in the store index (no part of the index was read). Prints "next: <the project search>" for each package that
# is an app of a project of the caller: on stderr for err and under --json, else on stdout under the footer.
_pc_store_hint() {
  local where="$1" file="${2:-}" found line
  [ "$CITT_CMD" = "citt code-search" ] && [ -z "$OPT_PROJECT$OPT_PROJECT_ID" ] || return 0
  [ "${#packages[@]}" -gt 0 ] || return 0
  if [ "$where" = out ]; then
    jq -e '.complete == true and (.shards | type) == "object" and (.shards.total // 0) == 0
      and ((.counts.matches.value // 0) == 0)' "$file" >/dev/null 2>&1 || return 0
  fi
  found="$(_pc_lookup ${packages[@]+"${packages[@]}"} 2>/dev/null)" || return 0
  [ -n "$found" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$where" = err ] || [ "$CITT_JSON" = 1 ]; then err "next: $line"; else printf 'next: %s\n' "$line" | clean; fi
  done <<EOF
$found
EOF
  return 0
}
