#!/usr/bin/env bash
# lib/cmd-capture-run.sh: citt capture-options, capture-start, capture-watch and capture-stop (TASK-505).
# Starts a network capture run on a lab phone (POST /project-apps/{id}/ad-sessions), follows it
# (GET /capture-runs/{id}) and stops it (POST /capture-runs/{id}/stop). Sourced after cmd-capture.sh.
# shellcheck shell=bash disable=SC2034,SC2016,SC2153

CR_TERMINAL=" done done_with_gaps stopped failed imported "

# jq helpers: short durations (5m, 1h, 7d), counted nouns, UTC minutes.
CR_JQ="$CS_JQ_TS"'
def short: (. | floor) as $s | if $s % 86400 == 0 then "\($s / 86400 | floor)d" elif $s % 3600 == 0 then "\($s / 3600 | floor)h"
  elif $s % 60 == 0 then "\($s / 60 | floor)m" else "\($s)s" end;
def n($k; $one; $many): if $k == 1 then "1 \($one)" else "\($k) \($many)" end;
def utc: ts | floor | strftime("%Y-%m-%d %H:%M UTC");
def radio_mode($sep): if type != "object" then ""
  elif .wifi == true and .wifi_private == true and .cell == true then "\($sep)mocked Wi-Fi, private network first, and cell tower"
  elif .wifi == true and .wifi_private == true then "\($sep)mocked Wi-Fi, private network first"
  elif .wifi == true and .cell == true then "\($sep)mocked Wi-Fi and cell tower"
  elif .wifi == true then "\($sep)mocked Wi-Fi" elif .cell == true then "\($sep)mocked cell tower" else "" end;
def oneline: tostring | explode | map(if . < 32 or . == 127 then 32 else . end) | implode;
def wifi_reason_text: if type != "string" then null
  elif . == "no_point" then "the run has no --location, so no venue is looked up"
  elif . == "no_venue_within_200m" then "no public Wi-Fi venue or mapped network within 200 m of the location"
  elif . == "no_venue_within_100m" then "no open public Wi-Fi venue within 100 m of the location"
  elif . == "venue_wifi_off" then "venue Wi-Fi is turned off on our side"
  elif . == "venue_connect_off" then "connecting to venue networks is turned off on our side"
  elif . == "venue_wifi_no_seed_key" then "venue Wi-Fi is not set up on our side"
  elif . == "radio_apk_without_wifi_security" then "this phone'"'"'s radio app cannot show an open network yet"
  elif startswith("wifi_lookup_failed: ") then "the venue lookup failed (\(ltrimstr("wifi_lookup_failed: ") | oneline))"
  else oneline end;
# NP-1874: why a run with --mock-wifi-private connected no private network (persona.radio.wifi_prefer_reason, NP-1870 P7)
# $src: wifi_source; the public-network clause only when a venue network was connected (a random one is not public).
def wifi_prefer_text($src): if type != "string" then null
  elif . == "no_private_within_100m" then "no private Wi-Fi network mapped within 100 m of the location"
    + (if $src == "venue" then ", so a public network was connected" else "" end)
  elif . == "radio_apk_without_wifi_security" then "this phone'"'"'s radio app cannot show the open private network yet"
  else wifi_reason_text end;
def wifi_session: . as $r | (.wifi.connected // null) as $c
  | if ($c | type) != "object" or ($c.ssid | type) != "string" then empty else
    ([($r.wifi.neighbors // []) | if type == "array" then .[] else empty end
      | select(type == "object" and .kind == "residential" and .connected_ap != true and .bssid != $c.bssid)] | length) as $res
    | (if $res > 0 then n($res; "residential network"; "residential networks") + " nearby" else null end) as $rt
    | "Wi-Fi \($c.ssid | oneline)"
    + (if ($c.source | type) == "string" and $c.source != "" then
        ([$c.venue_name, $c.brand] | map(select(type == "string" and . != "")) | first // null) as $at
        | ([([({"osm": "OpenStreetMap", "atp": "All The Places", "wigle": "WiGLE", "linknyc": "LinkNYC", "nyc": "NYC Open Data"}[$c.source] // $c.source),
               ($c.source_id | select(type == "string" and . != ""))] | map(oneline) | join(" ")),
            ({"observed": "BSSID observed", "observed_derived": "BSSID derived from an observed BSSID", "synthesized": "BSSID synthesized"}[$c.bssid_basis | strings] // empty),
            ($c.distance_m | numbers | "\(round) m from the location")] | join(", ")) as $d
        | (if $r.wifi_source == "private" then ", private network" elif $at then " at \($at | oneline)" else "" end)
          + " (" + $d + (if $rt then "; \($rt)" else "" end) + ")"
       elif ($r.wifi_source | type) == "string" and $r.wifi_source != "venue" then
        [($r.wifi_reason | wifi_reason_text),
         ({"random_fallback": "random networks used", "random_no_venue_in_range": "random connected network, nearby networks in the scan list",
           "random_old_radio_apk": "random connected network, nearby networks in the scan list"}[$r.wifi_source] // null), $rt]
        | map(select(. != null)) | if length > 0 then " (" + join("; ") + ")" else "" end
       else "" end)
    + (if $r.wifi_prefer == "private" and $r.wifi_source != "private" and ($r.wifi_prefer_reason | type) == "string"
          and ($r.wifi_prefer_reason | wifi_prefer_text($r.wifi_source)) != ($r.wifi_reason | wifi_reason_text)
       then "; " + ($r.wifi_prefer_reason | wifi_prefer_text($r.wifi_source)) else "" end) end;
def radio_session: if type != "object" then "" else
  ([wifi_session,
    (if (.cell | type) == "object" then "cell \(.cell.operator // "-") \(.cell.mcc // "?")-\(.cell.mnc // "?") TAC \(.cell.tac // "?") CI \(.cell.ci // "?")"
     elif .cell_reason == "no_cell_within_50km" then "no cell tower within 50 km of the location"
     elif (.cell_reason | type) == "string" then "no cell: \(.cell_reason)" else empty end),
    (if .verified == false and ((.wifi | type) == "object" or (.cell | type) == "object") then "not verified on the phone" else empty end)] | join(", ")) as $t
  | if $t == "" then "" else "; " + $t end end;
def permissions_session: if type != "object" then "" else
  "; \(n((.granted // []) | length; "app permission"; "app permissions")) granted"
  + ((.not_granted // []) as $ng | if ($ng | length) > 0
     then ", \($ng | length) not granted (" + ([$ng[] | "\(.permission): \({"special_access": "special access"}[.reason] // .reason)"] | join(", ")) + ")"
     else "" end)
  + (if (.battery | type) != "object" then "" elif .battery.unrestricted == true then ", battery Unrestricted"
     else ", battery not Unrestricted" end) end;
# TASK-1596: the app preferences of a run (--set-pref): the list of the start answer or the counts {entries, files} of a run row
def prefs_run($sep): (if type == "array" and length > 0 then {entries: length, files: (map(.file) | unique | length)}
    elif type == "object" and (.entries | type) == "number" then {entries, files: (.files // 0)} else null end) as $c
  | if $c == null then "" else "\($sep)app preferences set before launch (\(n($c.entries; "key"; "keys")) in \(n($c.files; "file"; "files")))" end;
# a preference value on the line of its session: control characters as spaces, cut at 60 characters
def pref_text: if . == null then "not set" elif . == "" then "(empty)" else (oneline | if length > 60 then .[:60] + "..." else . end) end;
# persona.set_prefs of a session: the keys and files written, the read-back, and the keys whose value at the end differs
def prefs_session: if type != "object" or (.files | type) != "array" then "" else
  [.files[] | select(type == "object" and (.file | type) == "string")] as $fs
  | [$fs[] | .file as $f | (.entries // [] | if type == "array" then .[] else empty end) | select(type == "object") | . + {file: $f}] as $es
  | ($es | length) as $n
  | "; app preferences: \(n($n; "key"; "keys")) set in "
    + ([$fs[] | (.file | oneline) + (if .existed == false then " (file created)" else "" end)] | join(", "))
    + (if .verified == true then ", read back verified" else ", not verified" end)
    + (if .after_session_read == true then
         [$es[] | select(.after_session != .value)] as $ch
         | "; kept \($n - ($ch | length)) of \($n) at the end of the session"
           + (if ($ch | length) == 0 then "" else " ("
               + ([$ch[] | (if ($fs | length) > 1 then "\(.file | oneline) " else "" end)
                    + "\(.key | oneline): written \(.value | pref_text), at the end \(.after_session | pref_text)"] | join("; ")) + ")" end)
       elif .after_session_read == false then "; the values at the end of the session were not read" else "" end) end;'

# --- arguments -------------------------------------------------------------------------

# _cr_secs FLAG VALUE: <n>s, <n>m, <n>h or <n>d in seconds.
_cr_secs() {
  local n
  case "$2" in
    *[0-9]s) n="${2%s}" ;;
    *[0-9]m) n="$((${2%m} * 60))" ;;
    *[0-9]h) n="$((${2%h} * 3600))" ;;
    *[0-9]d) n="$((${2%d} * 86400))" ;;
    *) n="" ;;
  esac
  case "${2%?}" in '' | *[!0-9]*) n="" ;; esac
  [ -n "$n" ] || usage_error "$1 takes <n>m, <n>h or <n>d (or <n>s), got: $2"
  printf '%s' "$n"
}

# _cr_package APP: the package id of a package id, an iOS bundle id or a Google Play link. An App Store link or number is not the
# bundle id the project lists (NP-634). NP-1341: the rule is the service's iOS bundle id rule (NP-1122), which Android package ids
# also pass: letters, digits, `_`, `-` and `.`, starting with a letter or digit, no empty segment, at most 240 characters, not all
# digits, not `temp`; one segment (`pinterest`) is allowed.
_cr_package() {
  local a="$1" p
  case "$a" in
    *apps.apple.com* | *itunes.apple.com*) usage_error "an App Store link holds no bundle id; give the app's bundle id with --platform ios (citt apps lists it)" ;;
    http://* | https://*)
      case "$a" in *play.google.com*) ;; *) usage_error "not a Google Play link: $a" ;; esac
      p="$(printf '%s' "$a" | sed -n 's/.*[?&]id=\([^&#]*\).*/\1/p')"
      ;;
    *) p="$a" ;;
  esac
  [[ "$p" =~ ^[0-9]+$ ]] && usage_error "$p is an App Store number, not a bundle id; give the app's bundle id with --platform ios (citt apps lists it)"
  if ! [[ "$p" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*(\.[A-Za-z0-9_-]+)*$ ]] || [ "${#p}" -gt 240 ] || [ "$p" = temp ]; then
    usage_error "not a package id, bundle id or Google Play link: $a"
  fi
  printf '%s' "$p"
}

# NP-2052: the Google Play link forms that go to the service's link parser (`POST /capture-install-link/parse`) as typed: a
# `market://` or `intent://` link, and an http(s) Play link that contains `referrer` in lower case (the once-more-encoded
# `referrer%3D` too). The plugin reads nothing else from the link: the one parser is the service's. Fix round 1 (Q8): the
# match is case-sensitive, as the service's and Android's: the Play Store reads the parameter `referrer`, so a link with
# `Referrer=` has no install referrer and is the link of its package id.
_cr_parse_link() {
  case "$1" in
    market://* | intent://*) return 0 ;;
    http://*play.google.com* | https://*play.google.com*) _cr_ref_link "$1" ;;
    *) return 1 ;;
  esac
}

# _cr_ref_link APP: status 0 when APP contains `referrer` in lower case.
_cr_ref_link() {
  case "$1" in *referrer*) return 0 ;; *) return 1 ;; esac
}

CR_LINK_FORMS='https://play.google.com/store/apps/details?id=PACKAGE&referrer=REFERRER, market://details?id=PACKAGE&referrer=REFERRER or intent://play.google.com/d?id=PACKAGE&referrer=REFERRER#Intent;...;end;'

# _cr_link_resolve LINK: POSTs LINK as typed to the link parser; sets CR_LINK_PKG (the package id) and CR_LINK_REF (the decoded
# referrer, empty for a link without one). A link the service refuses (422) exits 7 with the service's sentence.
_cr_link_resolve() {
  local body msg
  body="$(tmpfile link.json)"
  jq -nc --arg l "$1" '{link: $l}' >"$body"
  http POST "$CITT_V1/capture-install-link/parse" "$body"
  case "$CODE:$(body_field '.error')" in
    422:install_*)
      msg="$(plain_message "$(body_field '.message')")"
      fail_out 7 "${msg:-the service could not read this Google Play link; give the link as $CR_LINK_FORMS, in quotes, or give the package id to start a run without a referrer}"
      ;;
    404:* | 405:*)
      fail_out 7 "this service does not take a Google Play link with a referrer; give the package id to start a run without a referrer"
      ;;
  esac
  ok || fail_http
  CR_LINK_PKG="$(jq -r '.package_id // empty' "$RESP" 2>/dev/null)"
  CR_LINK_REF="$(jq -r '.referrer // empty' "$RESP" 2>/dev/null)"
  [ -n "$CR_LINK_PKG" ] || die 1 "unexpected response from the server"
}

# _cr_project_flag VALUE: --project takes a name or, when numeric, a project id.
_cr_project_fix() {
  if [ -n "$OPT_PROJECT" ] && [ -z "$OPT_PROJECT_ID" ] && is_uint "$OPT_PROJECT"; then
    OPT_PROJECT_ID="$OPT_PROJECT"
    OPT_PROJECT=""
  fi
  check_project_flags
}

# _cr_platform VALUE: checks --platform (android or ios, or empty).
_cr_platform() {
  case "$1" in '' | android | ios) ;; *) usage_error "--platform is android or ios, got: $1" ;; esac
}

