#!/usr/bin/env bash
# lib/cmd-submit.sh: citt submit.
# shellcheck shell=bash disable=SC2034

SUBMIT_LIMIT=2097152

# _package_of ARG: a package id or the id of a Google Play URL; "ios <id>" for an App Store URL or a
# numeric App Store id (D227).
_package_of() {
  local a="$1" id
  case "$a" in
    *apps.apple.com* | *itunes.apple.com*)
      id="$(printf '%s' "$a" | sed -n 's#.*/id\([0-9][0-9]*\).*#\1#p')"
      [ -n "$id" ] || usage_error "no id in the App Store URL: $a"
      printf 'ios %s' "$id"
      ;;
    http://* | https://*)
      case "$a" in *play.google.com*) ;; *) usage_error "not a package id, Google Play URL or App Store URL: $a" ;; esac
      id="$(printf '%s' "$a" | sed -n 's/.*[?&]id=\([^&#]*\).*/\1/p')"
      [ -n "$id" ] || usage_error "no id parameter in the Google Play URL: $a"
      printf '%s' "$id"
      ;;
    *[!0-9]* | "") printf '%s' "$a" ;;
    *) printf 'ios %s' "$a" ;;
  esac
}

# _submit_free_text: a free scan's response (D217): the app, its project, and the next step.
_submit_free_text() {
  jq -r '.project as $p | .project_id as $id | .apps[]
    | if .status == "not_found" then "Not found, \(.platform): \(.package_id) (\(.reason // "-"))."
      elif .outcome == "existing" and (.up_to_date == true) then "Free scan: \(.package_id) is up to date with the current rule pack in \"\($p)\" (project id \($id))."
      elif .outcome == "existing" then "Free scan: \(.package_id) is already in \"\($p)\" (project id \($id)), status \(.status)."
      else "Free scan: \(.package_id) queued in \"\($p)\" (project id \($id))." end' "$RESP" \
    || die 1 "unexpected response from the server"
  printf 'Next: citt status --wait, then citt app PACKAGE\n'
}

# --- build files (TASK-1731) -------------------------------------------------

SUBMIT_IOS_LINE="iOS build files (.ipa) can be used with citt prompt FILE; submit takes Android build files (.apk, .xapk, .apks, .apkm)."

# The command as given, for re-run lines; the file being uploaded, and the files with their upload ids (one "id<TAB>name"
# line each) for the lines of a refusal.
PROMPT_RERUN="citt submit"
SUBMIT_FILE=""
SUBMIT_UPLOADS=""

# _submit_arg_kind ARG: sets SUBMIT_KIND to "file" for an Android build file and to "package" for anything else. An .ipa
# file, and a name with a build extension that is no file, exit 2 before any request. A link is never a file. Not run in
# a subshell: the --json document of the usage error goes to stdout.
SUBMIT_KIND=""
_submit_arg_kind() {
  local a="$1" ext
  SUBMIT_KIND=package
  case "$a" in http://* | https://*) return 0 ;; esac
  ext="$(build_ext "$a")" || return 0
  [ ! -d "$a" ] || usage_error "$a is a directory; give the build file itself"
  [ -f "$a" ] || usage_error "no such file: $a (a name that ends in .$ext is read as a build file; a package id that ends in .$ext goes in --apps)"
  [ "$ext" != ipa ] || usage_error "$SUBMIT_IOS_LINE"
  SUBMIT_KIND="file"
}

# _submit_rejection CODE: the rejection code of a validated-and-refused file in words.
_submit_rejection() {
  case "$1" in
    bad_file_type) printf 'it is not an APK, XAPK, APKS or APKM file' ;;
    not_a_zip) printf 'it cannot be read as a ZIP archive, so it may be damaged or incomplete' ;;
    zip_limits) printf 'the archive is over the limits of an upload (number of entries, or size when unpacked)' ;;
    no_manifest) printf 'it has no AndroidManifest.xml' ;;
    bundle_without_base) printf 'the bundle has no base APK' ;;
    no_app_bundle) printf 'it has no iOS app folder' ;;
    '') printf 'no reason was given' ;;
    *) printf 'reason %s' "$1" ;;
  esac
}

