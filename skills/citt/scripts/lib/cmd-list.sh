#!/usr/bin/env bash
# lib/cmd-list.sh: citt list and citt score-placements (TASK-1948).
# citt list reads a stored list version page by page (POST /lists, the wait for its generation when the answer is 202, then
# GET /lists/{id} per cursor) and, with --csv or
# --format, writes files of its list export, checked like every export (lib/cmd-export.sh). citt score-placements sends
# the text of a placement report to POST /lists/score and writes scored.csv and summary.json; it reads no column of the
# file, and the request body reaches curl on stdin, so the plugin writes the report to no file.
# shellcheck shell=bash disable=SC2034

# The name of the list product (decision D389 of TASK-1927). This is the one line of the plugin sources that has it.
CITT_LIST_NAME="CITT Verified Inventory"

LIST_PROFILES="low medium high"
LIST_PLATFORMS="android ios"
LIST_FORMATS="dv360 google-ads meta ttd xandr"

# _one_of VALUE WORD...: VALUE is one of the words.
_one_of() {
  local v="$1"
  shift
  case "$v" in '' | *[!a-z0-9-]*) return 1 ;; esac
  case " $* " in *" $v "*) return 0 ;; esac
  return 1
}

# _list_pair_flags: checks --profile, --platform and --list-version of the caller (its locals profile, platform, version;
# PLATFORM_NEEDED=1 when the platform is required).
_list_pair_flags() {
  [ -n "$profile" ] || usage_error "give --profile low, medium or high"
  # shellcheck disable=SC2086
  _one_of "$profile" $LIST_PROFILES || usage_error "--profile $profile: the profiles are low, medium and high"
  if [ -z "$platform" ]; then
    [ "$1" != needed ] || usage_error "give --platform android or ios"
  else
    # shellcheck disable=SC2086
    _one_of "$platform" $LIST_PLATFORMS || usage_error "--platform $platform: the platforms are android and ios"
  fi
  if [ -n "$version" ]; then
    is_uint "$version" || usage_error "--list-version needs a whole number from 1"
    [ "$version" -ge 1 ] || usage_error "--list-version needs a whole number from 1"
  fi
}

# _list_fail: the line and the exit status of a failed answer of a list route, where the route has a refusal of its own;
# every other answer ends in fail_http. Reads the caller's locals profile, platform and version.
_list_fail() {
  local error message p pl
  error="$(body_field '.error')"
  case "$CODE:$error" in
    404:not_found)
      if [ -n "$version" ]; then
        fail_out 4 "no version $version of the $profile list on ${platform:-android} is stored; run the command without --list-version for the newest one"
      fi
      fail_out 4 "this list is not stored any more; run the command again"
      ;;
    403:staff_only)
      fail_out 3 "--queue is not enabled for this account; run the command again without --queue, or contact support to request access"
      ;;
    409:score_no_list)
      p="$(body_field '.profile')"
      pl="$(body_field '.platform')"
      # shellcheck disable=SC2086
      _one_of "$p" $LIST_PROFILES || p="$profile"
      # shellcheck disable=SC2086
      _one_of "$pl" $LIST_PLATFORMS || pl="${platform:-android}"
      fail_out 5 "no list of profile $p on $pl is stored; store one with: citt list --profile $p --platform $pl"
      ;;
    413:*)
      fail_out 7 "the report is above the 2 MiB of one request; split it into files below that size, each with the header line, and score each file"
      ;;
    503:service_busy)
      fail_out 8 "the service is generating other lists; run the command again in a minute"
      ;;
    400:score_* | 400:csv_invalid)
      # The service's sentence names the fields of the request; the options of this command have the same words.
      message="$(plain_message "$(body_field '.message')" | sed -e 's/id_column/--id-column/g' -e 's/impressions_column/--impressions-column/g' -e 's/spend_column/--spend-column/g')"
      fail_out 7 "request rejected: ${message:-the service cannot read this file as a placement report}"
      ;;
  esac
  fail_http
}