# _cr_app PACKAGE [PLATFORM]: resolves the project and sets CR_PAPP, the project app id of PACKAGE. NP-634: PLATFORM empty takes
# the Android app of PACKAGE, else its iOS app (an id the project holds for both platforms is the Android app, as before NP-634);
# --platform ios or android takes that platform's app only.
_cr_app() {
  E_KIND=project
  resolve_project
  call GET "$CITT_V1/projects/$PROJECT_ID/apps$(query q "$1")"
  CR_PAPP="$(jq -r --arg p "$1" --arg pl "${2:-}" '[.apps[] | select(.package_id == $p and ($pl == "" or .platform == $pl))]
      | (map(select(.platform == "android")) + map(select(.platform != "android"))) | first | .project_app_id // empty' "$RESP" 2>/dev/null)" \
    || die 1 "unexpected response from the server"
  [ -n "$CR_PAPP" ] || die 4 "$1${2:+ ($2)} is not in project \"${PROJECT_NAME:-$PROJECT_ID}\"; add it: citt submit$(project_arg) $1"
  E_KIND=app
  E_PACKAGE="$1"
}

# _cr_not_allowed PACKAGE: the refusal of an app the options do not allow, naming a platform that has no lab device (NP-634),
# with the reason the options state (NP-951 `not_allowed_reason`: closed_platform, all_reserved, none_registered).
_cr_not_allowed() {
  local name reason
  name="$(jq -r '{"android": "Android", "ios": "iOS"}[.platform // ""] // empty' "$CR_OPTS")"
  reason="$(jq -r '.not_allowed_reason // empty' "$CR_OPTS")"
  if [ -n "$name" ]; then
    case "$reason" in
      all_reserved) die 7 "every lab device for $name apps is reserved for other accounts; contact support to have one opened to your account" ;;
      closed_platform) die 7 "$1 is an $name app and network captures on $name devices are not open yet; contact support for access" ;;
    esac
    die 7 "$1 is an $name app and no lab device for $name apps is registered yet"
  fi
  die 7 "$1 is not among the packages allowed for capture runs"
}

# _cr_web_url URL: status 0 for an https URL with a DNS host (no IP address), no user name or password, port 443 only, at most
# 2,048 characters and no whitespace (NP-1547; the service's `web_url` rule); 1 otherwise.
_cr_web_url() {
  local u="$1" rest host
  [ "${#u}" -le 2048 ] || return 1
  [[ "$u" =~ ^https://[^[:space:]]+$ ]] || return 1
  rest="${u#https://}"
  host="${rest%%[/?#]*}"
  case "$host" in *@*) return 1 ;; esac
  case "$host" in *:443) host="${host%:443}" ;; *:*) return 1 ;; esac
  host="${host%.}"
  [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] || return 1
  [[ "$host" =~ ^[0-9.]+$ ]] && return 1
  return 0
}

# _cr_options: GET the start options of CR_PAPP (NP-1547: of the project's web sessions with CR_WEB) into CR_OPTS.
_cr_options() {
  if [ -n "${CR_WEB:-}" ]; then
    call GET "$CITT_V1/projects/$PROJECT_ID/web-sessions/options"
  else
    call GET "$CITT_V1/project-apps/$CR_PAPP/ad-sessions/options"
  fi
  CR_OPTS="$(tmpfile options.json)"
  cp "$RESP" "$CR_OPTS"
  jq -e 'type == "object"' "$CR_OPTS" >/dev/null 2>&1 || die 1 "unexpected response from the server"
}

# _cr_run_id RUN: the experiment id of a run id or key.
_cr_run_id() {
  if is_uint "$1"; then
    printf '%s' "$1"
    return 0
  fi
  CS_RUNS="$1"
  CS_PIDS=""
  _cs_resolve_runs
  printf '%s' "$CS_RIDS"
}

# _cr_get_run ID: GET /capture-runs/ID into RESP; 404 is "no capture run".
_cr_get_run() {
  http GET "$CITT_V1/capture-runs/$1"
  case "$CODE" in
    2??) ;;
    404) [ -z "$(body_field '.error')" ] && fail_http; die 4 "no capture run $1 in your projects (see: citt captures)" ;;
    *) fail_http ;;
  esac
}

# --- capture-options -------------------------------------------------------------------