# _submit_file_of: the name of the file a refusal is about: the file whose upload id is the answer's upload_id or is in
# the answer's message, else the file being uploaded, else the only file of the command; empty when the answer names
# none of several.
_submit_file_of() {
  local id msg name
  id="$(body_field '.upload_id | strings')"
  msg="$(body_field '.message | strings')"
  if [ -n "$SUBMIT_UPLOADS" ]; then
    name="$(printf '%s' "$SUBMIT_UPLOADS" | LC_ALL=C awk -F '\t' -v id="$id" -v msg="$msg" \
      '$1 != "" && ($1 == id || index(msg, $1) > 0) { print $2; exit }')"
  fi
  [ -n "${name:-}" ] || name="$SUBMIT_FILE"
  if [ -z "$name" ] && [ "$(printf '%s' "$SUBMIT_UPLOADS" | grep -c .)" = 1 ]; then
    name="$(printf '%s' "$SUBMIT_UPLOADS" | cut -f2)"
  fi
  printf '%s' "$name"
}

# prompt_exit CODE ERROR MESSAGE [REJECTION]: the exit of lib/tus.sh for a file the service rejected after reading it.
prompt_exit() {
  local msg="$3"
  [ "$2" != upload_rejected ] \
    || msg="$(_submit_file_of): the service rejected the file: $(_submit_rejection "${4:-}"). Nothing was added to the project. Submit a build file the service can read (.apk, .xapk, .apks, .apkm; 500 MiB at most)."
  err "$CITT_CMD: $msg"
  if [ "$CITT_JSON" = 1 ]; then
    jq -nc --arg e "$2" --arg m "$msg" --arg r "${4:-}" --arg u "$UPLOAD_ID" \
      '{error: $e, message: $m, http_status: null}
       + (if $r == "" then {} else {rejection: $r} end)
       + (if $u == "" then {} else {upload_id: $u} end)'
  fi
  exit "$1"
}

# prompt_fail: the refusals of the upload routes and of a submit with a build file (Design 2 and 3), each with its next
# step; anything else through fail_http. lib/tus.sh calls it for a failed upload request.
prompt_fail() {
  local error message f wait
  # A submit without a build file: the shared lines, as before TASK-1731.
  [ -n "$SUBMIT_FILE$SUBMIT_UPLOADS" ] || fail_http
  error="$(body_field '.error')"
  message="$(body_field '.message')"
  f="$(_submit_file_of)"
  f="${f:+$f: }"
  case "$CODE:$error" in
    404:upload_not_found)
      fail_out 4 "${f}the uploaded file is no longer among this account's uploads, so nothing was added to the project. To upload it again, re-run: $PROMPT_RERUN"
      ;;
    409:upload_pending)
      wait="$(body_field '.retry_after_s')"
      is_uint "$wait" || wait=30
      fail_out 12 "${f}the service is still checking the uploaded file, so nothing was added to the project yet. In $wait s, re-run: $PROMPT_RERUN"
      ;;
    409:upload_rejected)
      fail_out 7 "${f}the service rejected the file: $(_submit_rejection "$(body_field '.rejection')"). Nothing was added to the project. Submit a build file the service can read (.apk, .xapk, .apks, .apkm; 500 MiB at most)."
      ;;
    400:upload_incomplete)
      fail_out 7 "${f}the upload of the file did not finish or has expired, so nothing was added to the project. To upload it again, re-run: $PROMPT_RERUN"
      ;;
    422:upload_platform_unsupported)
      fail_out 7 "${f}$SUBMIT_IOS_LINE"
      ;;
    400:invalid_request)
      # The service's reason without its "invalid request: " head (the line has "request rejected" already). 2 files of
      # one package id: the files by name in place of their upload ids.
      message="${message#invalid request: }"
      case "$message" in
        "uploads "*" are both builds of "*)
          message="${message#uploads }"
          while IFS="$(printf '\t')" read -r wait f; do
            [ -n "$wait" ] && message="${message//"$wait"/"$f"}"
          done <<EOF