# _list_generation_wait ID: polls GET /lists/generations/ID until its state is ready, then reads the first page of its list
# into $RESP. The wait is bounded by $gwait seconds (exit 12 with the re-run line). Reads the caller's locals profile, platform,
# version and gwait.
_list_generation_wait() {
  local id="$1" st state reason message list_id rerun start
  st="$(tmpfile list_generation)"
  rerun="citt list --profile $profile --platform ${platform:-android} --generation-id $id"
  wait_deadline "$gwait" "the list is still generating after $gwait s; re-run: $rerun"
  start="$(now_s)"
  while :; do
    http GET "$CITT_V1/lists/generations/$id"
    ok || _list_fail
    cp "$RESP" "$st"
    state="$(jq -r '.state // empty' "$st")"
    case "$state" in
      ready) break ;;
      failed)
        reason="$(jq -r '.reason // empty' "$st")"
        message="$(plain_message "$(jq -r '.message // empty' "$st")")"
        case "$reason" in
          list_not_ready) fail_out 5 "${message:-the results of this profile are being assembled again and no list is stored yet; run the command again later}" ;;
          service_busy) fail_out 8 "${message:-the service is generating other lists; run the command again in a minute}" ;;
          *) fail_out 1 "${message:-the list could not be generated; run the command again}" ;;
        esac
        ;;
      generating) ;;
      *) die 1 "unexpected response from the server" ;;
    esac
    if [ $(($(now_s) - start)) -ge "$gwait" ]; then
      err "$CITT_CMD: the list is still generating after $gwait s; re-run: $rerun"
      exit 12
    fi
    poll_sleep "$(jq -r '.poll_after_seconds // empty' "$st")"
  done
  wait_done
  list_id="$(jq -r '.list_id // empty' "$st")"
  is_uint "$list_id" || die 1 "unexpected response from the server"
  http GET "$CITT_V1/lists/$list_id"
  ok || _list_fail
}

# _list_exit: the EXIT trap of citt list while it writes files. After a failed check of the archive (exit 11) the zip, its
# extracted files and the folders this run created are removed, so nothing is left under the output folder.
_LIST_EXPORT=""
_list_exit() {
  local rc=$?
  if [ "$rc" = 11 ] && [ -n "${DL:-}" ] && [ -n "$_LIST_EXPORT" ]; then
    rm -rf "$DL/$_LIST_EXPORT.tmp" 2>/dev/null
    rm -f "$DL/$_LIST_EXPORT.zip" "$DL/$_LIST_EXPORT.zip.part" 2>/dev/null
    rmdir "$DL" 2>/dev/null && rmdir "${EXPORT_DIR:-}" 2>/dev/null
  fi
  _citt_cleanup
  return 0
}