cmd_capture_options() {
  local app="" dur="" dur_s="" pkg platform=""
  CITT_CMD="citt capture-options"
  while [ $# -gt 0 ]; do
    take_project_flag "$@"
    local used=$?
    if [ "$used" -gt 0 ]; then
      shift "$used"
      continue
    fi
    case "$1" in
      --duration)
        need_value "$1" $#
        dur="$2"
        shift
        ;;
      --platform)
        need_value "$1" $#
        platform="$2"
        shift
        ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_capture_options
        exit 0
        ;;
      -*) usage_error "unknown option $1" ;;
      *)
        [ -z "$app" ] || usage_error "one app at a time; got $app and $1"
        app="$1"
        ;;
    esac
    shift
  done
  [ -n "$app" ] || usage_error "give the app: a package id or a Google Play link"
  if ! _cr_parse_link "$app"; then
    pkg="$(_cr_package "$app")" || exit $?
  fi
  _cr_platform "$platform"
  _cr_project_fix
  [ -z "$dur" ] || dur_s="$(_cr_secs --duration "$dur")" || exit $?
  need_auth
  if _cr_parse_link "$app"; then
    _cr_link_resolve "$app" # NP-2052: the service reads the package id from the link
    pkg="$CR_LINK_PKG"
  fi
  _cr_app "$pkg" "$platform"
  _cr_options
  if [ "$CITT_JSON" = 1 ]; then
    cat "$CR_OPTS"
    printf '\n'
    return 0
  fi
  jq -r --arg proj "${PROJECT_NAME:-$PROJECT_ID}" --argjson papp "$CR_PAPP" "$CR_JQ"'
    "App: \(.package_id) in project \"\($proj)\" (project app \($papp)): "
      + (if .package_allowed then "capture allowed" else "capture not allowed for this package" end),
    "Launcher: " + (if .launcher_online then "online" elif .launcher_seen_at then "offline since \(.launcher_seen_at | utc); a run queues until it is back"
      else "never seen; a run queues until it reports" end)' "$CR_OPTS"
  printf '\n'
  if [ "$(jq '.devices | length' "$CR_OPTS")" = 0 ]; then
    printf 'Phones: none registered\n'
  else
    # NP-1335: the active runs as running and queued when the API states both
    # NP-1785: the radio mock of each phone (`device_radio`) as a column when the API states it (an API before NP-1785 states none)
    # TASK-2095: whether each phone runs the app's native code (`runs_app`) as a column when the API states it
    jq -c '(any(.devices[]; has("device_radio"))) as $radio | (any(.devices[]; has("runs_app"))) as $fit
      | [["Phone", "Device", "Status", "Active runs"] + (if $radio then ["Radio mock"] else [] end) + (if $fit then ["Runs app"] else [] end)]
      + [.devices[] | [.device_name, .device_id, .status,
      (if (.active_runs // 0) > 0 and (.running_runs | type) == "number" and (.queued_runs | type) == "number"
       then "\(.active_runs) (\(.running_runs) running, \(.queued_runs) queued)" else (.active_runs // 0) end)]
        + (if $radio then [.device_radio | if type != "object" then "not reported"
             elif .wifi == true and .cell == true then "Wi-Fi, cell" elif .wifi == true then "Wi-Fi"
             elif .cell == true then "cell" else "none" end] else [] end)
        + (if $fit then [.runs_app | if . == true then "yes" elif . == false then "no" else "unknown" end] else [] end)]' "$CR_OPTS" | table
    # TASK-2095: which phones run the app's native code, and what happens to a run booked on another phone
    jq -r 'select((.phones_note | type) == "string" and .phones_note != "") | "Phones that run the app: \(.phones_note)"' "$CR_OPTS"
    jq -r '.devices[] | select(.unavailable) | "\(.device_name): \(.unavailable)"' "$CR_OPTS"
    jq -r 'select(any(.devices[]; has("device_radio")))
      | [.devices[] | select(.device_radio.wifi == true or .device_radio.cell == true) | .device_name] as $with
      | [.devices[] | select(.device_radio == null) | .device_name] as $unreported
      | if ($with | length) > 0 then "Radio mock: --mock-wifi and --mock-cell run on \($with | join(", ")); a phone with none refuses a run with either flag"
        elif ($unreported | length) > 0 then "Radio mock: not reported yet by \($unreported | join(", ")); a run with --mock-wifi or --mock-cell can be booked on them and waits until the phone states it"
        else "Radio mock: no phone runs --mock-wifi or --mock-cell now" end' "$CR_OPTS"
  fi
  # NP-634: the stated limits of the app's platform, then each device's (an Android app and an older API state none)
  jq -r '(.limits // [])[] | "Limit: \(.text)"' "$CR_OPTS"
  jq -r '.devices[] | .device_name as $n | (.limits // [])[] | "Limit on \($n): \(.text)"' "$CR_OPTS"
  printf '\n'
  jq -r --arg dur "$dur" --arg ds "${dur_s:-0}" --arg note "$CITT_TRACKING_NOTE" "$CR_JQ"'
    "Exit states (servers): " + ([.states[] | "\(.code) \(.servers // "-")"] | join(", ") | if . == "" then "none reported" else . end),
    # NP-2078: where ipinfo.io places the servers of a state, in the sentence of the service (states[].region_note)
    (.states[] | select((.region_note | type) == "string" and .region_note != "") | "Exit state \(.code): \(.region_note | oneline)"),
    (if ((.countries // []) | length) > 0 then
       (.regions // ([.countries[].region] | unique)) as $regions
       | ($regions[] as $g | [.countries[] | select(.region == $g)
           | "\(.code) \(.servers // "?")" + (if .code == "US" then " (by state, --state)" else "" end)
             + (if .available == false then " (unavailable)" else "" end)]
         | select(length > 0) | "Exit countries (servers), \($g): " + join(", ")),
         (if any(.countries[]; .servers == null) then
            "? is a country no phone worker has reported a server count for yet; --country CC takes any code listed" else empty end),
         (.countries[] | select(.available == false and .unavailable_reason) | "Unavailable: \(.unavailable_reason)"),
         (.countries[] | select(.available != false and .window_reason) | "Exit country \(.code) may fail its first session: \(.window_reason)"),
         (.countries[] | select(.available != false and .slow_reason) | "Exit country \(.code) is slow: \(.slow_reason)")
     else empty end),
    (if ((.device_locales // []) | length) > 0 then
       "Device languages (--language, default the exit'"'"'s language): " + ([.device_locales[].tag] | join(", ")) else empty end),
    (if .device_location then .device_location as $l
       | "Location (--location LAT,LNG, default none): decimal degrees, latitude \($l.lat_min) to \($l.lat_max), longitude \($l.lng_min) to \($l.lng_max), at most \($l.max_decimals) decimals, such as \($l.example.lat),\($l.example.lng)" else empty end),
    (if .grant_permissions == true then "App permissions (--grant-permissions): available; before the app starts in each session, Phone, Notifications and Physical activity (with --mock-wifi also Nearby devices) are granted when the app declares them, and its battery use is set to Unrestricted"
     elif .grant_permissions == false then "App permissions (--grant-permissions): not available for this app; it runs on Android lab phones, for an app'"'"'s run" else empty end),
    (if .install_referrer == true then "Install referrer (APP as a Google Play link with a referrer parameter): available; each session uninstalls the app, installs it from its Play Store listing with that referrer and starts it; the scanned build is not installed"
     elif .install_referrer == false then "Install referrer (APP as a Google Play link with a referrer parameter): not available for this app; it runs on Android lab phones, for an app'"'"'s run" else empty end),
    (if .set_prefs == true then "App preferences (--set-pref): available; before the app starts in each session, the values you name are written into the app'"'"'s SharedPreferences files (--set-pref FILE.xml:KEY=TYPE:VALUE, repeatable, at most 20 keys in 5 files; TYPE is bool, int, long, float or string)"
     elif .set_prefs == false then "App preferences (--set-pref): not available for this app; it runs on Android lab phones, for an app'"'"'s run" else empty end),
    "Proxy exit: " + (if .proxy_exit == true then "available" else "not available" end),
    "Session lengths (--split): " + (.split_options_s | map(short) | join(", ")) + "; default \(.default_split_s | short)",
    "Duration (--duration): \(.min_duration_s | short) to \(.max_duration_s | short)",
    "Profile: age \(.default_profile.persona_age // "-"), tracking \(.default_profile.tracking // "-") (--age \(.min_persona_age) to \(.max_persona_age), --tracking allow|refuse)"
      + (if .default_exit_state then "; last exit state \(.default_exit_state)" else "" end)
      + (if .default_exit_country then "; last exit country \(.default_exit_country)" else "" end),
    $note,
    (if .bytes_per_hour == null then "Measured size: none yet; no session of this package has been ingested"
     else "Measured size: BPH:\(.bytes_per_hour) per captured hour over \(n(.measured_sessions // 0; "session"; "sessions"))"
       + (if $dur != "" then "; \($dur) is about EST:\(.bytes_per_hour * ($ds | tonumber) / 3600 | floor)" else "" end) end)' "$CR_OPTS" \
    | while IFS= read -r line; do
      case "$line" in
        "Measured size: BPH:"*)
          local bph est rest
          rest="${line#Measured size: BPH:}"
          bph="${rest%% *}"
          rest="${rest#* }"
          line="Measured size: $(_cs_bytes "$bph") $rest"
          case "$line" in *EST:*)
            est="${line##*EST:}"
            line="${line%EST:*}$(_cs_bytes "$est")"
            ;;
          esac
          ;;
      esac
      printf '%s\n' "$line"
    done
}

# --- capture-start ---------------------------------------------------------------------

# _cr_pick PHONE_ARG: sets CR_DEV and CR_DEV_NAME from CR_OPTS.
_cr_pick() {
  local sel
  if [ -n "$1" ]; then
    sel="$(jq -c --arg p "$1" '.devices as $d
      | ([$d[] | select(($p | test("^[0-9]+$")) and .device_id == ($p | tonumber))]
         + [$d[] | select(.device_name == $p)]
         + [$d[] | select((.device_name // "" | ascii_downcase) == ($p | ascii_downcase))]) | first // empty' "$CR_OPTS")"
    [ -n "$sel" ] || die 4 "no phone \"$1\"; phones: $(jq -r '[.devices[] | "\(.device_name) (device \(.device_id))"] | join(", ") | if . == "" then "none registered" else . end' "$CR_OPTS")"
    # NP-890: a phone whose worker refused its model settings is `unavailable` with one sentence; the run queues until it is fixed.
    # NP-1335: the sentence of a phone off adb (`unavailable_kind` `adb_offline`) states when booked runs start and is printed as it is.
    # NP-1493: so does the sentence of every other kind; the "until it is fixed" clause follows the model sentence only (`model_config`,
    # or an API before NP-1335 fix round 1 that states no kind), with the sentence's full stop left out before the clause.
    # NP-1530: a model sentence that states when booked runs start (kind `model_config` from NP-1530 on) is printed as it is.
    if [ -n "$(jq -r '.unavailable // empty' <<<"$sel")" ]; then
      err "$CITT_CMD: $(jq -r '.device_name' <<<"$sel"): $(jq -r 'if .unavailable_kind == null or (.unavailable_kind == "model_config" and (.unavailable | test("\\bstart\\b") | not)) then (.unavailable | rtrimstr(".")) + "; the run queues until it is fixed" else .unavailable end' <<<"$sel")"
      # NP-1493 fix round 2: the sentence (also shown on the web) names no command; the plugin names its own
      case "$(jq -r '.unavailable' <<<"$sel")" in
        *"another phone"*) err "$CITT_CMD: list the other phones with: citt capture-options $pkg$(project_arg)" ;;
      esac
    else case "$(jq -r '.status' <<<"$sel")" in
      busy) err "$CITT_CMD: $(jq -r '.device_name' <<<"$sel") is busy ($(jq -r 'if (.running_runs | type) == "number" and (.queued_runs | type) == "number"
          then "\(.running_runs) running, \(.queued_runs) queued" else "\(.active_runs // 0) active runs" end' <<<"$sel")); the run queues behind them" ;;
      offline) err "$CITT_CMD: $(jq -r '.device_name' <<<"$sel") is offline; the run queues until it reports" ;;
    esac; fi
    # TASK-2095: a phone that does not run the app's native code (`runs_app` false); the service moves the run before it starts
    if [ "$(jq -r '.runs_app' <<<"$sel")" = false ]; then
      err "$CITT_CMD: $(jq -r '.device_name' <<<"$sel") does not run this app's native code; the run moves before it starts to a phone that runs it, or is refused when none of them is online"
    fi
  else
    sel="$(jq -c '[.devices[] | select(.status == "free")] | first // empty' "$CR_OPTS")"
    if [ -z "$sel" ]; then
      [ "$(jq '.devices | length' "$CR_OPTS")" != 0 ] || die 5 "no lab phone is registered"
      # NP-1493 fix round 2: what follows a sentence of a phone (a full stop at its end) is its own sentence
      die 5 "no free phone: $(jq -r "$CR_JQ"'
        [.devices[] | (if (.active_runs // 0) == 0 then ""
             elif (.running_runs | type) == "number" and (.queued_runs | type) == "number"
             then "\(.running_runs) running, \(.queued_runs) queued"
             else n(.active_runs; "active run"; "active runs") end) as $runs
          | "\(.device_name) (device \(.device_id)) \(.status)" + (if .unavailable then ": " + .unavailable else "" end)
          | then_say(", "; $runs)]
        | reduce .[1:][] as $p (.[0] // ""; then_say("; "; $p))
        | then_say("; "; "give one with --phone NAME|ID to queue the run on it")' "$CR_OPTS")"
    fi
  fi
  CR_DEV="$(jq -r '.device_id' <<<"$sel")"
  CR_DEV_NAME="$(jq -r '.device_name' <<<"$sel")"
}

# _cr_split DURATION_S: the default session length for a duration from CR_OPTS.
_cr_split() {
  jq -r --argjson d "$1" '(.split_options_s // []) as $o
    | if (.default_split_s // 0) > 0 and .default_split_s <= $d then .default_split_s
      elif ([$o[] | select(. <= $d)] | length) > 0 then [$o[] | select(. <= $d)] | max
      elif ($o | length) > 0 then $o | min
      else $d end' "$CR_OPTS"
}

_cr_nonce() { od -An -N16 -tx1 /dev/urandom | tr -d ' \n'; }

# _cr_host_ok HOST: a lowercased ASCII DNS name (labels of 1 to 63 letters, digits and "-", none starting or ending with "-"; at most
# 253 characters) or a dotted IPv4 address (four numeric labels, each 0 to 255 without a leading zero; four all-numeric labels are
# always read as IPv4). No wildcard, port, scheme, path, space, control character, non-ASCII character or IPv6 address. The same
# grammar as the API and netproof/pins.py.
_cr_host_ok() {
  local LC_ALL=C host="$1" label oct
  local -a parts
  [[ "$host" =~ ^[a-z0-9.-]+$ ]] || return 1
  if [[ "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
    IFS=. read -r -a parts <<<"$host"
    for oct in ${parts[@]+"${parts[@]}"}; do
      [ "${#oct}" -le 3 ] && [ "$((10#$oct))" -le 255 ] || return 1
      [ "$oct" = 0 ] || [[ "$oct" != 0* ]] || return 1
    done
    return 0
  fi
  [ "${#host}" -le 253 ] || return 1
  [[ "$host" != *. && "$host" != .* && "$host" != *..* ]] || return 1
  IFS=. read -r -a parts <<<"$host"
  for label in ${parts[@]+"${parts[@]}"}; do
    [[ "$label" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || return 1
  done
}

# _cr_passthrough LIST: validates the comma-separated LIST of one --passthrough flag (spaces around the commas are trimmed) and
# appends the lowercased hosts, once each, to CR_PT (a newline-separated list); CR_PT_N counts the raw entries of all flags. A bad
# entry or more than 20 raw entries exits 2 before any request.
_cr_passthrough() {
  local rest="$1," item host
  while [ -n "$rest" ]; do
    item="${rest%%,*}"
    rest="${rest#*,}"
    CR_PT_N=$((CR_PT_N + 1))
    host="${item#"${item%%[! ]*}"}"
    host="${host%"${host##*[! ]}"}"
    host="$(LC_ALL=C printf '%s' "$host" | LC_ALL=C tr '[:upper:]' '[:lower:]'; printf x)"
    host="${host%x}"
    _cr_host_ok "$host" \
      || usage_error "--passthrough entry '$item' is not a host name or IPv4 address; give a DNS name such as api.example.com or an address such as 1.2.3.4, with no wildcard, port, scheme, path or space"
    case "
$CR_PT
" in *"
$host
"*) ;; *) CR_PT="${CR_PT:+$CR_PT
}$host" ;; esac
  done
  [ "$CR_PT_N" -le 20 ] || usage_error "--passthrough takes at most 20 hosts; got $CR_PT_N"
}

# NP-874: the --proxy-file parser, a jq program over the file as one raw string. It prints {"entries": [NP-873 C1 objects]} or
# {"error": "<message>"}; a message names the line number and what is wrong, never the line, the user or the password. The
# entries go from the file to a file: no user, password or host is on a command line or in a shell variable.
# Line forms: http://user:pass@host:port, socks5://user:pass@host:port (user and password percent-decoded; an IPv6 host in
# brackets), host:port:user:pass (http; split at the first three colons). Blank lines and lines starting with # are skipped.
# The address classes are NP-873 C2, the table the API (citt-api) and the runner (netproof/e2e/residential.py) also apply.
CR_PROXY_FORMS="not an entry; give http://user:pass@host:port, socks5://user:pass@host:port or host:port:user:pass"
CR_PROXY_JQ='
def trim: sub("^[ \t\r]+"; "") | sub("[ \t\r]+$"; "");
def hexnum: ascii_downcase | explode | reduce .[] as $c (0; . * 16 + (if $c >= 97 then $c - 87 else $c - 48 end));
def utf8dec:
  reduce .[] as $c ({o: [], n: 0, cp: 0, bad: false};
    if .bad then .
    elif .n == 0 then
      if $c < 128 then .o += [$c]
      elif $c >= 194 and $c < 224 then .n = 1 | .cp = $c - 192
      elif $c >= 224 and $c < 240 then .n = 2 | .cp = $c - 224
      elif $c >= 240 and $c < 245 then .n = 3 | .cp = $c - 240
      else .bad = true end
    elif $c >= 128 and $c < 192 then .cp = .cp * 64 + $c - 128 | .n -= 1 | (if .n == 0 then .o += [.cp] else . end)
    else .bad = true end)
  | if .bad or .n != 0 or any(.o[]; . >= 55296 and . < 57344) then error("pct") else .o | implode end;
def pctdec:
  if test("%(?![0-9A-Fa-f]{2})") then error("pct")
  else [scan("(?:%[0-9A-Fa-f]{2})+|[^%]+")] | map(if startswith("%") then [scan("%([0-9A-Fa-f]{2})") | .[0] | hexnum] | utf8dec else . end) | join("")
  end;
def v4nums:
  if test("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$") then split(".")
    | if all(.[]; (tonumber <= 255) and (. == "0" or (startswith("0") | not))) then map(tonumber) else null end
  else null end;
def v6groups:
  (if test("\\.") then
     ((capture("^(?<h>.*:)(?<v>[^:]+)$") // null) as $m
      | if $m == null then null
        else ($m.v | v4nums) as $q | if $q == null then null else {h: $m.h, t: [$q[0] * 256 + $q[1], $q[2] * 256 + $q[3]]} end end)
   else {h: ., t: []} end) as $p
  | if $p == null or ($p.h | test("^[0-9A-Fa-f:]+$") | not) then null
    else ($p.h | if ($p.t | length) > 0 and (endswith("::") | not) then .[:-1] else . end) as $h
      | [$h | splits("::")] as $halves
      | if ($halves | length) > 2 then null
        else ($halves | map(if . == "" then [] else split(":") end)) as $hs
          | if any($hs[][]; test("^[0-9A-Fa-f]{1,4}$") | not) then null
            else ($hs | map(map(hexnum))) as $g
              | (($g | map(length) | add) + ($p.t | length)) as $n
              | if ($halves | length) == 2 then (if $n > 7 then null else $g[0] + [range(8 - $n) | 0] + $g[1] + $p.t end)
                elif $n != 8 then null
                else $g[0] + $p.t end
            end
        end
    end;
def v4class:
  .[0] as $a | .[1] as $b | .[2] as $c
  | if $a == 0 then "unspecified"
    elif $a == 127 then "loopback"
    elif $a == 10 or ($a == 172 and $b >= 16 and $b <= 31) or ($a == 192 and $b == 168) then "private"
    elif $a == 100 and $b >= 64 and $b <= 127 then "cgnat"
    elif $a == 169 and $b == 254 then "link-local"
    elif $a >= 224 and $a <= 239 then "multicast"
    elif ($a == 192 and $b == 0 and $c == 2) or ($a == 198 and $b == 51 and $c == 100) or ($a == 203 and $b == 0 and $c == 113) then "documentation"
    elif ($a == 192 and $b == 0 and $c == 0) or ($a == 198 and ($b == 18 or $b == 19)) or $a >= 240 then "reserved"
    else null end;
def v6class:
  .[0] as $a | .[1] as $b
  | if all(.[]; . == 0) then "unspecified"
    elif all(.[0:7][]; . == 0) and .[7] == 1 then "loopback"
    elif $a >= 64512 and $a <= 65023 then "private"
    elif $a >= 65152 and $a <= 65215 then "link-local"
    elif $a >= 65280 then "multicast"
    elif ($a == 8193 and $b == 3512) or ($a == 16383 and $b < 4096) then "documentation"
    elif $a < 8192 or $a >= 16384 or ($a == 8193 and $b < 512) or $a == 8194 then "reserved"
    else null end;
def badhost: "the host is not a DNS name, an IPv4 address or an IPv6 address";
def hostcheck($v6):
  if $v6 then (v6groups as $g | if $g == null then badhost else ($g | v6class) end)
  elif test("^[0-9]+(\\.[0-9]+){3}$") then (v4nums as $q | if $q == null then badhost else ($q | v4class) end)
  elif (utf8bytelength <= 253) and test("^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$") then null
  else badhost end
  | if . == null or . == badhost then .
    else "the host is \(if . == "unspecified" then "an" else "a" end) \(.) address; a proxy needs a public address" end;
def ctl: any(explode[]; . < 32 or (. >= 127 and . < 160));
def entry($s; $h; $v6; $p; $u; $pw):
  if $h == "" then {err: "empty host"}
  elif ($p | test("^[0-9]{1,5}$") | not) or ($p | tonumber) < 1 or ($p | tonumber) > 65535 then {err: "port must be 1 to 65535"}
  elif ($h | hostcheck($v6)) != null then {err: ($h | hostcheck($v6))}
  elif $u == "" then {err: "empty user"}
  elif $pw == "" then {err: "empty password"}
  elif ($u | ctl) or ($pw | ctl) then {err: "control character in the user or password"}
  elif ($u | utf8bytelength) > 256 then {err: "user over 256 bytes"}
  elif ($pw | utf8bytelength) > 256 then {err: "password over 256 bytes"}
  else {e: {scheme: $s, host: $h, port: ($p | tonumber), username: $u, password: $pw}} end;
def parse_line:
  if test("^[A-Za-z][A-Za-z0-9+.-]*://") then
    capture("^(?<s>[^:]*)://(?<r>.*)$") as $m
    | ($m.s | ascii_downcase) as $s
    | if $s != "http" and $s != "socks5" then {err: "scheme must be http or socks5"}
      else ($m.r | sub("/$"; "")) as $r
        | (if ($r | test("@")) then ($r | capture("^(?<ui>.*)@(?<hp>[^@]*)$")) else {ui: "", hp: $r} end) as $a
        | (($a.hp | capture("^\\[(?<h>[^\\]]*)\\]:(?<p>[^:/?#]*)$") | . + {v6: true})
           // ($a.hp | capture("^(?<h>[^:/?#\\[\\]]*):(?<p>[^:/?#]*)$") | . + {v6: false})
           // null) as $hp
        | if $hp == null then {err: $forms}
          else ($a.ui | if test(":") then capture("^(?<u>[^:]*):(?<pw>.*)$") else {u: ., pw: ""} end) as $ui
            | ((try {u: ($ui.u | pctdec), pw: ($ui.pw | pctdec)} catch null)) as $d
            | if $d == null then {err: "bad percent-encoding in the user or password"}
              else entry($s; $hp.h; $hp.v6; $hp.p; $d.u; $d.pw) end
          end
      end
  elif test("^[^:]*:[^:]*:[^:]*:") then
    capture("^(?<h>[^:]*):(?<p>[^:]*):(?<u>[^:]*):(?<pw>.*)$") as $m
    | entry("http"; $m.h; false; $m.p; $m.u; $m.pw)
  else {err: $forms} end;
split("\n") | to_entries
| map({line: (.key + 1), text: (.value | trim)} | select(.text != "" and (.text | startswith("#") | not)))
| map(.line as $n | ((.text | try parse_line catch {err: $forms}) + {line: $n}))
| (map(select(has("err"))) | first) as $bad
| if $bad != null then {error: "--proxy-file line \($bad.line): \($bad.err)"}
  elif length == 0 then {error: "--proxy-file holds no entries"}
  elif length > 100 then {error: "--proxy-file holds \(length) entries; at most 100"}
  else {entries: map(.e + {line})} end'

# _cr_proxy_file PATH|-: reads the proxy file once into a 0600 tmpfile (stdin for -), parses it with xtrace off and sets
# CR_PX_ENTRIES (a tmpfile holding the C1 array), CR_PX_N (the entry count), CR_PX_NAME (the base name, stdin for -) and CR_PX_SHA
# (the SHA-256 of the content as read). A bad file exits 2 before any request.
_cr_proxy_file() {
  { _cr_x="$-"; set +x; } 2>/dev/null
  local src res msg
  src="$(tmpfile proxy-src.txt)"
  if [ "$1" = - ]; then
    CR_PX_NAME=stdin
    cat >"$src" 2>/dev/null || usage_error "--proxy-file: cannot read stdin"
  else
    CR_PX_NAME="${1##*/}"
    { [ -r "$1" ] && [ ! -d "$1" ] && cat -- "$1" >"$src" 2>/dev/null; } || usage_error "--proxy-file: cannot read $1"
    case "$CR_PX_NAME" in '' | *[[:cntrl:]]*) usage_error "--proxy-file: the file name must be 1 to 255 bytes without control characters" ;; esac
    [ "$(printf '%s' "$CR_PX_NAME" | LC_ALL=C wc -c | tr -d ' ')" -le 255 ] \
      || usage_error "--proxy-file: the file name must be 1 to 255 bytes without control characters"
  fi
  res="$(tmpfile proxy-parse.json)"
  jq -R -s -c --arg forms "$CR_PROXY_FORMS" "$CR_PROXY_JQ" "$src" >"$res" 2>/dev/null || die 1 "--proxy-file could not be parsed"
  msg="$(jq -r '.error // empty' "$res")"
  [ -z "$msg" ] || usage_error "$msg"
  CR_PX_ENTRIES="$(tmpfile proxy-entries.json)"
  jq -c '.entries' "$res" >"$CR_PX_ENTRIES"
  CR_PX_N="$(jq 'length' "$CR_PX_ENTRIES")"
  CR_PX_SHA="$(sha256_of "$src")"
  rm -f "$res"
  case "$_cr_x" in *x*) set -x ;; esac
}

# _cr_location VALUE: {"lat": N, "lng": N} of LAT,LNG in decimal degrees (an optional minus, at most 6 decimals, latitude -90 to 90,
# longitude -180 to 180); status 1 for any other value (NP-981).
_cr_location() {
  [[ "$1" =~ ^(-?[0-9]{1,3}(\.[0-9]{1,6})?),(-?[0-9]{1,3}(\.[0-9]{1,6})?)$ ]] || return 1
  jq -nce --arg a "${BASH_REMATCH[1]}" --arg b "${BASH_REMATCH[3]}" \
    '($a | tonumber) as $lat | ($b | tonumber) as $lng
     | if $lat >= -90 and $lat <= 90 and $lng >= -180 and $lng <= 180 then {lat: $lat, lng: $lng} else false end'
}

cmd_capture_start() {
  local app="" pkg dur="" dur_s split="" split_s="" state="" country="" exit_key phone="" age="" tracking="" wait=0 timeout=540
  local proxy_file="" platform=""
  local nav="" help_wait="" nav_mode="" wait_s="" fallback="" pt_json="[]" reset_gaid="" language="" location="" loc_json="" loc_always=""
  local goal="" conclusion="" prompts_file="" bmi_json="[]" prompts_json="{}" allow_signup="" no_play_fallback="" web_url=""
  local mock_wifi="" mock_wifi_private="" mock_cell="" radio_mode="" grant="" link="" install_link=""
  local cred_json="[]" cred_instr=""
  CR_CRED="[]"
  CR_PT="" CR_PT_N=0 CR_WEB="" CR_LINK_PKG="" CR_LINK_REF="" CR_SP="[]" CR_SP_N=0
  CR_PX_ENTRIES="" CR_PX_NAME="" CR_PX_SHA="" CR_PX_N=0
  CITT_CMD="citt capture-start"
  CR_OPTS=""
  while [ $# -gt 0 ]; do
    take_project_flag "$@"
    local used=$?
    if [ "$used" -gt 0 ]; then
      shift "$used"
      continue
    fi
    case "$1" in
      --duration | --split | --state | --country | --phone | --age | --tracking | --timeout | --navigator | --help-wait | --passthrough \
        | --goal | --bring-me-in | --conclusion | --prompts-file | --language | --location | --proxy-file | --platform | --web-url | --set-pref \
        | --credential | --credential-instruction)
        need_value "$1" $#
        case "$1" in
          # TASK-2054: the names of saved credentials (citt credentials) the session may type, in the order given, each once
          --credential)
            [ -n "$2" ] || usage_error "--credential takes the name of a saved credential; list yours with: citt credentials list"
            cred_json="$(jq -c --arg n "$2" 'if index($n) == null then . + [$n] else . end' <<<"$cred_json")"
            ;;
          --credential-instruction) cred_instr="$2" ;;
          --set-pref) _cr_set_pref "$2" ;;
          --web-url) web_url="$2" ;;
          --platform) platform="$2" ;;
          --language) language="$2" ;;
          --location) location="$2" ;;
          --proxy-file) proxy_file="$2" ;;
          --goal) goal="$2" ;;
          --bring-me-in) bmi_json="$(jq -c --arg b "$2" '. + [$b]' <<<"$bmi_json")" ;;
          --conclusion) conclusion="$2" ;;
          --prompts-file) prompts_file="$2" ;;
          --passthrough) _cr_passthrough "$2" ;;
          --navigator) nav="$2" ;;
          --help-wait) help_wait="$2" ;;
          --duration) dur="$2" ;;
          --country) country="$2" ;;
          --split) split="$2" ;;
          --state) state="$2" ;;
          --phone) phone="$2" ;;
          --age) age="$2" ;;
          --tracking) tracking="$2" ;;
          --timeout) timeout="$2" ;;
        esac
        shift
        ;;
      --wait) wait=1 ;;
      --state-fallback) fallback=any_state ;;
      --reset-gaid) reset_gaid=true ;;
      --allow-signup) allow_signup=true ;;
      --no-play-fallback) no_play_fallback=true ;;
      --location-always) loc_always=true ;;
      --mock-wifi) mock_wifi=true ;;
      --mock-wifi-private) mock_wifi=true mock_wifi_private=true ;;
      --mock-cell) mock_cell=true ;;
      --grant-permissions) grant=true ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_capture_start
        exit 0
        ;;
      -*) usage_error "unknown option $1" ;;
      *)
        [ -z "$app" ] || usage_error "one app at a time; got $app and $1"
        app="$1"
        ;;
    esac
    shift
  done
  [ -z "$cred_instr" ] || [ "$cred_json" != "[]" ] \
    || usage_error "--credential-instruction needs --credential NAME: it says how the session uses the named credentials"
  CR_CRED="$cred_json"
  # NP-1547: --web-url books a web-funnel session in the project, with no app under test; the app is the phone's browser
  if [ -n "$web_url" ]; then
    [ -z "$app" ] || usage_error "--web-url replaces the app; give one or the other"
    _cr_web_url "$web_url" \
      || usage_error "--web-url takes an https URL with a DNS host, no user name or password and port 443 only, got: $web_url"
    case "$platform" in '' | android) ;; *) usage_error "--web-url runs on Android lab phones; leave --platform out" ;; esac
    CR_WEB=1
    pkg=com.android.chrome
  else
    [ -n "$app" ] || usage_error "give the app: a package id or a Google Play link, or --web-url URL"
    if _cr_parse_link "$app"; then
      # NP-2052: a Play link with a referrer (or a market:// or intent:// link) is read by the service, after the checks below
      link="$app"
      pkg=""
      if _cr_ref_link "$app"; then
        [ "$platform" != ios ] \
          || usage_error "a Play link with a referrer installs the app from the Play Store on an Android lab phone; leave --platform ios out, or give the bundle id without a link"
        [ -z "$no_play_fallback" ] \
          || usage_error "a Play link with a referrer installs the app from the Play Store in every session, so --no-play-fallback does not apply; leave --no-play-fallback out, or give the package id to run the scanned build"
      fi
    else
      pkg="$(_cr_package "$app")" || exit $?
    fi
  fi
  _cr_platform "$platform"
  _cr_project_fix
  # NP-800: the session prompts of an orchestrated run, from the flags or from --prompts-file (JSON {goal, bring_me_in,
  # conclusion}); blank values and bullets are left out of the request body
  if [ -n "$prompts_file" ]; then
    { [ -z "$goal" ] && [ -z "$conclusion" ] && [ "$bmi_json" = "[]" ]; } \
      || usage_error "--prompts-file replaces --goal, --bring-me-in and --conclusion; give one or the other"
    { [ -f "$prompts_file" ] && [ -r "$prompts_file" ]; } || usage_error "--prompts-file: cannot read $prompts_file"
    jq -e 'type == "object"
        and ((.goal // null) | type | . == "string" or . == "null")
        and ((.conclusion // null) | type | . == "string" or . == "null")
        and ((.bring_me_in // []) | type == "array" and all(.[]; type == "string"))' "$prompts_file" >/dev/null 2>&1 \
      || usage_error "--prompts-file takes a JSON object {\"goal\": text or null, \"bring_me_in\": [text], \"conclusion\": text or null}"
    prompts_json="$(jq -c '{goal: (.goal // null), bring_me_in: (.bring_me_in // []), conclusion: (.conclusion // null)}' "$prompts_file")"
  else
    prompts_json="$(jq -nc --arg g "$goal" --arg c "$conclusion" --argjson b "$bmi_json" '{goal: $g, bring_me_in: $b, conclusion: $c}')"
  fi
  prompts_json="$(jq -c 'def blank: . == null or (. | test("^\\s*$"));
      (if (.goal | blank) then {} else {goal} end)
      + ([.bring_me_in[] | select(blank | not)] as $b | if ($b | length) == 0 then {} else {bring_me_in: $b} end)
      + (if (.conclusion | blank) then {} else {conclusion} end)' <<<"$prompts_json")"
  # NP-862: a sign-up session is an orchestrated session with a goal (the orchestrator decides the account steps)
  [ -z "$allow_signup" ] || [ "$(jq -r 'has("goal")' <<<"$prompts_json")" = true ] \
    || usage_error "--allow-signup needs a goal: give --goal TEXT, or a --prompts-file with a goal"
  # NP-1547 (review round 2): the orchestrated navigator answers a web funnel's pages from the goal; the service refuses a web
  # session without one (400 web_session_needs_goal)
  [ -z "$web_url" ] || [ "$(jq -r 'has("goal")' <<<"$prompts_json")" = true ] \
    || usage_error "--web-url needs a goal: give --goal TEXT, or a --prompts-file with a goal"
  if [ -z "$dur" ] && [ "$(jq -r 'has("goal")' <<<"$prompts_json")" = true ]; then
    dur=30m  # NP-800: a goal without --duration is one session of 30 minutes, as the API's default
    [ -n "$split" ] || split=30m
  fi
  [ -n "$dur" ] || usage_error "give --duration, such as 1h, 90m or 2d"
  dur_s="$(_cr_secs --duration "$dur")" || exit $?
  [ -z "$split" ] || split_s="$(_cr_secs --split "$split")" || exit $?
  # NP-874: --proxy-file names the customer's proxies as the exit, in place of a NordVPN state or country; the file is read
  # and checked here, before any request, and its SHA-256 and name take the place of the exit key in the idempotency input.
  if [ -n "$proxy_file" ]; then
    { [ -z "$state" ] && [ -z "$country" ] && [ -z "$fallback" ]; } \
      || usage_error "--proxy-file replaces --state, --country and --state-fallback; give one or the other"
    _cr_proxy_file "$proxy_file"
    exit_key="proxy=$CR_PX_SHA|$CR_PX_NAME"
  # NP-503: --country CC exits through a NordVPN server in that country; a US exit (no --country, or --country US) needs
  # --state, and its request body is the one of before NP-503 (exit_state only).
  elif [ -n "$country" ]; then
    [[ "$country" =~ ^[A-Za-z]{2}$ ]] || usage_error "--country takes a two-letter country code, such as SG (see: citt capture-options)"
    country="$(printf '%s' "$country" | tr '[:lower:]' '[:upper:]')"
  fi
  if [ -n "$proxy_file" ]; then
    : # the exit key is the file's (above)
  elif [ -n "$country" ] && [ "$country" != US ]; then
    [ -z "$state" ] || usage_error "--state applies to US exits only; leave it out for --country $country"
    exit_key="country:$country"
  else
    country=""
    [[ "$state" =~ ^[A-Za-z]{2}$ ]] || usage_error "give --state with a two-letter exit state code, such as CA (see: citt capture-options)"
    state="$(printf '%s' "$state" | tr '[:lower:]' '[:upper:]')"
    exit_key="$state"
  fi
  # NP-878: the device language of every session of the run, independent of the exit; the service checks the tag against its
  # list (the options' device_locales), the plugin checks the form only
  [ -z "$language" ] || [[ "$language" =~ ^[a-z]{2,3}(-[A-Z][a-z]{3})?-[A-Z]{2}$ ]] \
    || usage_error "--language takes a device language tag of the form ll-CC or ll-Ssss-CC, such as zh-Hans-CN or es-US (the options list device_locales: citt capture-options)"
  # NP-981: the phone location of every session, LAT,LNG in decimal degrees with at most 6 decimals, in range; sent as numbers
  if [ -n "$location" ]; then
    loc_json="$(_cr_location "$location")" \
      || usage_error "--location takes LAT,LNG in decimal degrees, such as 39.7392,-104.9903 (latitude -90 to 90, longitude -180 to 180, at most 6 decimals)"
    location="$(jq -r '"\(.lat),\(.lng)"' <<<"$loc_json")"
  fi
  # NP-1354: "Allow all the time" location is the researcher's booking choice, for a run that sets the phone location
  [ -z "$loc_always" ] || [ -n "$location" ] \
    || usage_error "--location-always needs --location LAT,LNG: the \"Allow all the time\" location permission applies to a run that sets the phone location"
  # NP-1700: --mock-wifi and --mock-cell show the app session-unique Wi-Fi networks and a real cell tower near --location; the
  # radio hooks exist on Android lab phones only
  if [ -n "$mock_wifi" ] || [ -n "$mock_cell" ]; then
    [ "$platform" != ios ] || usage_error "--mock-wifi, --mock-wifi-private and --mock-cell run on Android lab phones; leave --platform ios out"
    # NP-1874: --mock-wifi-private implies --mock-wifi; a private (residential) network near --location is connected first
    [ -z "$mock_wifi_private" ] || [ -n "$location" ] \
      || usage_error "--mock-wifi-private needs --location LAT,LNG: private Wi-Fi networks are chosen near that point"
    [ -z "$mock_cell" ] || [ -n "$location" ] \
      || usage_error "--mock-cell needs --location LAT,LNG: cell towers are chosen near that point"
    radio_mode="$(printf '%s\n' ${mock_wifi:+wifi} ${mock_wifi_private:+wifi_private} ${mock_cell:+cell} | paste -sd, -)"
  fi
  # NP-1784: the grant of the app's runtime permissions and Unrestricted battery use before the app starts runs on Android lab
  # phones, for an app's run
  if [ -n "$grant" ]; then
    [ "$platform" != ios ] \
      || usage_error "--grant-permissions runs on Android lab phones only: iOS has no grant before the app starts; leave --platform ios out"
    [ -z "$web_url" ] \
      || usage_error "--grant-permissions applies to an app's run; a web-funnel session opens the phone's browser, whose permissions stay as they are"
  fi
  # TASK-1596: --set-pref writes SharedPreferences values before the app starts, on Android lab phones, for an app's run; the
  # service checks the file name, the key, the type and the value of each entry
  if [ "$CR_SP_N" -gt 0 ]; then
    [ "$CR_SP_N" -le 20 ] || usage_error "--set-pref is given $CR_SP_N times; a run takes at most 20 entries"
    [ "$platform" != ios ] \
      || usage_error "--set-pref writes SharedPreferences files on Android lab phones only: an iOS app has no SharedPreferences file; leave --platform ios out"
    [ -z "$web_url" ] \
      || usage_error "--set-pref applies to an app's run; a web-funnel session opens the phone's browser and installs no app"
  fi
  [ -z "$age" ] || is_uint "$age" || usage_error "--age takes a whole number of years, got: $age"
  case "$tracking" in '' | allow | refuse) ;; *) usage_error "--tracking takes allow or refuse, got: $tracking" ;; esac
  is_uint "$timeout" || usage_error "--timeout needs a number of seconds"
  # NP-691: the navigator mode (NP-677 `navigator`) and the wait for a human in whole minutes (`help_wait_s`).
  case "$nav" in
    '') ;;
    independent) nav_mode=independent ;;
    stuck) nav_mode=ask_when_stuck ;;
    unsure) nav_mode=ask_when_unsure ;;
    *) usage_error "--navigator takes independent, stuck or unsure, got: $nav" ;;
  esac
  if [ -n "$help_wait" ]; then
    { is_uint "$help_wait" && [ "$help_wait" -le 30 ]; } || usage_error "--help-wait takes whole minutes, 0 to 30, got: $help_wait"
    case "$nav_mode" in ask_when_stuck | ask_when_unsure) ;; *) usage_error "--help-wait applies to --navigator stuck or unsure" ;; esac
    wait_s=$((10#$help_wait * 60))
  fi
  # CF-W3: --state-fallback lets the run be captured in another state when no server of the booked one connects.
  [ -z "$fallback" ] || [ -n "$state" ] || usage_error "--state-fallback applies to a US exit booked with --state; leave it out for --country"
  # CF-W11: --passthrough hosts (validated while the flags were read), as the request's passthrough_hosts
  [ -z "$CR_PT" ] || pt_json="$(printf '%s\n' "$CR_PT" | jq -R . | jq -sc .)"
  need_auth
  if [ -n "$CR_WEB" ]; then
    E_KIND=project
    resolve_project
    CR_PAPP=""
  else
    if [ -n "$link" ]; then
      _cr_link_resolve "$link"
      pkg="$CR_LINK_PKG"
      # a link without a referrer starts the run of its package id: no install_link in the body, the hash of a package id
      [ -z "$CR_LINK_REF" ] || install_link="$link"
    fi
    _cr_app "$pkg" "$platform"
  fi

  # A re-run of the same command within a day reuses the nonce, phone and session length of the
  # interrupted one, so the API returns the run that call may have created.
  local dir h pend nonce key now
  dir="$CITT_STATE/capture-start"
  local hin="v1|$CITT_HOST|$CR_PAPP|$phone|$exit_key|$dur_s|$split_s|$age|$tracking"
  [ -z "$CR_WEB" ] || hin="$hin|web=$PROJECT_ID|$web_url"
  [ -z "$nav_mode" ] || hin="$hin|nav=$nav_mode|wait=$wait_s"
  [ -z "$fallback" ] || hin="$hin|fallback=$fallback"
  [ -z "$reset_gaid" ] || hin="$hin|reset_gaid=1"
  [ -z "$language" ] || hin="$hin|device_locale=$language"
  [ -z "$location" ] || hin="$hin|device_location=$location"
  [ -z "$loc_always" ] || hin="$hin|location_permission=all_the_time"
  [ -z "$radio_mode" ] || hin="$hin|device_radio=$radio_mode"
  [ -z "$grant" ] || hin="$hin|grant_permissions=true"
  # fix round 1 (A8): the referrer is hashed first, as the prompts are: it may contain `|`, the separator of this input
  [ -z "$install_link" ] || hin="$hin|install_referrer=$(_cs_str_sha "$CR_LINK_REF")"
  # TASK-1596: the compact JSON list is hashed first, as the referrer is: a value may contain `|`
  [ "$CR_SP_N" = 0 ] || hin="$hin|set_prefs=$(_cs_str_sha "$CR_SP")"
  [ -z "$CR_PT" ] || hin="$hin|passthrough=$(printf '%s' "$CR_PT" | tr '\n' ',')"
  [ "$prompts_json" = "{}" ] || hin="$hin|prompts=$(_cs_str_sha "$prompts_json")"
  [ -z "$allow_signup" ] || hin="$hin|allow_signup=1"
  [ -z "$no_play_fallback" ] || hin="$hin|play_fallback=0"
  # TASK-2054: the names and the instruction are hashed first, as the prompts are: either may contain `|`
  [ "$cred_json" = "[]" ] || hin="$hin|credentials=$(_cs_str_sha "$cred_json$cred_instr")"
  h="$(_cs_str_sha "$hin")"
  pend="$dir/$h.json"
  now="$(now_s)"
  nonce=""
  if [ -f "$pend" ] && [ $((now - $(jq -r '.created_at // 0' "$pend" 2>/dev/null || echo 0))) -lt 86400 ]; then
    nonce="$(jq -r '.nonce // empty' "$pend")"
    CR_DEV="$(jq -r '.device_id // empty' "$pend")"
    CR_DEV_NAME="$(jq -r '.device_name // empty' "$pend")"
    split_s="$(jq -r '.split_s // empty' "$pend")"
  fi
  if [ -n "$country" ]; then
    _cr_options
    [ "$(jq -r --arg c "$country" 'any(.countries[]?; .code == $c)' "$CR_OPTS")" = true ] \
      || die 4 "no exit country $country in the capture options; list them with: citt capture-options $pkg$(project_arg)"
    # NP-1339: a country whose recent connect attempts all failed on its country check or speed takes no run until it is
    # offered again; the reason names when
    local unavailable
    unavailable="$(jq -r --arg c "$country" '.countries[]? | select(.code == $c and .available == false) | .unavailable_reason // "unavailable"' "$CR_OPTS")"
    [ -z "$unavailable" ] || die 4 "$unavailable; list the exit countries with: citt capture-options $pkg$(project_arg)"
  fi
  if [ -z "$nonce" ] || [ -z "$CR_DEV" ] || [ -z "$split_s" ]; then
    [ -n "$CR_OPTS" ] || _cr_options
    [ "$(jq -r '.package_allowed' "$CR_OPTS")" = true ] || _cr_not_allowed "$pkg"
    [ "$(jq -r '.launcher_online' "$CR_OPTS")" = true ] || err "$CITT_CMD: the lab launcher is offline; the run queues until it reports"
    _cr_pick "$phone"
    [ -n "$split_s" ] || split_s="$(_cr_split "$dur_s")"
    nonce="$(_cr_nonce)"
    (umask 077 && mkdir -p "$dir")
    (umask 077 && jq -nc --arg n "$nonce" --argjson d "$CR_DEV" --arg dn "$CR_DEV_NAME" --argjson s "$split_s" --argjson t "$now" \
      '{nonce: $n, device_id: $d, device_name: $dn, split_s: $s, created_at: $t}' >"$pend")
  fi
  key="plugin-$(_cs_str_sha "$h:$nonce" | cut -c1-32)"

  # NP-874: the proxy entries reach the body from their tmpfile (--slurpfile), never from a command line.
  local body
  body="$(tmpfile start.json)"
  jq -nc --argjson d "$CR_DEV" --arg st "$state" --arg cc "$country" --argjson dur "$dur_s" --argjson sp "$split_s" --arg k "$key" --arg age "$age" --arg tr "$tracking" \
    --arg nav "$nav_mode" --arg ws "$wait_s" --arg fb "$fallback" --argjson pt "$pt_json" --arg rg "$reset_gaid" --arg dl "$language" --arg loc "$loc_json" --arg la "$loc_always" --arg mw "$mock_wifi" --arg mwp "$mock_wifi_private" --arg mc "$mock_cell" --arg gp "$grant" --argjson pr "$prompts_json" --arg su "$allow_signup" --arg npf "$no_play_fallback" \
    --slurpfile px "${CR_PX_ENTRIES:-/dev/null}" --arg pxn "${CR_PX_NAME:-}" --arg web "$web_url" --arg il "$install_link" --argjson prefs "$CR_SP" \
    --argjson ck "$cred_json" --arg ci "$cred_instr" \
    '{device_id: $d} + (if ($px | length) > 0 then {} elif $cc == "" then {exit_state: $st} else {exit_country: $cc} end)
     + {duration_s: $dur, split_s: $sp, idempotency_key: $k}
     + (if $age == "" then {} else {persona_age: ($age | tonumber)} end)
     + (if $tr == "" then {} else {tracking: $tr} end)
     + (if $nav == "" then {} else {navigator: $nav} end)
     + (if $ws == "" then {} else {help_wait_s: ($ws | tonumber)} end)
     + (if $fb == "" then {} else {exit_fallback: $fb} end)
     + (if ($pt | length) == 0 then {} else {passthrough_hosts: $pt} end)
     + (if $rg == "" then {} else {reset_gaid: true} end)
     + (if $dl == "" then {} else {device_locale: $dl} end)
     + (if $loc == "" then {} else {device_location: ($loc | fromjson)} end)
     + (if $la == "" then {} else {location_permission: "all_the_time"} end)
     + (if $mw == "" and $mc == "" then {} else {device_radio: ({wifi: ($mw != ""), cell: ($mc != "")} + (if $mwp == "" then {} else {wifi_private: true} end))} end)
     + (if $gp == "" then {} else {grant_permissions: true} end)
     + $pr
     + (if $su == "" then {} else {allow_signup: true} end)
     + (if $npf == "" then {} else {play_fallback: false} end)
     + (if ($px | length) > 0 then {proxy_file_name: $pxn, proxy_entries: $px[0]} else {} end)
     + (if $web == "" then {} else {web_url: $web} end)
     + (if $il == "" then {} else {install_link: $il} end)
     + (if ($prefs | length) == 0 then {} else {set_prefs: $prefs} end)
     + (if ($ck | length) == 0 then {} else {credential_keys: $ck} + (if $ci == "" then {} else {credential_instruction: $ci} end) end)' >"$body"
  HTTP_RETRY=yes
  if [ -n "$CR_WEB" ]; then
    http POST "$CITT_V1/projects/$PROJECT_ID/web-sessions" "$body"
  else
    http POST "$CITT_V1/project-apps/$CR_PAPP/ad-sessions" "$body"
  fi
  # With --wait the key is kept until the watch returns, so a re-run after a network or server
  # failure while watching gets the same run back and follows it.
  case "$CODE" in
    2??) [ "$wait" = 1 ] || rm -f "$pend" ;;
    400 | 402 | 403 | 404 | 409 | 422) rm -f "$pend" ;;
  esac
  # NP-1339: the country became unavailable between the options and the start
  if [ "$CODE" = 422 ] && [ "$(body_field '.error')" = exit_country_unavailable ]; then
    die 4 "$(body_field '.message'); list the exit countries with: citt capture-options $pkg$(project_arg)"
  fi
  # NP-1700: a radio mock the service refuses (an iOS app, a cell without a location) prints the service's sentence
  case "$CODE:$(body_field '.error')" in
    422:device_radio_*)
      local radio_msg
      radio_msg="$(plain_message "$(body_field '.message')")"
      fail_out 7 "${radio_msg:-the service refused --mock-wifi, --mock-wifi-private or --mock-cell for this run; they run on Android lab phones, and --mock-wifi-private and --mock-cell need --location}"
      ;;
    422:grant_permissions_*)
      # NP-1784: an iOS app or a web-funnel session
      local grant_msg
      grant_msg="$(plain_message "$(body_field '.message')")"
      fail_out 7 "${grant_msg:-the service refused --grant-permissions for this run; it runs on Android lab phones, for the run of an app}"
      ;;
    422:install_link_* | 422:install_referrer_*)
      # NP-2052: another app than the link's, an iOS app, a web-funnel session, a run without the Play Store fallback
      local ref_msg
      ref_msg="$(plain_message "$(body_field '.message')")"
      fail_out 7 "${ref_msg:-the service refused the Play link with a referrer for this run; such a run installs the app from the Play Store on an Android lab phone, for the app the link names; give the package id to start a run without a referrer}"
      ;;
    422:upload_build_*)
      # TASK-1734: a Play link with a referrer for an uploaded build (citt submit FILE), which is installed from the uploaded file
      local upl_msg
      upl_msg="$(plain_message "$(body_field '.message')")"
      fail_out 7 "${upl_msg:-this app is an uploaded build and is installed from the uploaded file; a Play link does not apply to it; start the run without the link: citt capture-start $pkg$(project_arg)}"
      ;;
    422:package_reserved)
      # TASK-1734: an uploaded build whose package id is one of the phone's own software
      local rsv_msg
      rsv_msg="$(plain_message "$(body_field '.message')")"
      fail_out 7 "${rsv_msg:-this package id is used by the software of the phone and cannot be installed over it; build the app with another package id and submit the file again: citt submit FILE$(project_arg)}"
      ;;
    422:credential_not_found)
      # TASK-2054: a --credential name the account has not saved; the answer has the unknown names and the account's names
      local cred_missing cred_have cred_first
      cred_missing="$(jq -r --argjson ck "$cred_json" '(.names // []) as $n | (.missing // ($ck - $n)) | map(strings) | join(", ")' "$RESP" 2>/dev/null)"
      cred_first="$(jq -r --argjson ck "$cred_json" '(.names // []) as $n | (.missing // ($ck - $n)) | map(strings) | .[0] // "NAME"' "$RESP" 2>/dev/null)"
      cred_have="$(jq -r '(.names // []) | map(strings) | join(", ")' "$RESP" 2>/dev/null)"
      if [ -n "$cred_have" ]; then cred_have="your credentials: $cred_have"; else cred_have="you have no credentials saved"; fi
      fail_out 7 "no saved credential named ${cred_missing:-as given}; $cred_have; add it with: citt credentials add $(shq "${cred_first:-NAME}"), then start the run again"
      ;;
    422:set_prefs_*)
      # TASK-1596: an iOS app, a web-funnel session, or an entry whose file name, key, type or value the service refuses
      local prefs_msg
      prefs_msg="$(plain_message "$(body_field '.message')")"
      fail_out 7 "${prefs_msg:-the service refused --set-pref for this run; it runs on Android lab phones, for the run of an app, with entries FILE.xml:KEY=TYPE:VALUE}"
      ;;
  esac
  # TASK-1596 fix round 1: a service from before the option answers the unknown body field set_prefs with a 422 whose body is
  # the sentence of the JSON reader, not a refusal with a code
  if [ "$CODE" = 422 ] && [ "$CR_SP_N" != 0 ] && grep -qiE 'unknown field .?set_prefs' "$RESP" 2>/dev/null; then
    fail_out 7 "this service does not take --set-pref yet; start the run without --set-pref, or check again later: citt capture-options $pkg$(project_arg) prints the line \"App preferences (--set-pref):\" once the service takes it"
  fi
  # TASK-2054: a service from before the option answers the unknown body field with the sentence of the JSON reader
  if [ "$CODE" = 422 ] && [ "$cred_json" != "[]" ] && grep -qiE 'unknown field .?credential_' "$RESP" 2>/dev/null; then
    fail_out 7 "this service does not take --credential yet; start the run without --credential and --credential-instruction, or try again later"
  fi
  # NP-873 AC3: a service without a proxy key refuses a proxy run; the refusal is final, so the key is not kept.
  if [ "$CODE" = 503 ] && [ "$(body_field '.error')" = proxy_exit_unavailable ]; then
    rm -f "$pend"
    fail_out 7 "request rejected: the proxy exit is not available on this service yet"
  fi
  ok || fail_http
  local launch rid
  launch="$(tmpfile launch.json)"
  cp "$RESP" "$launch"
  rid="$(jq -r '.experiment_id // empty' "$launch" 2>/dev/null)"
  [ -n "$rid" ] || die 1 "unexpected response from the server"
  # TASK-2095: a run the service ended at booking (no phone that runs the app is online, or no phone runs it) prints its line
  # and exits 7 with the reason; no watch follows
  if [ "$(jq -r '.status // empty' "$launch")" = failed ]; then
    rm -f "$pend"
    if [ "$CITT_JSON" = 1 ]; then
      cat "$launch"
      printf '\n'
    else
      _cr_started "$launch" "$rid"
    fi
    err "$CITT_CMD: the run ended at booking: $(jq -r '.status_reason // "no reason given"' "$launch")"
    exit 7
  fi
  # TASK-2054: a session without a goal has no model that types; the run starts and says so
  if [ "$cred_json" != "[]" ] && [ "$(jq -r 'has("goal")' <<<"$prompts_json")" != true ]; then
    err "$CITT_CMD: not typed: session has no goal. The run started, and its sessions type no credential; a session types them only with a goal: stop it (citt capture-stop $rid) and start it again with --goal TEXT"
  fi
  if [ "$wait" = 1 ]; then
    if [ "$CITT_JSON" != 1 ]; then
      _cr_started "$launch" "$rid"
    else
      _cr_get_run "$rid"
    fi
    local wcode=0
    _cr_watch "$rid" "$rid" "$timeout" "$launch" || wcode=$?
    rm -f "$pend"
    return "$wcode"
  fi
  if [ "$CITT_JSON" = 1 ]; then
    cat "$launch"
    printf '\n'
    return 0
  fi
  _cr_started "$launch" "$rid"
}