$SUBMIT_UPLOADS
EOF
          fail_out 7 "$message"
          ;;
      esac
      message="$(plain_message "$message")"
      [ -z "$message" ] || fail_out 7 "request rejected: $message"
      ;;
    403:upload_not_in_plan)
      fail_out 3 "a build file needs a Researcher, Deep Researcher or Custom plan: $CITT_PRICING_URL; on Pay as you go, scan an app of Google Play with citt submit PACKAGE"
      ;;
    429:upload_quota)
      message="$(plain_message "$message")"
      fail_out 6 "${f}the uploads stored for this account are at its limit of 10 GiB${message:+ ($message)}, so the file was not uploaded and nothing was added to the project"
      ;;
    413:*)
      # A 413 of POST /submit is no upload refusal.
      [ -n "$SUBMIT_FILE" ] || fail_http
      # TASK-1718: a 413 with no error and no message of the service was made by a server in front of it.
      [ -n "$message$error" ] \
        || fail_out 7 "${f}the upload was refused with HTTP 413 before it reached the service: one of our servers in front of it did not accept a request of this size. The cause is on our side, not in the file. To try again, re-run: $PROMPT_RERUN; if it happens again, report it: citt feedback \"citt submit: HTTP 413 before the service\""
      fail_out 7 "${f}the service refused the upload: ${message:-$error} (the limit is 500 MiB)"
      ;;
    422:*)
      # A service from before TASK-1731 takes no upload in a submit.
      [ -z "$SUBMIT_UPLOADS" ] || [ -n "$error" ] \
        || fail_out 7 "this server does not take build files in citt submit yet, so nothing was added to the project; try again later, or ask about the file now: citt prompt FILE \"QUESTION\""
      ;;
  esac
  fail_http
}

# call_prompt METHOD PATH [BODY_FILE]: http, then prompt_fail unless 2xx (lib/tus.sh).
call_prompt() {
  http "$@"
  ok || prompt_fail
}

# The line of a row whose Google Play build the file replaced, after "<package id>: ".
SUBMIT_TOOK_LINE="this project had the app from Google Play; it now has the uploaded file, and the app's findings and status in this project are those of the file from now on."

# _submit_file_lines: one line per uploaded file, "<file>: <package id> <version>", from the answer's row of its upload,
# and under it the line of a row whose Google Play build the file replaced (replaced_store_build).
_submit_file_lines() {
  [ -n "$SUBMIT_UPLOADS" ] || return 0
  printf '%s\n' "$SUBMIT_UPLOADS" | jq -Rr --slurpfile r "$RESP" --arg took "$SUBMIT_TOOK_LINE" '
    select(. != "") | split("\t") as [$id, $name]
    | ([$r[0].apps[]? | select(.upload_id == $id)] | first) as $row
    | if $row == null then "\($name): uploaded; the answer lists no app for it"
      else "\($name): \($row.package_id)\(if ($row.version_name // "") == "" then "" else " \($row.version_name)" end)",
        (select($row.replaced_store_build == true)
         | "\($row.package_id): \($took)") end' \
    || die 1 "unexpected response from the server"
}