cmd_list() {
  local profile="" platform="" version="" csv=0 formats="" out="" export_id="" timeout="" gwait="" generation_id="" n f
  CITT_CMD="citt list"
  while [ $# -gt 0 ]; do
    take_project_flag "$@"
    n=$?
    if [ "$n" -gt 0 ]; then
      shift "$n"
      continue
    fi
    case "$1" in
      --profile)
        need_value "$1" $#
        profile="$2"
        shift
        ;;
      --platform)
        need_value "$1" $#
        platform="$2"
        shift
        ;;
      --list-version)
        need_value "$1" $#
        version="$2"
        shift
        ;;
      --csv) csv=1 ;;
      --format)
        need_value "$1" $#
        f="$2"
        # shellcheck disable=SC2086
        _one_of "$f" $LIST_FORMATS || usage_error "--format $f: the formats are dv360, google-ads, meta, ttd and xandr"
        case " $formats " in *" $f "*) ;; *) formats="$formats${formats:+ }$f" ;; esac
        shift
        ;;
      --out)
        need_value "$1" $#
        out="$2"
        shift
        ;;
      --export-id)
        need_value "$1" $#
        export_id="$2"
        shift
        ;;
      --timeout)
        need_value "$1" $#
        timeout="$2"
        shift
        ;;
      --wait)
        need_value "$1" $#
        gwait="$2"
        shift
        ;;
      --generation-id)
        need_value "$1" $#
        generation_id="$2"
        shift
        ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_list
        exit 0
        ;;
      *) usage_error "unknown option $1" ;;
    esac
    shift
  done
  _list_pair_flags needed
  [ -n "$gwait" ] || gwait=900
  is_uint "$gwait" || usage_error "--wait needs a number of seconds"
  if [ -n "$generation_id" ]; then
    is_uint "$generation_id" || usage_error "--generation-id needs a number"
    [ -z "$version" ] || usage_error "--generation-id and --list-version are 2 ways to name a list; give one"
  fi
  local files=0
  if [ "$csv" = 1 ] || [ -n "$formats" ]; then files=1; fi
  if [ "$files" = 1 ]; then
    if [ -z "$OPT_PROJECT" ] && [ -z "$OPT_PROJECT_ID" ]; then
      usage_error "--csv and --format write files of a list export, which belongs to a project: give --project NAME or --project-id N"
    fi
    check_project_flags
    [ -n "$timeout" ] || timeout=540
    is_uint "$timeout" || usage_error "--timeout needs a number of seconds"
    if [ -n "$export_id" ] && ! is_uint "$export_id"; then usage_error "--export-id needs a number"; fi
    require_unzip
  else
    if [ -n "$out" ] || [ -n "$export_id" ] || [ -n "$timeout" ]; then
      usage_error "--out, --export-id and --timeout go with --csv or --format"
    fi
    if [ -n "$OPT_PROJECT" ] || [ -n "$OPT_PROJECT_ID" ]; then
      usage_error "--project and --project-id go with --csv or --format"
    fi
  fi
  need_auth

  # The whole list: the first page, then one page per cursor.
  local body pages doc list_id lv cursor="" next
  body="$(tmpfile list_body)"
  jq -nc --arg p "$profile" --arg pl "$platform" --arg v "$version" \
    '{profile: $p, platform: $pl} + (if $v == "" then {} else {list_version: ($v | tonumber)} end)' >"$body"
  if [ -n "$generation_id" ]; then
    _list_generation_wait "$generation_id"
  else
    http POST "$CITT_V1/lists" "$body"
    ok || _list_fail
    # 202: the service generates the list; the answer names the generation (200 is a stored version or an older service).
    if [ "$CODE" = 202 ]; then
      generation_id="$(body_field '.generation_id')"
      is_uint "$generation_id" || die 1 "unexpected response from the server"
      _list_generation_wait "$generation_id"
    fi
  fi
  jq -e '(.list_id | type == "number") and (.rows | type == "array")' "$RESP" >/dev/null 2>&1 \
    || die 1 "unexpected response from the server"
  list_id="$(jq -r '.list_id' "$RESP")"
  is_uint "$list_id" || die 1 "unexpected response from the server"
  pages="$_CITT_TMP/list_pages"
  (umask 077; mkdir -p "$pages") || die 1 "cannot create a temporary directory"
  n=0
  cp "$RESP" "$pages/$(printf '%06d' "$n")"
  while :; do
    next="$(jq -r '.next_cursor // empty' "$RESP")"
    [ -n "$next" ] || break
    [ "$next" != "$cursor" ] || die 1 "unexpected response from the server: the same cursor twice"
    cursor="$next"
    n=$((n + 1))
    http GET "$CITT_V1/lists/$list_id$(query cursor "$cursor")"
    ok || _list_fail
    jq -e '.rows | type == "array"' "$RESP" >/dev/null 2>&1 || die 1 "unexpected response from the server"
    cp "$RESP" "$pages/$(printf '%06d' "$n")"
  done
  doc="$(tmpfile list_doc)"
  jq -c -s '.[0] as $h
    | {list_id: $h.list_id, profile: $h.profile, platform: $h.platform, list_version: $h.list_version,
       list_generated_at: $h.list_generated_at, row_count: $h.row_count, rows_sha256: $h.rows_sha256,
       product_name: $h.product_name, certificate_name: $h.certificate_name, rows: (map(.rows) | add)}' "$pages"/* >"$doc" \
    || die 1 "unexpected response from the server"
  lv="$(jq -r '.list_version' "$doc")"

  if [ "$files" = 0 ]; then
    if [ "$CITT_JSON" = 1 ]; then
      cat "$doc"
      return 0
    fi
    jq -r '(.rows | length) as $n
      | "List \(.list_id) (\(.product_name)): profile \(.profile), platform \(.platform), version \(.list_version), generated \(.list_generated_at)",
        "\($n) row\(if $n == 1 then "" else "s" end): "
          + ([.rows[].list_state] as $s | ["pass", "fail", "not_captured", "not_assessed"]
             | map(. as $w | "\($w) \([$s[] | select(. == $w)] | length)") | join(", ")),
        "Columns: " + (if $n > 0 then (.rows[0] | keys_unsorted | join(", ")) else "none (the list has no rows)" end)' "$doc"
    printf 'Next: citt list --profile %s --platform %s --list-version %s --project NAME --csv\n' "$profile" "$platform" "$lv"
    return 0
  fi

  # The list export of the project: create or resume, then poll.
  resolve_project
  if [ -z "$export_id" ]; then
    jq -nc --argjson id "$list_id" --arg k "plugin-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" \
      '{kind: "list", list_id: $id, idempotency_key: $k}' >"$body"
    call POST "$CITT_V1/projects/$PROJECT_ID/exports" "$body"
    export_id="$(body_field '.export_id')"
    is_uint "$export_id" || die 1 "unexpected response from the server"
  fi
  E_KIND="export"
  E_EXPORT="$export_id"
  local rerun
  rerun="citt list --profile $profile --platform $platform --list-version $lv $(project_ref)"
  [ "$csv" = 0 ] || rerun="$rerun --csv"
  for f in $formats; do rerun="$rerun --format $f"; done
  [ -z "$out" ] || rerun="$rerun --out $(shq "$out")"
  rerun="$rerun --export-id $export_id"

  local st status start kind of
  st="$(tmpfile export_status)"
  start="$(now_s)"
  wait_deadline "$timeout" "still running after $timeout s; re-run: $rerun"
  while :; do
    call GET "$CITT_V1/exports/$export_id"
    cp "$RESP" "$st"
    kind="$(body_field '.kind')"
    case "$kind" in
      list) ;;
      results | sources) usage_error "export $export_id is a $kind export; download it with citt export-$kind" ;;
      *) usage_error "export $export_id is no list export" ;;
    esac
    of="$(body_field '.list_id')"
    [ "$of" = "$list_id" ] \
      || usage_error "export $export_id is of list $of, and this command read list $list_id; run the command without --export-id"
    status="$(body_field '.status')"
    case "$status" in done | failed) break ;; esac
    if [ $(($(now_s) - start)) -ge "$timeout" ]; then
      if [ "$CITT_JSON" = 1 ]; then
        cat "$st"
        printf '\n'
      else
        jq -r '"Export \(.export_id) (list \(.list_id)): \(.status)\(if .waiting_on then " on " + .waiting_on else "" end)"' "$st"
      fi
      err "$CITT_CMD: still running after $timeout s; re-run: $rerun"
      exit 12
    fi
    poll_sleep "$(jq -r '.poll_after_seconds // empty' "$st")"
  done
  wait_done
  if [ "$status" = failed ]; then
    die 8 "export $export_id failed: $(jq -r '.error // "no error given"' "$st")"
  fi

  # Download and checks, then only the chosen files go to <out>/lists/.
  _LIST_EXPORT="$export_id"
  trap _list_exit EXIT
  _export_out_dir "$out"
  _export_download "$export_id" "$st"
  local man tmp sel name wanted
  man="$(tmpfile manifest)"
  _export_verify "$export_id" "$EXPORT_ZIP" "$man"
  tmp="$EXPORT_TMP"
  jq -e '.kind == "list" and (.list | type == "object")' "$man" >/dev/null 2>&1 \
    || { rm -rf "$tmp"; die 11 "export $export_id rejected: its manifest is not the one of a list export"; }
  wanted="$(jq -nc --argjson csv "$csv" --arg f "$formats" \
    '(if $csv == 1 then ["csv"] else [] end) + ($f | split(" ") | map(select(. != "") | if . == "google-ads" then "google_ads" else . end))')"
  name="$(jq -r --argjson w "$wanted" '[.files[].format] as $have | $w | map(select(. as $x | $have | index($x) | not)) | join(", ")' "$man")"
  [ -z "$name" ] || { rm -rf "$tmp"; die 11 "export $export_id rejected: the archive has no file of format $name"; }
  sel="$(tmpfile list_sel)"
  jq -c --argjson w "$wanted" '[.files[] | select(.format as $x | $w | index($x))]' "$man" >"$sel"
  mkdir -p "$tmp/stage/lists"
  while IFS= read -r name; do
    case "$name" in */*) _reject "$export_id" "$name" ;; esac
    cp "$tmp/zip/$name" "$tmp/stage/lists/$name" || { rm -rf "$tmp"; die 1 "cannot write under $EXPORT_DIR"; }
  done < <(jq -r '.[].name' "$sel")
  : >"$_CITT_TMP/updated"
  _place "$tmp/stage" "$EXPORT_DIR"
  rm -rf "$tmp"
  rm -f "$EXPORT_ZIP"
  rmdir "$DL" 2>/dev/null

  local show="$EXPORT_DIR/lists"
  if [ "$CITT_JSON" = 1 ]; then
    jq -c --arg d "$show" --slurpfile sel "$sel" '. + {files: ($sel[0] | map("\($d)/\(.name)"))}' "$doc"
    return 0
  fi
  jq -r '"Export \(.export_id) (list \(.list_id), \(.apps_requested // 0) rows) done: \(.bytes // 0) bytes."' "$st"
  jq -r --arg d "$show" '.[] | (if .role == "list_csv" then ["row", "rows"] else ["entry", "entries"] end) as $u
    | "Wrote \($d)/\(.name) (\(.entries) \(if .entries == 1 then $u[0] else $u[1] end))"' "$sel"
  jq -r '.[] | select(.over_cap == true) | "\(.name) has more entries than its platform takes in one list; the file has every entry."' "$sel"
  jq -r '.[] | select(.below_floor == true) | "\(.name) has fewer entries than the smallest list its platform takes."' "$sel"
  if [ -n "$formats" ]; then
    jq -r '(.skipped // []) | length as $n | select($n > 0)
      | "Skipped \($n) row\(if $n == 1 then " that has" else "s that have" end) no entry in the platform files: "
        + (group_by(.reason) | map("\(.[0].reason) \(length)") | join(", "))
        + " (first: " + (.[0:5] | map(.identifier) | join(", ")) + ")."' "$man"
  fi
  if [ "$UPDATED" -gt 0 ]; then
    printf '%s file%s updated since the last export.\n' "$UPDATED" "$([ "$UPDATED" = 1 ] || printf s)"
  fi
}

# _score_tables: the summary of a scoring answer on stdin as text.
_score_tables() {
  jq -r '
    def pct: "\(. / 100 | floor).\(. % 100 | tostring | if length < 2 then "0" + . else . end)%";
    def share($k): [$k, ((.apps // 0) | tostring), ((.impressions // 0) | tostring), ((.share_bp // 0) | pct)]
      + (if .spend then [.spend] else [] end);
    def text: map(map(if . == null then "-" else tostring end)) as $r
      | ($r[0] | length) as $n
      | [range(0; $n) as $i | ($r | map((.[$i] // "") | length) | max)] as $w
      | $r[] | . as $row
      | [range(0; $n) as $i | ($row[$i] // "") | if $i == $n - 1 then . else . + ([range(0; $w[$i] + 2 - length)] | map(" ") | join("")) end]
      | join("") | sub(" +$"; "");
    .summary as $s
    | ($s.spend != null) as $spend
    | "Scored \($s.rows) row\(if $s.rows == 1 then "" else "s" end) against list \(.list_id) (profile \(.profile), version \(.list_version)): \($s.apps) apps, \($s.unrecognised) unrecognised, \($s.impressions) impressions, \($s.impressions_missing) rows without impressions\(if $spend then ", spend \($s.spend)" else "" end).",
      "",
      ([["State", "Apps", "Impressions", "Share"] + (if $spend then ["Spend"] else [] end)]
        + [("pass", "fail", "not_assessed", "not_captured", "not_in_universe") as $k | ($s.by_state[$k] // {}) | share($k)] | text),
      (($s.by_failing_dimension // {}) as $d
        | (["content", "audience", "ad_experience", "data_practices", "supply_chain", "publisher_health"] | map(select($d[.] != null))) as $known
        | ($known + ($d | keys - $known)) as $keys
        | select(($keys | length) > 0)
        | "",
          ([["Failing dimension", "Apps", "Impressions", "Share"] + (if $spend then ["Spend"] else [] end)]
            + [$keys[] as $k | $d[$k] | share($k)] | text),
          "An app that fails 2 dimensions is in 2 rows of this table, so its shares can sum to more than the share of fail."),
      (($s.top_fail // []) | select(length > 0)
        | "",
          "Top failing apps by impressions:",
          ([["App", "Title", "Impressions", "Fail reasons"]]
            + map(. as $a | [.identifier, .title, (.impressions | tostring),
                (.fail_reasons | map(. as $r | "\(.dimension): \(.title)"
                  + (if .source == "llm_content" then
                       " [source llm_content"
                       + (([$a.checks[]? | select(.dimension == $r.dimension and .id == $r.id) | .note | strings] | first) as $n
                          | if $n then ", screen line: \($n)" else "" end) + "]"
                     else "" end)) | join("; "))]) | text)),
      "",
      "Apps without a capture (would_queue): \(.queue.would_queue // 0)",
      (.queue | select(.request_id != null)
        | "Queue request \(.request_id): \(.placed) placed, \(.already_head) already at the head, \(.captured) captured, \(.absent) absent, \(.over_cap) over the cap.")'
}

cmd_score_placements() {
  local file="" profile="" platform="" version="" idc="" imc="" spc="" queue=0 out="" force=0 f
  CITT_CMD="citt score-placements"
  while [ $# -gt 0 ]; do
    case "$1" in
      --profile)
        need_value "$1" $#
        profile="$2"
        shift
        ;;
      --platform)
        need_value "$1" $#
        platform="$2"
        shift
        ;;
      --list-version)
        need_value "$1" $#
        version="$2"
        shift
        ;;
      --id-column)
        need_value "$1" $#
        idc="$2"
        shift
        ;;
      --impressions-column)
        need_value "$1" $#
        imc="$2"
        shift
        ;;
      --spend-column)
        need_value "$1" $#
        spc="$2"
        shift
        ;;
      --queue) queue=1 ;;
      --out)
        need_value "$1" $#
        out="$2"
        shift
        ;;
      --force) force=1 ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_score_placements
        exit 0
        ;;
      --) ;;
      -?*) usage_error "unknown option $1" ;;
      *)
        [ -z "$file" ] || usage_error "give one placement report; score each file with its own run"
        file="$1"
        ;;
    esac
    shift
  done
  [ -n "$file" ] || usage_error "give the placement report, a CSV file"
  _list_pair_flags optional
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then usage_error "cannot read $file"; fi
  # The file is sent as JSON text: it has to be UTF-8, and it has to come back from jq byte for byte.
  if command -v iconv >/dev/null 2>&1 && ! iconv -f UTF-8 -t UTF-8 "$file" >/dev/null 2>&1; then
    usage_error "$file is no UTF-8 text; save the report as UTF-8 CSV and run the command again"
  fi
  jq -jRs . "$file" 2>/dev/null | cmp -s - "$file" \
    || usage_error "$file is no UTF-8 text; save the report as UTF-8 CSV and run the command again"
  if [ -z "$out" ]; then
    f="$(basename "$file")"
    case "$f" in ?*.*) f="${f%.*}" ;; esac
    out="$(dirname "$file")/$f.scored"
  fi
  if [ -e "$out" ] && [ ! -d "$out" ]; then usage_error "$out is no folder; give another folder with --out"; fi
  for f in scored.csv summary.json; do
    if [ -e "$out/$f" ] && [ "$force" = 0 ]; then
      usage_error "$out/$f exists; give --force to replace it, or another folder with --out"
    fi
  done
  need_auth

  # One request. The body is built by jq and read by curl from a pipe.
  HTTP_BODY_STDIN=1
  http POST "$CITT_V1/lists/score" < <(jq -Rsc --arg p "$profile" --arg pl "$platform" --arg v "$version" --arg idc "$idc" \
    --arg imc "$imc" --arg spc "$spc" --argjson q "$queue" \
    '{profile: $p, csv: .}
     + (if $pl == "" then {} else {platform: $pl} end)
     + (if $v == "" then {} else {list_version: ($v | tonumber)} end)
     + (if $idc == "" then {} else {id_column: $idc} end)
     + (if $imc == "" then {} else {impressions_column: $imc} end)
     + (if $spc == "" then {} else {spend_column: $spc} end)
     + (if $q == 1 then {queue: true} else {} end)' "$file")
  ok || _list_fail
  jq -e '(.scored_csv | type == "string") and (.summary | type == "object") and (.summary.by_state | type == "object")
         and (.queue | type == "object") and has("list_id") and has("list_version") and has("profile")' "$RESP" >/dev/null 2>&1 \
    || die 1 "unexpected response from the server"

  # scored.csv is the scored_csv string as it is; summary.json has the form the script of the service writes
  # (1 space of indent, the summary's keys, then list_id, list_version, profile and queue).
  mkdir -p "$out" 2>/dev/null || die 1 "cannot create $out"
  if ! jq -j '.scored_csv' "$RESP" >"$out/scored.csv.part" \
    || ! jq --indent 1 '.summary + {list_id, list_version, profile, queue}' "$RESP" >"$out/summary.json.part"; then
    rm -f "$out/scored.csv.part" "$out/summary.json.part"
    die 1 "cannot write under $out"
  fi
  mv -f "$out/scored.csv.part" "$out/scored.csv" || die 1 "cannot write under $out"
  mv -f "$out/summary.json.part" "$out/summary.json" || die 1 "cannot write under $out"

  if [ "$CITT_JSON" = 1 ]; then
    jq -c --arg d "$out" '.summary + {list_id, list_version, profile, queue} + {files: ["\($d)/scored.csv", "\($d)/summary.json"]}' "$RESP"
    return 0
  fi
  _score_tables <"$RESP"
  printf 'Wrote %s\nWrote %s\n' "$out/scored.csv" "$out/summary.json"
}