# _cr_set_pref SPEC: TASK-1596: one --set-pref FILE:KEY=TYPE:VALUE, split at fixed places and added to the JSON list CR_SP. FILE
# ends at the first ":", KEY at the first "=" after it, TYPE at the next ":", and VALUE is the rest, unchanged (it may be empty
# and may contain ":", "=", spaces, quotes and line breaks). The service checks the four parts.
_cr_set_pref() {
  local spec="$1" file rest key type value
  local bad="--set-pref takes FILE.xml:KEY=TYPE:VALUE, such as com.example.app.xml:paid_user=bool:true; TYPE is bool, int, long, float or string; got: $1"
  case "$spec" in *:*) ;; *) usage_error "$bad" ;; esac
  file="${spec%%:*}"
  rest="${spec#*:}"
  case "$file" in *=*) usage_error "$bad" ;; esac
  case "$rest" in *=*) ;; *) usage_error "$bad" ;; esac
  key="${rest%%=*}"
  rest="${rest#*=}"
  case "$rest" in *:*) ;; *) usage_error "$bad" ;; esac
  type="${rest%%:*}"
  value="${rest#*:}"
  CR_SP="$(jq -c --arg f "$file" --arg k "$key" --arg t "$type" --arg v "$value" '. + [{file: $f, key: $k, type: $t, value: $v}]' <<<"$CR_SP")" \
    || die 1 "--set-pref: the entry could not be read: $1"
  CR_SP_N=$((CR_SP_N + 1))
}