cmd_submit() {
  local csv="" apps_opt="" deep=false fresh=false rescan=false prompt="" prompt_file="" key="" n timeout=540
  local -a pkgs files
  pkgs=()
  files=()
  for n in "$@"; do
    PROMPT_RERUN="$PROMPT_RERUN $(shq "$n")"
  done
  while [ $# -gt 0 ]; do
    take_project_flag "$@"
    n=$?
    if [ "$n" -gt 0 ]; then
      shift "$n"
      continue
    fi
    case "$1" in
      --csv)
        need_value "$1" $#
        csv="$2"
        shift
        ;;
      --apps)
        need_value "$1" $#
        apps_opt="$2"
        shift
        ;;
      --deep) deep=true ;;
      --fresh) fresh=true ;;
      --rescan) rescan=true ;;
      --prompt)
        need_value "$1" $#
        prompt="$2"
        shift
        ;;
      --prompt-file)
        need_value "$1" $#
        prompt_file="$2"
        shift
        ;;
      --idempotency-key)
        need_value "$1" $#
        key="$2"
        shift
        ;;
      --timeout)
        need_value "$1" $#
        timeout="$2"
        shift
        ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_submit
        exit 0
        ;;
      -*) usage_error "unknown option $1" ;;
      *) pkgs+=("$1") ;;
    esac
    shift
  done
  check_project_flags optional
  local sources=0
  [ -n "$csv" ] && sources=$((sources + 1))
  [ -n "$apps_opt" ] && sources=$((sources + 1))
  [ "${#pkgs[@]}" -gt 0 ] && sources=$((sources + 1))
  [ "$sources" = 1 ] || usage_error "use exactly one of --csv, --apps or package arguments"
  if [ -n "$prompt" ] && [ -n "$prompt_file" ]; then usage_error "use --prompt or --prompt-file, not both"; fi
  if [ -n "$prompt_file" ]; then
    [ -r "$prompt_file" ] || usage_error "cannot read $prompt_file"
    prompt="$(cat "$prompt_file")"
  fi
  [ -n "$prompt" ] && deep=true
  is_uint "$timeout" || usage_error "--timeout needs a number of seconds"
  [ -n "$key" ] || key="plugin-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"

  # The app list, one package per line.
  local list
  list="$(tmpfile apps)"
  if [ -n "$apps_opt" ]; then
    local IFS=,
    for n in $apps_opt; do
      [ -n "$n" ] && { _package_of "$n" || exit 2; printf '\n'; } >>"$list"
    done
    unset IFS
  elif [ "${#pkgs[@]}" -gt 0 ]; then
    # TASK-1731: a build file is a line of byte 0x01 and its index in `files`; its upload id is put in after the upload.
    for n in ${pkgs[@]+"${pkgs[@]}"}; do
      _submit_arg_kind "$n"
      if [ "$SUBMIT_KIND" = file ]; then
        printf '\001%s\n' "${#files[@]}" >>"$list"
        files+=("$n")
      else
        { _package_of "$n" || exit 2; printf '\n'; } >>"$list"
      fi
    done
  fi
  if [ -n "$csv" ]; then [ -r "$csv" ] || usage_error "cannot read $csv"; fi

  need_auth
  local project="$OPT_PROJECT" project_id=null free=0
  # D217: without a project, an account without `research` scans into its free project.
  if [ -z "$OPT_PROJECT" ] && [ -z "$OPT_PROJECT_ID" ]; then
    free_account
    free=1
    E_KIND=free_submit
  fi
  if [ -n "$OPT_PROJECT_ID" ]; then
    E_PROJECT_ID="$OPT_PROJECT_ID"
    call GET "$CITT_V1/projects"
    project="$(jq -r --argjson id "$OPT_PROJECT_ID" '.projects[] | select(.project_id == $id) | .name' "$RESP")"
    [ -n "$project" ] || die 4 "project $OPT_PROJECT_ID not found, or you are not an owner"
    project_id="$OPT_PROJECT_ID"
  fi
  E_PROJECT_LABEL="$project"

  # TASK-1731: each build file is uploaded and validated before the submit; the ids go in the order of `files`.
  local ids
  ids="$(tmpfile upload_ids)"
  for n in ${files[@]+"${files[@]}"}; do
    SUBMIT_FILE="$(basename "$n")"
    SUBMIT_FILE="$(printf '%s' "$SUBMIT_FILE" | tr '\t\n' '  ')"
    E_KIND=upload
    err "$CITT_CMD: uploading $SUBMIT_FILE ($(file_bytes "$n") bytes)"
    tus_upload "$n" "$timeout"
    printf '%s\n' "$UPLOAD_ID" >>"$ids"
    SUBMIT_UPLOADS="${SUBMIT_UPLOADS}${UPLOAD_ID}$(printf '\t')${SUBMIT_FILE}