# _cr_started LAUNCH_FILE RUN_ID: the four lines after a start (the end from GET /capture-runs/ID).
_cr_started() {
  local eta=""
  http GET "$CITT_V1/capture-runs/$2"
  if ok; then eta="$(jq -r "$CR_JQ"' .run.eta_at // empty | utc' "$RESP" 2>/dev/null)"; fi
  jq -r --arg eta "${eta:-unknown}" --argjson ck "${CR_CRED:-[]}" "$CR_JQ"'
    (if .web_url then "Web funnel: \(.web_url) (no app under test; the app is the phone browser)" else empty end),
    "Run \(.experiment_id) (\(.run_key)): \(.status) on \(.device_name // "phone") (device \(.device_id))"
      + (if (.runs_ahead // 0) > 0 then ", " + n(.runs_ahead; "run ahead"; "runs ahead") else "" end)
      + (if .status_reason then ": \(.status_reason)" else "" end),
    # TASK-2095: the run moved before it started to another phone than the one asked for
    (if (.asked_device_id | type) == "number" and .asked_device_id != .device_id then
       "Phone: asked for \(.asked_device_name // "phone") (device \(.asked_device_id)); queued on \(.device_name // "phone") (device \(.device_id))"
       + (if ((.device_notes // []) | length) > 0 then ": \(.device_notes | last)" else "" end)
     else empty end),
    (if (.phones_note | type) == "string" and .phones_note != "" then "Phones that run the app: \(.phones_note)" else empty end),
    (if .proxy then "Exit: your proxies from \(.proxy.file_name // "your file"), \(n(.proxy.entries // 0; "entry"; "entries")), first entry first each session"
     elif .exit_state then "Exit state \(.exit_state)" + (if .exit_fallback == "any_state" then " (another state is allowed when \(.exit_state) connects nothing)" else "" end) else "Exit country \(.exit_country // "-")" end) + "; \(n(.planned_sessions // 0; "session"; "sessions")) of \(.split_s | short) over \(.duration_s | short)"
      + (if .device_locale then "; device language \(.device_locale)" else "" end)
      + (if (.passthrough_hosts // []) | length > 0
         then "; passed through unread, not decrypted and not captured: \(.passthrough_hosts | join(", "))" else "" end)
      + (if .persona_age then "; persona age \(.persona_age), tracking \(.tracking // "-")" else "" end)
      + (if .navigator == "ask_when_stuck" or .navigator == "ask_when_unsure"
         then "; navigator asks when \(.navigator | ltrimstr("ask_when_")), waits up to \((.help_wait_s // 0) / 60 | floor)m for a human" else "" end)
      + (if .orchestrated == true
         then "; orchestrated: yes, " + n((.prompts.bring_me_in // []) | length; "bring-me-in bullet"; "bring-me-in bullets")
           + (if .prompts.goal then ", goal set" else ", no goal" end)
           + (if .prompts.conclusion then ", conclusion set" else ", no conclusion" end) else "" end)
      + (if .allow_signup == true then "; sign-up allowed" else "" end)
      + (if .device_location then "; location \(.device_location.lat),\(.device_location.lng)" else "" end)
      + (if .device_location and .location_permission == "all_the_time" then ", location permission all the time" else "" end)
      + (.device_radio | radio_mode("; "))
      + (if .grant_permissions == true then "; app permissions granted before launch" else "" end)
      + (if .install_referrer.referrer then "; install referrer \(.install_referrer.referrer)" else "" end)
      + (if .play_fallback == false then "; no Play Store fallback" else "" end)
      + (.set_prefs | prefs_run("; "))
      + ((.credential_keys // $ck) | if type == "array" and length > 0 then "; credentials: " + (map(strings) | join(", ")) else "" end),
    # TASK-2038 (plan TASK-2027 2.8): the booked phone is persistent and yours: every session runs on its exit pin
    (if (.exit_pin | type) == "object" then
       ([([.exit_pin.country, .exit_pin.state] | map(strings | select(. != "")) | join(" ")),
         ([.exit_pin.server, .exit_pin.address] | map(strings | select(. != "")) | join(" "))] | map(select(. != "")) | join(", ")) as $pin
       | "Exit pin: \($pin) (the phone is persistent: every session uses the pin; asked: "
         + (if .proxy then "your proxy file" elif .exit_state then "exit state \(.exit_state)" else "exit country \(.exit_country // "-")" end) + ")"
     else empty end),
    (if .exit_warning then "Warning: \(.exit_warning)" else empty end),
    "Estimated end: \($eta)",
    "Next: citt capture-watch \(.experiment_id) to follow it; citt capture-stop \(.experiment_id) to stop it; citt capture-sync --run \(.run_key) to download its sessions"' "$1"
}

# --- capture-watch ---------------------------------------------------------------------

# CF-W6: what follows a pending store, after the progress row's reason (attempt and next attempt time).
CR_OWED_NEXT="the service retries the store for up to 72 hours after the run ends; a session still not stored then is marked failed and support replays it"

# TASK-2054: what a run did with the credentials it was started with (GET /capture-runs/{id}/credential-uses, rows
# {key, event, reason, count, field_label, package, at}). CR_USES is the file of the last answer, empty when none was read.
CR_USES=""
# `cred_lines($keys; $ended)`: "id<TAB>line" per key and per event; needs $L (local_times) and JQ_LT.
# shellcheck disable=SC2016
CR_CRED_JQ='
def one: tostring | gsub("\\s+"; " ");
def times($n): if $n == 1 then "1 time" else "\($n) times" end;
# The reasons of a not_typed row are a fixed list of the service; each has a sentence, and any other value (a new code, a text
# of the service) has the generic one: no code and no text of the service is printed. --json keeps the codes.
def why: ({"deleted": "it was removed from your credentials before the session started",
    "no_goal": "the session has no goal; a session types credentials only with a goal (--goal TEXT)",
    "other_app_in_front": "another app was in front; a value is typed only into the app under test",
    "service_unavailable": "the value was not available to the phone when the session needed it",
    "value_not_opened": "the saved value could not be read for this session; save it again with citt credentials replace",
    "unknown_key": "the session asked for a credential that was not named when the run started",
    "foreground_unreadable": "the screen could not be read at that moment",
    "dump_failed": "the screen could not be read at that moment",
    "no_field": "no text field for it was on the screen",
    "payment_screen_or_field": "saved values are not typed on a payment screen or into a card field",
    "send_failed": "the typing did not complete",
    "error": "the typing failed on the phone",
    "ios_not_supported": "saved credentials are typed on Android phones only for now"}[if type == "string" then . else "" end])
  // "it could not be typed in this session";
def where_typed: (if (.field_label | type) == "string" and .field_label != "" then " into \"\(.field_label | one)\"" else "" end)
  + (if (.package | type) == "string" and .package != "" then " in \(.package | one)" else "" end);
def cred_lines($keys; $ended):
  [(.items // [])[] | select(type == "object")] as $i
  | ([$i[] | select((.key | type) == "string" and (.event == "typed" or .event == "not_typed" or .event == "masked")) | .key]
     | reduce .[] as $x ([]; if index($x) != null then . else . + [$x] end)) as $seen
  | ($keys + ($seen - $keys))[] as $k
  | ([$i[] | select(.key == $k and .event == "typed")] | sort_by(.at // "")) as $t
  | ([$i[] | select(.key == $k and .event == "not_typed")] | sort_by(.at // "")) as $n
  | [$i[] | select(.key == $k and .event == "masked") | .count | numbers] as $m
  | (if ($t | length) > 0 then
       ($t | last) as $l
       | (if ($t | length) == 1 then "typed at \($l.at | lt)" else "typed \(times($t | length)), last at \($l.at | lt)" end) + ($l | where_typed)
         + (if ($n | length) > 0 then "; not typed \(times($n | length)): \($n | last | .reason | why)" else "" end)
     elif ($n | length) > 0 then "not typed: \($n | last | .reason | why)"
     elif ($m | length) > 0 then "no typing recorded"
     elif $ended then "not typed: the run recorded no use of it"
     else null end) as $what
  | select($what != null)
  | "k:\($k | one)\tCredential \($k | one): \($what)"
    + (if ($m | length) > 0 then ($m | add) as $c | "; \($c) \(if $c == 1 then "replacement" else "replacements" end) in the session files" else "" end);
# TASK-2069: the route of the run from its rows in the order of `at`: a typed row is the sign-in, a sign_in_rejected row after it
# the rejection, a typed row after the rejection the sign-up with the same credentials, a second sign_in_rejected row after that
# the sign-up the app did not accept. Rows of one `at` keep the order of the answer. `cred_route_state` is {route, refused}:
# refused is the place of that second row in the list of the answer (never found by comparing `at`).
def cred_route_state:
  [(.items // []) | to_entries[] | select((.value | type) == "object" and (.value.event == "typed" or .value.event == "sign_in_rejected"))]
  | sort_by([(.value.at // ""), .key])
  | reduce .[] as $e ({route: "none", refused: null};
      if $e.value.event == "typed" then
        (if .route == "none" then .route = "sign_in" elif .route == "sign_in_rejected" then .route = "sign_up" else . end)
      elif .route == "sign_in" then .route = "sign_in_rejected"
      elif .route == "sign_up" then (.route = "sign_up_refused" | .refused = $e.key)
      else . end);
def cred_route: cred_route_state | .route;
# TASK-2075: true when the saved credentials of the run could not be read: no typed row, and the newest not_typed row of the run
# (by `at`, then by its place in the answer) has the reason service_unavailable. A session asks for the values again a few
# times; a later typed row, or a later not_typed row with another reason, states that they were read.
def cred_unread:
  [(.items // []) | to_entries[] | select((.value | type) == "object")] as $rows
  | ([$rows[] | select(.value.event == "typed")] | length) == 0
    and (([$rows[] | select(.value.event == "not_typed")] | sort_by([(.value.at // ""), .key]) | last | .value.reason) == "service_unavailable");
def cred_route_line_of($ended):
  cred_route as $r
  | ({"sign_in": "credentials typed; the credentials were typed, and the app reported no rejection; whether the form was submitted and the app accepted the sign-in is not recorded",
      "sign_in_rejected": "sign-in rejected; the app did not accept the sign-in, and no sign-up followed",
      "sign_up": "sign-up after a rejected sign-in; the app did not accept the sign-in, so the session signed up once with the same credentials",
      "sign_up_refused": "sign-up not accepted; the app rejected the sign-in and then did not accept a sign-up with the same credentials",
      "none": (if $ended then "neither; no credential was typed, so the session neither signed in nor signed up" else null end)}[$r]) as $w
  | select($w != null)
  | "r:\($r)\tCredentials: route: \($w)";
def cred_route_line($ended):
  if cred_unread then
    (if $ended
     then "r:unread\tCredentials: route: credentials not read; the saved credentials could not be read for this session; nothing was typed; start a new run, and contact support if it happens again"
     else "r:unread_so_far\tCredentials: route: credentials not read yet; the saved credentials could not be read so far; nothing was typed; the session asks for them again by itself and creates no account without them" end)
  else cred_route_line_of($ended) end;
def cred_events:
  (cred_route_state | .refused) as $refused
  | ([(.items // []) | to_entries[] | select((.value | type) == "object")] | sort_by([(.value.at // ""), .key])) as $rows
  | $rows[]
  | .key as $i | .value
  # TASK-2070 fix round 3 (F8): the seconds from the newest "screen_unchecked" row before a "screen_checked" row, else null
  | (.at // "") as $at
  | (if .event == "screen_checked"
     then ([$rows[] | .value | select(.event == "screen_unchecked" and (.at // "") != "" and (.at // "") <= $at) | .at] | last) as $from
          | (if $from == null then null else (try (($at | ts) - ($from | ts)) catch null) end)
     else null end) as $span
  | (if $span != null and $span >= 0
     then " after \($span) s; the pictures of the screen of that time were not checked for the typed credentials, and the pictures from this time are checked"
     else "; the pictures of the screen from this time are checked for the typed credentials" end) as $after
  | (if $refused != null and $i == $refused then "sign_up_not_accepted" else (.event // "") end) as $ev
  | ({"challenge_sent": "challenge sent to you at \(.at | lt): the app asked for a code or another check after the sign-in; the session waits for your answer (citt help-requests)",
      "sign_in_rejected": "sign-in rejected at \(.at | lt): the app did not accept the sign-in; the session then signs up once with the same credentials",
      "sign_up_not_accepted": "sign-up not accepted at \(.at | lt): the app did not accept a sign-up with the same credentials; a help request of the run, when one was opened, is listed by citt help-requests",
      "screen_unread": "screen not read at \(.at | lt): the screen could not be read after the credential was typed. One of 2 cases holds. The credential may still be on the screen: the video stays black from the typing and the pictures of the screen are covered until the screen can be read again. Or the last screen read showed no credential: the pictures of the screen are not used for up to 60 seconds, and the video is not covered",
      "screen_unchecked": "screen not checked from \(.at | lt): the screen could not be read from this time, so the pictures of the screen were used without a check for the typed credentials",
      "screen_checked": "screen checked again at \(.at | lt): the screen could be read again\($after)",
      "files_held": "files held at \(.at | lt): the session files are uploaded once the typed values are replaced by their names in them",
      "files_released": "files released at \(.at | lt): the typed values are replaced, and the session files are stored"}[$ev]) as $w
  | select($w != null)
  | "e:\($ev):\(.at // "" | one):\(.key // "" | one)\tCredentials: \($w)";
'

# _cr_cred_uses RUN_ID STATE_FILE ENDED: for a run with credentials (launch.credential_keys of the run answer is a list with at
# least 1 name), reads the rows and prints each line not printed before; STATE_FILE keeps the printed lines. A run answer without
# the field (a service from before it), with null or with an empty list sends no request. A route that does not answer 2xx
# changes nothing: the watch goes on. The run answer stays in RESP.
_cr_cred_uses() {
  local rid="$1" cfile="$2" ended="$3" keys code="$CODE" uses lt lines line tab=$'\t'
  keys="$(jq -c '.launch.credential_keys | if type == "array" then map(strings) else [] end' "$RESP" 2>/dev/null)" || keys="[]"
  [ -n "$keys" ] && [ "$keys" != "[]" ] || return 0
  uses="$_CITT_TMP/cred_uses"
  HTTP_OUT="$uses"
  HTTP_RETRY=no
  http GET "$CITT_V1/capture-runs/$rid/credential-uses"
  if ! ok || ! jq -e '(.items | type) == "array"' "$uses" >/dev/null 2>&1; then
    CODE="$code"
    return 0
  fi
  CODE="$code"
  CR_USES="$uses"
  [ "$CITT_JSON" != 1 ] || return 0
  lt="$(local_times "$uses")"
  lines="$(jq -r --argjson L "$lt" --argjson keys "$keys" --argjson ended "$ended" "$JQ_LT$CR_CRED_JQ"' cred_lines($keys; $ended), cred_route_line($ended), cred_events' "$uses" 2>/dev/null)" || return 0
  [ -n "$lines" ] || return 0
  [ -f "$cfile" ] || (umask 077 && : >"$cfile")
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    grep -Fxq -- "$line" "$cfile" 2>/dev/null && continue
    printf '%s\n' "${line#*"$tab"}"
    printf '%s\n' "$line" >>"$cfile"
  done <<<"$lines"
}

# _cr_watch RUN_ID RUN_ARG TIMEOUT [LAUNCH_FILE]: polls the run until it ends or TIMEOUT passes.
# One line per state change and per finished session; the printed sessions are kept in the state
# folder, so a re-run prints only new ones.
# CF-W13: CR_ZERO_ON_END=1 (capture-watch --zero-on-end) makes every ended state exit 0 after its end record; the timeout (12) and
# needs_human (16) exits and a server error (8) stay.
_cr_watch() {
  local rid="$1" arg="$2" timeout="$3" launch="${4:-}" start left polls=0 last="" now_state seen sfile lines line ended=false
  local hfile hid human=false ofile
  sfile="$CITT_STATE/capture-watch/run-$rid"
  CR_USES=""
  # NP-691: the help requests this run's watch has stopped for, so a re-run does not stop for them again.
  hfile="$sfile.help"
  ofile="$sfile.owed"
  (umask 077 && mkdir -p "$CITT_STATE/capture-watch")
  [ -f "$sfile" ] || : >"$sfile"
  [ -f "$ofile" ] || : >"$ofile"
  start="$(now_s)"
  wait_deadline "$timeout" "run $rid has not ended after $timeout s; re-run: citt capture-watch $(shq "$arg")"
  while :; do
    _cr_get_run "$rid"
    polls=$((polls + 1))
    seen="$(jq -R -s -c 'split("\n") | map(select(. != "") | tonumber)' "$sfile")"
    lines="$(jq -r --argjson seen "$seen" "$CR_JQ"'
      . as $d | $d.run.planned_sessions as $p
      | [($d.progress // [])[] | select((.status == "ingested" or .status == "failed") and (.seq as $q | any($seen[]; . == $q) | not))]
      | sort_by(.seq)[] | . as $g
      | ([($d.sessions // [])[] | select(.seq == $g.seq)] | first) as $s
      | (($s | .flags) // 0) as $f
      | (if ($g.exit.proxy | type) == "object" then $g.exit as $x | $x.proxy as $px
          | (($px.skipped // [])[] | "\($g.seq)\t  #\(.entry) skipped: \(.text // .reason)" + (if .line then " (line \(.line))" else "" end)),
            (if $px.entry == null then empty
             else ([$x.exit_ip, $x.city, $x.region, $x.country, $x.org] | map(select(. != null and . != ""))) as $ip
               | ((["\($d.launch.proxy.file_name // "your proxy") #\($px.entry)"]
                   + (if ($ip | length) > 0 then [($ip | join(", ")) + " (ipinfo.io)"] else [] end)
                   + (if $x.registry_country then ["registry \($x.registry_country)"] else [] end)) | join(", ")) as $where
               | "\($g.seq)\t  exit: \($where); "
                 + (if $px.bytes == null then "bytes not measured"
                    elif $px.bytes > 0 and $px.bytes < 50000000 then "under 0.1 GB through your proxy"
                    else ($px.bytes / 100000000 | floor + (if ($px.bytes / 100000000) - floor >= 0.5 then 1 else 0 end)) as $t
                      | "\($t / 10 | floor).\($t % 10) GB through your proxy" end) end)
         else empty end),
        # NP-2078: a session of a booked state whose server ipinfo.io places in another region (downgrade region_mismatch)
        (($s // {}) | if (.exit_state | type) != "string" or ($g.exit.proxy | type) == "object" then empty else
           ([(.exit_segments // []) | if type == "array" then .[] else empty end
              | select(type == "object" and ((.downgrade_reason // "") | tostring | startswith("region_mismatch"))
                  and (.ipinfo_region | type) == "string" and .ipinfo_region != "") | .ipinfo_region | oneline]
            | reduce .[] as $x ([]; if index($x) != null then . else . + [$x] end)) as $regions
           | if ($regions | length) == 0 then empty
             else "\($g.seq)\t  exit: \(.exit_state | oneline) booked, ipinfo region \($regions | join(", "))" end end),
        "\($g.seq)\tSession \($g.seq) of \($p // "?"): "
        + (if $g.status == "ingested" then "ingested, " + n($f; "flag"; "flags") else "failed" + (if $g.reason then ": \($g.reason)" else "" end) end)
        + (($s | .persona) // {} | if .locale then "; Phone locale \(.locale)"
             + (if .locale_source == "run" then " (set by the run)" elif .locale_source == "exit" then " (set by the exit)" else "" end)
             + (if .time_zone then " · time zone \(.time_zone)" else "" end) else "" end)
        + (($s | .persona.location) // null | if type != "object" or .lat == null then ""
             elif .exposure.ok == false then "; location not set: \(.exposure.reason // "the phone'"'"'s real location is readable by apps")"
             else "; location \(.lat),\(.lng) " + (if .verified == true then "verified on the phone" else "not verified" end) end)
        + (($s | .persona.radio) // null | radio_session)
        + (($s | .persona.permissions) // null | permissions_session)
        + (($s | .persona.install_referrer) // null | if type != "object" or (.referrer | type) != "string" then ""
             else "; installed from Play with referrer \(.referrer)"
               + (if .version_name != null then ", version \(.version_name)" + (if .version_code != null then " (\(.version_code))" else "" end)
                  elif .version_code != null then ", version code \(.version_code)" else "" end) end)
        + (($s | .persona.set_prefs) // null | prefs_session)' "$RESP" 2>/dev/null)" \
      || die 1 "unexpected response from the server"
    if [ -n "$lines" ]; then
      while IFS=$'\t' read -r q line; do
        [ "$CITT_JSON" = 1 ] || printf '%s\n' "$line"
        printf '%s\n' "$q" >>"$sfile"
      done <<<"$lines"
    fi
    # CF-W6: a session uploaded and verified whose store the service retries (status owed) gets one line per seq, kept in
    # $ofile; its later ingested or failed line still prints.
    seen="$(jq -R -s -c 'split("\n") | map(select(. != "") | tonumber)' "$ofile")"
    lines="$(jq -r --argjson seen "$seen" --arg next "$CR_OWED_NEXT" '
      . as $d | $d.run.planned_sessions as $p
      | [($d.progress // [])[] | select(.status == "owed" and (.seq as $q | any($seen[]; . == $q) | not))]
      | sort_by(.seq)[]
      | "\(.seq)\tSession \(.seq) of \($p // "?"): "
        + ((.reason // "uploaded and verified, storage pending") | sub("^Session [0-9]+: "; ""))
        + "; \($next)"' "$RESP" 2>/dev/null)" \
      || die 1 "unexpected response from the server"
    if [ -n "$lines" ]; then
      while IFS=$'\t' read -r q line; do
        [ "$CITT_JSON" = 1 ] || printf '%s\n' "$line"
        printf '%s\n' "$q" >>"$ofile"
      done <<<"$lines"
    fi
    now_state="$(jq -r '"\(.run.state)|\(.run.status_reason // "")"' "$RESP")"
    if [ "$now_state" != "$last" ] && [ "$CITT_JSON" != 1 ]; then
      # NP-1493 fix round 2: after a reason sentence (a full stop at its end) the session count is its own sentence
      jq -r "$CR_JQ"' .run as $r
        | ("Run \($r.experiment_id) (\($r.run_key)): \($r.state)"
          + ({"service": " (CITT side)", "device": " (device side)", "app": " (app side)"}[$r.failure_cause // ""] // "")
          + (if $r.status_reason then ": \($r.status_reason)" else "" end))
        | then_say(", "; (if $r.planned_sessions then "\($r.finished_sessions // 0) of \(n($r.planned_sessions; "session"; "sessions"))"
                    else n($r.finished_sessions // 0; "session"; "sessions") end)
          + (if ($r.failed_sessions // 0) > 0 then ", \($r.failed_sessions) failed" else "" end)
          + (if ($r.flags // 0) > 0 then ", " + n($r.flags; "flag"; "flags") else "" end)
          + (if $r.eta_at then ", estimated end \($r.eta_at | utc)" else "" end)
          + (if $r.device_locale then ", device language \($r.device_locale)" else "" end)
          + (if $r.device_location then ", location \($r.device_location.lat),\($r.device_location.lng)" else "" end)
          + (if $r.device_location and $r.location_permission == "all_the_time" then ", location permission all the time" else "" end)
          + ($r.device_radio | radio_mode(", "))
          + (if $r.grant_permissions == true then ", app permissions granted before launch" else "" end)
          + (if $r.install_referrer.referrer then ", install referrer \($r.install_referrer.referrer)" else "" end)
          + ($r.set_prefs | prefs_run(", ")))' "$RESP"
    fi
    last="$now_state"
    # TASK-2054: the credential lines of a run with keys, after the run line of the same poll
    case "$CR_TERMINAL" in
      *" ${now_state%%|*} "*) _cr_cred_uses "$rid" "$sfile.cred" true ;;
      *) _cr_cred_uses "$rid" "$sfile.cred" false ;;
    esac
    if [ "${now_state%%|*}" = needs_human ]; then
      hid="$(jq -r '.help.open.id // empty' "$RESP")"
      if [ -n "$hid" ] && ! grep -qx "$hid" "$hfile" 2>/dev/null; then
        (umask 077 && printf '%s\n' "$hid" >>"$hfile")
        human=true
        break
      fi
    fi
    case "$CR_TERMINAL" in *" ${now_state%%|*} "*)
      ended=true
      break
      ;;
    esac
    left=$((timeout - ($(now_s) - start)))
    [ "$left" -gt 0 ] || break
    poll_sleep "" "$left"
  done
  wait_done

  local st key fin planned failed reason code=0
  st="${now_state%%|*}"
  reason="${now_state#*|}"
  key="$(jq -r '.run.run_key // empty' "$RESP")"
  fin="$(jq -r '.run.finished_sessions // 0' "$RESP")"
  planned="$(jq -r '.run.planned_sessions // "?"' "$RESP")"
  failed="$(jq -r '.run.failed_sessions // 0' "$RESP")"
  if [ "$CITT_JSON" = 1 ]; then
    # shellcheck disable=SC2016
    jq -c --argjson polls "$polls" --argjson ended "$ended" --argjson human "$human" --slurpfile l "${launch:-/dev/null}" \
      --slurpfile cu "${CR_USES:-/dev/null}" --argjson L '{}' \
      "$JQ_LT$CR_CRED_JQ"'{schema: "citt.plugin.capture-watch/1", polls: $polls, ended: $ended, needs_human: $human, run: .}
       + (if .help then {help: .help} else {} end) + (if ($l | length) > 0 then {started: $l[0]} else {} end)
       + {credential_uses: (if ($cu | length) > 0 then ($cu[0].items // []) else [] end),
          credential_route: (if ($cu | length) > 0 then ($cu[0] | cred_route) else null end)}' "$RESP"
  fi
  if [ "$human" = true ]; then
    if [ "$CITT_JSON" != 1 ]; then
      local path link="no live link"
      path="$(jq -r '.help.open.live_path // empty' "$RESP")"
      [ -z "$path" ] || link="$(app_url "$path")"
      jq -r --argjson L "$(local_times "$RESP")" --arg link "$link" "$JQ_LT"' .run as $r | .help.open as $h
        | (if $h.trigger == "bring_me_in"
           then "Run \($r.experiment_id) (\($r.run_key)): needs_human: the session brings you in (help request \($h.id), session \($h.seq))"
           else "Run \($r.experiment_id) (\($r.run_key)): needs_human: the Visual LLM asks for a human (help request \($h.id), session \($h.seq))" end),
          "Reason: \($h.trigger_sentence)",
          (if $h.screen_line then "Screen: \($h.screen_line)" else empty end),
          "Waits for you until \($h.deadline_at | lt); then the Visual LLM continues on its own.",
          "Live page: \($link)",
          (if $h.answerable == true then "Answer by text: citt help-answer \($h.id) \"<your instruction>\"" else empty end)' "$RESP"
    fi
    err "$CITT_CMD: run $rid needs a human; give the Live page link to the user, then re-run: citt capture-watch $(shq "$arg")"
    return 16
  fi
  if [ "$ended" != true ]; then
    err "$CITT_CMD: run $rid is still $st after $timeout s; re-run: citt capture-watch $(shq "$arg")"
    return 12
  fi
  rm -f "$sfile" "$hfile" "$sfile.cred"
  [ "$CITT_JSON" = 1 ] || _cr_persistent_line
  [ "$CITT_JSON" = 1 ] || _cr_stuck_line
  if [ "$CITT_JSON" != 1 ] && [ "$(jq '([(.progress // [])[] | select(.status == "ingested")] | length) + ((.sessions // []) | length)' "$RESP")" -gt 0 ]; then
    printf 'Next: citt capture-sync --run %s\n' "$key"
  fi
  case "$st" in
    done_with_gaps)
      # NP-1414: a session with a phone-disconnected gap keeps its state; the gap is named from the run reason, else counted
      local gaps
      gaps="$(jq -r '[(.run.status_reason // "") | scan("phone disconnected in session [0-9]+ for [0-9]+ s")] | join("; ")' "$RESP")"
      if [ -z "$gaps" ] && [ "$(jq -r '.run.sessions_phone_away // 0' "$RESP")" -gt 0 ] 2>/dev/null; then
        gaps="phone disconnected in $(jq -r '.run.sessions_phone_away' "$RESP") of $planned sessions"
      fi
      if [ "$failed" -gt 0 ] 2>/dev/null || [ -z "$gaps" ]; then
        err "$CITT_CMD: run $rid ended done_with_gaps: $failed of $planned sessions failed${gaps:+; $gaps}"
      else
        err "$CITT_CMD: run $rid ended done_with_gaps: $gaps"
      fi
      code=13
      ;;
    stopped)
      err "$CITT_CMD: run $rid was stopped: $fin of $planned sessions finished"
      code=14
      ;;
    failed)
      err "$CITT_CMD: run $rid failed${reason:+: $reason}"
      code=8
      ;;
  esac
  [ "${CR_ZERO_ON_END:-}" != 1 ] || code=0
  return "$code"
}

# _cr_persistent_line: TASK-2038: the record of a run on a persistent phone (run.persistent, plan TASK-2027 2.5) as one line at
# the end of the watch; nothing for a run of a reset phone (null).
_cr_persistent_line() {
  jq -r --argjson L "$(local_times "$RESP")" "$JQ_LT$CS_JQ_PERSIST"'
    (.run.platform == "ios") as $ios | .run.persistent | persistent_parts($ios) | if length > 0 then "Persistent phone: " + (join(", ") | ltrimstr("persistent ")) else empty end' "$RESP"
}

# _cr_stuck_line: NP-2073: one sentence at the end of a run with sessions held on one screen (run.stuck_sessions above 0), from
# the screen_progress record of each stuck session (stuck_on in words, the screen line), else from the kinds in run.stuck_on.
_cr_stuck_line() {
  jq -r "$CR_JQ"' .run as $r
    | if ($r.stuck_sessions | type) != "number" or $r.stuck_sessions < 1 then empty else
        ((.sessions // []) | length) as $have
        | (if $have >= $r.stuck_sessions then $have else ([$r.finished_sessions // 0, $r.stuck_sessions] | max) end) as $of
        | ([(.sessions // [])[] | .screen_progress | select(type == "object" and .stuck == true and (.stuck_on | type) == "string")
             | (.stuck_on | oneline) + (if (.screen | type) == "string" and .screen != ""
                 then " (“\(.screen | oneline | if length > 160 then .[:160] + "..." else . end)”)" else "" end)]
           | reduce .[] as $x ([]; if index($x) != null then . else . + [$x] end)) as $seen
        | (if ($seen | length) > 0 then $seen
           else [($r.stuck_on // [] | if type == "array" then .[] else empty end) | stuck_kind
                  | if startswith("another") then . elif test("^[aeiou]") then "an " + . else "a " + . end] end) as $on
        | "\($r.stuck_sessions) of \(n($of; "session"; "sessions")) \(if $r.stuck_sessions == 1 then "was" else "were" end) held on one screen"
          + (if ($on | length) > 0 then ": " + ($on | join("; ")) else "" end)
          + ". The app'"'"'s traffic past that screen is not in \(if $r.stuck_sessions == 1 then "this session" else "these sessions" end)."
          + " Session files: analysis/session.json, screen_progress." end' "$RESP" 2>/dev/null || true
}

cmd_capture_watch() {
  local run="" timeout=540 rid
  CR_ZERO_ON_END=0
  CITT_CMD="citt capture-watch"
  while [ $# -gt 0 ]; do
    case "$1" in
      --timeout)
        need_value "$1" $#
        timeout="$2"
        shift
        ;;
      --zero-on-end) CR_ZERO_ON_END=1 ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_capture_watch
        exit 0
        ;;
      -*) usage_error "unknown option $1" ;;
      *)
        [ -z "$run" ] || usage_error "one run at a time; got $run and $1"
        run="$1"
        ;;
    esac
    shift
  done
  [ -n "$run" ] || usage_error "give the run id or run key (see: citt captures)"
  is_uint "$timeout" || usage_error "--timeout needs a number of seconds"
  need_auth
  rid="$(_cr_run_id "$run")" || exit $?
  _cr_watch "$rid" "$run" "$timeout"
}

# --- capture-stop ----------------------------------------------------------------------

cmd_capture_stop() {
  local run="" rid st
  CITT_CMD="citt capture-stop"
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_capture_stop
        exit 0
        ;;
      -*) usage_error "unknown option $1" ;;
      *)
        [ -z "$run" ] || usage_error "one run at a time; got $run and $1"
        run="$1"
        ;;
    esac
    shift
  done
  [ -n "$run" ] || usage_error "give the run id or run key (see: citt captures)"
  need_auth
  rid="$(_cr_run_id "$run")" || exit $?
  _cr_get_run "$rid"
  st="$(jq -r '.run.state // empty' "$RESP")"
  case "$CR_TERMINAL" in *" $st "*)
    if [ "$CITT_JSON" = 1 ]; then
      cat "$RESP"
      printf '\n'
    else
      jq -r '"Run \(.run.experiment_id) (\(.run.run_key)) had already ended: \(.run.state)"' "$RESP"
    fi
    return 0
    ;;
  esac
  E_KIND=run
  HTTP_RETRY=yes
  call POST "$CITT_V1/capture-runs/$rid/stop"
  if [ "$CITT_JSON" = 1 ]; then
    cat "$RESP"
    printf '\n'
    return 0
  fi
  jq -r '"Run \(.experiment_id) (\(.run_key))" as $r
    | if .status == "stopping" then "\($r): stopping; the phone ends the current session and uploads it", "Next: citt capture-watch \(.experiment_id)"
      elif .status_reason == "stopped before it started" then "\($r): stopped before it started"
      else "\($r) has ended: \(.status)" end' "$RESP"
}