"
  done
  SUBMIT_FILE=""
  UPLOAD_ID=""
  if [ "${#files[@]}" -gt 0 ]; then
    E_KIND=project
    [ "$free" = 0 ] || E_KIND=free_submit
  fi

  local body
  body="$(tmpfile submit_body)"
  if [ -n "$csv" ]; then
    jq -nc --arg p "$project" --argjson pid "$project_id" --rawfile csv "$csv" --argjson deep "$deep" \
      --arg prompt "$prompt" --argjson fresh "$fresh" --argjson rescan "$rescan" --arg key "$key" \
      '{project: $p} + (if $pid == null then {} else {project_id: $pid} end)
       + {csv: $csv, actions: {rule_scan: {deep: $deep}, prompt: (if $prompt == "" then null else $prompt end)},
          fresh: $fresh, rescan: $rescan, idempotency_key: $key}' >"$body" || die 1 "cannot read $csv"
    n="$(file_bytes "$body")"
    [ "$n" -le "$SUBMIT_LIMIT" ] || usage_error "CSV too large ($n bytes, limit $SUBMIT_LIMIT); split the file"
  else
    jq -Rn --arg p "$project" --argjson pid "$project_id" --argjson deep "$deep" \
      --arg prompt "$prompt" --argjson fresh "$fresh" --argjson rescan "$rescan" --arg key "$key" --rawfile ids "$ids" \
      '($ids | split("\n")) as $u
       | {project: $p} + (if $pid == null then {} else {project_id: $pid} end)
       + {apps: [inputs | select(. != "") | if startswith("\u0001") then {upload_id: $u[.[1:] | tonumber]}
                 elif startswith("ios ") then {package_id: .[4:], platform: "ios"} else {package_id: .} end],
          actions: {rule_scan: {deep: $deep}, prompt: (if $prompt == "" then null else $prompt end)},
          fresh: $fresh, rescan: $rescan, idempotency_key: $key}' <"$list" >"$body"
    n="$(file_bytes "$body")"
    [ "$n" -le "$SUBMIT_LIMIT" ] || usage_error "request too large ($n bytes, limit $SUBMIT_LIMIT); split the list"
  fi

  HTTP_RETRY=yes
  call_prompt POST "$CITT_V1/submit" "$body"
  if [ "$CITT_JSON" = 1 ]; then
    cat "$RESP"
    printf '\n'
    return 0
  fi
  _submit_file_lines
  if [ "$free" = 1 ]; then
    _submit_free_text
    return 0
  fi
  jq -r '
    "Project \(.project) (id \(.project_id)), \(if .project_created then "created" else "existing" end).",
    "Rows: \(.apps | length) (\(.counts.added) added, \(.counts.existing) existing); queued \(.counts.queued), not_found \(.counts.not_found).",
    ([.jobs[] | select(.outcome == "created")] as $c
     | ([.jobs[] | select(.outcome != "created")] | length) as $e
     | ($c | reduce .[] as $j ([]; if any(.[]; .[0] == $j.kind) then map(if .[0] == $j.kind then [.[0], .[1] + 1] else . end) else . + [[$j.kind, 1]] end)) as $k
     | "Jobs: \($c | length) created\(if ($c | length) > 0 then " (" + ($k | map("\(.[0]) \(.[1])") | join(", ")) + ")" else "" end), \($e) existing.")' "$RESP" \
    || die 1 "unexpected response from the server"
  # A deep request is up to date when the decompiled code is already prepared with the current rule pack.
  local current="Up to date with the current rule pack"
  [ "$deep" = true ] && current="Decompiled code already prepared with the current rule pack"
  jq -r --arg current "$current" '[.apps[] | select(.up_to_date == true) | .package_id]
    | select(length > 0)
    | "\($current) (\(length)): " + join(", ")' "$RESP"
  # TASK-1731 Design 6: --fresh downloads from the store, and an uploaded build has no store download.
  jq -r '.apps[] | select(.reason == "uploaded_build")
    | "\(.package_id): this app is an uploaded build; submit the new file to scan a newer build"' "$RESP"
  local android
  android="$(jq -c '[.apps[] | select(.platform == "android" and .status == "not_found")]' "$RESP")"
  if [ "$(jq 'length' <<<"$android")" -gt 0 ]; then
    jq -r '"Not found, android (\(length)):"' <<<"$android"
    jq -r '(map(.package_id | length) | max) as $w
      | .[] | "  " + .package_id + ([range(0; $w - (.package_id | length) + 3)] | map(" ") | join("")) + (.reason // "-")' <<<"$android"
  fi
  jq -r '[.apps[] | select(.platform == "ios" and .status == "not_found")]
    | select(length > 0)
    | "Not found, ios (\(length)): " + (group_by(.reason) | map([(.[0].reason // "-"), length])
        | sort_by(-.[1], .[0]) | map("\(.[0]) \(.[1])") | join(", "))' "$RESP"
  # NP-1341: an iOS app submitted by App Store number whose bundle id the App Store lookup did not give stays under the number.
  jq -r '[.apps[] | select(.bundle_id_lookup != null)]
    | select(length > 0)
    | ("Queued under the App Store number, bundle id not found (\(length)):"),
      ((map(.package_id | length) | max) as $w
       | .[] | "  " + .package_id + ([range(0; $w - (.package_id | length) + 3)] | map(" ") | join(""))
         + (if .bundle_id_lookup == "app_store_not_listed" then "the App Store lists no app with this number"
            else "the App Store could not be asked; submit the app again later to list it under its bundle id" end))' "$RESP"
  printf 'Next: citt status --project %s --wait\n' "$(shq "$(jq -r .project "$RESP")")"
}
