#!/usr/bin/env bash
# lib/common.sh: token store, HTTP with retries, error mapping, tables and CSV.
# Token isolation: the token is never echoed, never on argv and never written to disk by a
# request. It is read into an unexported variable that is expanded only with xtrace off, and
# reaches curl as a --config read from a pipe (process substitution), so a SIGKILL leaves no copy.
# shellcheck shell=bash disable=SC2034

[ "${_CITT_COMMON_LOADED:-}" = "1" ] && return 0
_CITT_COMMON_LOADED=1

# Host pinning: CITT_API_OVERRIDE is honoured only with CITT_TEST_MODE=1. An overridden host never
# gets the production token: no keyring, and a token store other than ~/.config/citt.
CITT_HOST="https://canitrustthat.com"
CITT_OVERRIDDEN=0
if [ "${CITT_TEST_MODE:-}" = "1" ] && [ -n "${CITT_API_OVERRIDE:-}" ]; then
  CITT_HOST="${CITT_API_OVERRIDE%/}"
  CITT_OVERRIDDEN=1
  if [ -z "${CITT_TOKEN+x}" ] && { [ -z "${CITT_STATE_DIR:-}" ] || [ "${CITT_STATE_DIR%/}" = "$HOME/.config/citt" ]; }; then
    printf 'citt: CITT_API_OVERRIDE needs CITT_STATE_DIR set to a directory other than ~/.config/citt, the production token store\n' >&2
    exit 2
  fi
fi
CITT_V1="/api/research/v1"
# Where a refusal sends the user: the plans, and the dashboard host of the billing page.
CITT_PRICING_URL="https://canitrustthat.com/pricing"
CITT_APP_HOST="https://app.canitrustthat.com"

# Token store shared with the legacy citt plugin, byte for byte.
CITT_STATE="${CITT_STATE_DIR:-$HOME/.config/citt}"
CITT_TOKEN_FILE="${CITT_STATE}/device_token"
CITT_FLOW_FILE="${CITT_STATE}/device_flow"
# "file" when the last sign-in saved the token in CITT_TOKEN_FILE (citt auth --file, or a keyring
# that refused the write): that file is then read before the keyring.
CITT_STORE_FILE="${CITT_STATE}/token_store"
CITT_KR_SERVICE="canitrustthat-citt"
CITT_KR_ACCOUNT="device_token"

# Set by the dispatcher.
CITT_CMD="${CITT_CMD:-citt}"
CITT_JSON=0

# plugin_version: the timer copy's VERSION file, else the version in the plugin's manifest (four
# levels above lib/), else "unknown".
plugin_version() {
  if [ -f "${CITT_LIB:-.}/../VERSION" ]; then
    tr -d '\n' <"${CITT_LIB:-.}/../VERSION"
  else
    jq -r '.version // "unknown"' "${CITT_LIB:-.}/../../../../.claude-plugin/plugin.json" 2>/dev/null || printf 'unknown'
  fi
}

# plugin_host: the agent running the plugin, from the variables it sets for the commands it runs
# (TASK-583): claude-code when CLAUDECODE is set (Claude Code's Bash tool), codex when a variable
# Codex sets is (CODEX_THREAD_ID and CODEX_SESSION_ID for every command, CODEX_SANDBOX in its
# sandbox, CODEX_MANAGED_BY_* from its npm launcher), else unknown. CODEX_HOME is a user setting a
# shell profile may export, so it names no host.
plugin_host() {
  if [ -n "${CLAUDECODE:-}" ]; then
    printf 'claude-code'
  elif [ -n "${CODEX_THREAD_ID:-}${CODEX_SESSION_ID:-}${CODEX_SANDBOX:-}${CODEX_MANAGED_BY_NPM:-}${CODEX_MANAGED_BY_BUN:-}${CODEX_MANAGED_BY_PNPM:-}" ]; then
    printf 'codex'
  else
    printf 'unknown'
  fi
}

# The X-CITT-Client value on every request: the service records it on the task a submission
# creates and reads "citt-plugin ..." as the plugin (DESIGN-native-and-tasks B2), and the host in
# parentheses as the client of the account's active minutes (TASK-583).
CITT_CLIENT="citt-plugin $(plugin_version) ($(plugin_host))"

# Removes the temp directories of earlier runs that ended without their EXIT trap (SIGKILL):
# those whose recorded pid is gone, and pid-less ones older than an hour.
_citt_sweep() {
  local d p
  for d in "${TMPDIR:-/tmp}"/citt_c.*; do
    if [ ! -d "$d" ] || [ ! -O "$d" ]; then continue; fi
    p="$(cat "$d/pid" 2>/dev/null)"
    case "$p" in
      '' | *[!0-9]*) [ -n "$(find "$d" -maxdepth 0 -mmin +60 2>/dev/null)" ] || continue ;;
      *) ! kill -0 "$p" 2>/dev/null || continue ;;
    esac
    rm -rf "$d" 2>/dev/null || true
  done
}
_citt_sweep

_CITT_TMP="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/citt_c.XXXXXX")" || {
  printf 'citt: cannot create a temporary directory\n' >&2
  exit 1
}
RESP="$_CITT_TMP/resp"
HDRS="$_CITT_TMP/hdrs"
_CITT_ERR="$_CITT_TMP/err"
( umask 077; printf '%s' "$$" >"$_CITT_TMP/pid"; : >"$RESP"; : >"$HDRS"; : >"$_CITT_ERR" )
_CITT_TOK=""

_citt_cleanup() { rm -rf "$_CITT_TMP" 2>/dev/null || true; }
trap _citt_cleanup EXIT

# tmpfile NAME: a 0600 path inside the private temp directory.
tmpfile() {
  ( umask 077; : >"$_CITT_TMP/$1" )
  printf '%s' "$_CITT_TMP/$1"
}

# clean: drops terminal control characters (all but tab and newline) from app and server text, and the C1 controls
# U+0080 to U+009F in their UTF-8 form (bytes C2 80 to C2 9F; U+009B is the 8-bit CSI, NP-1909 RT-20).
clean() { LC_ALL=C tr -d '\000-\010\013-\037\177' | LC_ALL=C sed $'s/\xc2[\x80-\x9f]//g'; }

err() { printf '%s\n' "$*" | clean >&2; }

# die CODE MESSAGE: prints "citt <cmd>: MESSAGE" (and the --json error document) and exits.
die() {
  local code="$1"
  shift
  err "$CITT_CMD: $*"
  if [ "$CITT_JSON" = 1 ]; then
    jq -nc --arg m "$*" --argjson c "$code" '{error: "plugin_error", message: $m, http_status: null, exit: $c}'
  fi
  exit "$code"
}

usage_error() { die 2 "$*"; }

# --- tools -----------------------------------------------------------------

require_tools() {
  local t
  for t in curl jq; do
    command -v "$t" >/dev/null 2>&1 || {
      err "citt: $t is required (brew install $t, or apt install $t)"
      exit 1
    }
  done
}

require_unzip() {
  command -v unzip >/dev/null 2>&1 || {
    err "citt: unzip is required (brew install unzip, or apt install unzip)"
    exit 1
  }
}

# sha256_of FILE: the lowercase hex digest.
sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

file_bytes() { wc -c <"$1" | tr -d ' '; }

# build_ext PATH: the build extension of PATH in lower case (apk, xapk, apks, apkm or ipa); returns 1 for any other name.
build_ext() {
  local e
  case "$1" in *.*) ;; *) return 1 ;; esac
  e="$(printf '%s' "${1##*.}" | tr '[:upper:]' '[:lower:]')"
  case "$e" in
    apk | xapk | apks | apkm | ipa) printf '%s' "$e" ;;
    *) return 1 ;;
  esac
}

# _is_build PATH: an existing regular file with a build extension (citt prompt FILE, citt submit FILE).
_is_build() {
  [ -f "$1" ] || return 1
  build_ext "$1" >/dev/null
}

# --- keyring and token -----------------------------------------------------

# The keyring is skipped with the overridden host, in test mode on request, and under citt auth --file.
_file_only() {
  [ "$CITT_OVERRIDDEN" = 1 ] || [ "${CITT_AUTH_FILE:-}" = 1 ] \
    || { [ "${CITT_TEST_MODE:-}" = "1" ] && [ "${CITT_FORCE_FILE_TOKEN:-}" = "1" ]; }
}

# file_signin: the last sign-in saved the token in the file, and the file holds one.
file_signin() { [ "$(head -n1 "$CITT_STORE_FILE" 2>/dev/null)" = file ] && [ -s "$CITT_TOKEN_FILE" ]; }

keyring_available() {
  _file_only && return 1
  if [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then return 0; fi
  command -v secret-tool >/dev/null 2>&1
}

# keyring_to_file DEST: the keyring token into a 0600 file; non-zero when absent.
keyring_to_file() {
  keyring_available || return 1
  if [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then
    security find-generic-password -s "$CITT_KR_SERVICE" -a "$CITT_KR_ACCOUNT" -w 2>/dev/null \
      | tr -d '\n' >"$1"
  else
    secret-tool lookup service "$CITT_KR_SERVICE" account "$CITT_KR_ACCOUNT" 2>/dev/null \
      | tr -d '\n' >"$1"
  fi
  [ -s "$1" ]
}

keyring_has_token() {
  local t
  t="$(tmpfile kr_has)"
  keyring_to_file "$t"
  local rc=$?
  : >"$t"
  return $rc
}

keyring_delete() {
  keyring_available || return 0
  if [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then
    security delete-generic-password -s "$CITT_KR_SERVICE" -a "$CITT_KR_ACCOUNT" >/dev/null 2>&1 || true
  else
    secret-tool clear service "$CITT_KR_SERVICE" account "$CITT_KR_ACCOUNT" >/dev/null 2>&1 || true
  fi
}

# _tok_read: stdin's first line into _CITT_TOK; read is traced without the value.
_tok_read() {
  _CITT_TOK=""
  IFS= read -r _CITT_TOK || true
  [ -n "${_CITT_TOK:+x}" ]
}

# keyring_out: the keyring token on stdout, for a pipe into _tok_read.
keyring_out() {
  if [ "$(uname -s)" = "Darwin" ] && command -v security >/dev/null 2>&1; then
    security find-generic-password -s "$CITT_KR_SERVICE" -a "$CITT_KR_ACCOUNT" -w 2>/dev/null
  else
    secret-tool lookup service "$CITT_KR_SERVICE" account "$CITT_KR_ACCOUNT" 2>/dev/null
  fi
}

# Token into _CITT_TOK. Order: CITT_TOKEN; the file when the last sign-in saved it there
# (file_signin), without calling the keyring, so a locked keyring is never asked and a stale
# keyring item never shadows it; the keyring; the file.
load_token() {
  # ${CITT_TOKEN+x}: a set-test, so xtrace shows only "x".
  if [ -n "${CITT_TOKEN+x}" ]; then
    _tok_read < <(tr -d '\r\n' <<<"${CITT_TOKEN}"; printf '\n') && return 0
  fi
  if file_signin; then
    _tok_read < <(tr -d '\r\n' <"$CITT_TOKEN_FILE"; printf '\n') && return 0
  fi
  if keyring_available; then
    _tok_read < <(keyring_out | tr -d '\r\n'; printf '\n') && return 0
  fi
  if [ -s "$CITT_TOKEN_FILE" ]; then
    _tok_read < <(tr -d '\r\n' <"$CITT_TOKEN_FILE"; printf '\n') && return 0
  fi
  return 1
}

# token_source: where load_token takes the token from (CITT_TOKEN, file or keyring), without
# reading it into a variable; non-zero when there is none.
token_source() {
  if [ -n "${CITT_TOKEN+x}" ]; then printf 'CITT_TOKEN'; return 0; fi
  if file_signin; then printf 'file'; return 0; fi
  if keyring_has_token; then printf 'keyring'; return 0; fi
  if [ -s "$CITT_TOKEN_FILE" ]; then printf 'file'; return 0; fi
  return 1
}

# _citt_cfg: the curl config with the Authorization header on stdout, printed with xtrace off.
_citt_cfg() {
  { _citt_x="$-"; set +x; } 2>/dev/null
  [ -z "${_CITT_TOK:+x}" ] || printf 'header = "Authorization: Bearer %s"\n' "$_CITT_TOK"
  case "$_citt_x" in *x*) set -x ;; esac
}

# need_auth: a token for this call, else the sign-in line and exit 3.
need_auth() {
  load_token || die 3 "not signed in or the token expired; run: citt auth"
}

# --- HTTP ------------------------------------------------------------------

# Request state, set by http.
CODE=""
NET_REASON=""
# NP-1340: curl's exit code of the last attempt without an answer (0 when there was one) and the bytes of the answer it got;
# _net_class states the failure in plain words.
NET_RC=0
NET_BYTES=0
RETRIED=0
REQ_METHOD=""
REQ_PATH=""
# Set before http to change its behaviour for one call.
HTTP_AUTH=1
# 0: no X-CITT-Client header, for a request to a host other than the API (a presigned storage URL).
HTTP_CLIENT_HDR=1
HTTP_RETRY=auto
HTTP_OUT=""
HTTP_RESUME=0
# Wall time of one request in seconds; 300 unless a command sets less for one call.
HTTP_MAX_TIME=""
# NP-1340 M1: a wait loop sets HTTP_DEADLINE (epoch seconds, its --timeout end) and WAIT_TIMEOUT_LINE (its re-run line) before
# its first poll and clears both after it (wait_deadline, wait_done). Each GET's retry budget is then at most the time left; a
# GET that gets no answer or a 5xx with its budget cut by the deadline ends the command with WAIT_TIMEOUT_LINE and exit 12
# (fail_http), inside the timeout. HTTP_CAPPED is 1 for a call whose budget the deadline cut.
HTTP_DEADLINE=""
WAIT_TIMEOUT_LINE=""
HTTP_CAPPED=0
# Extra request headers, one per line.
HTTP_HEADERS=""
# Extra curl arguments for every request until changed, one per line (citt capture-sync --limit-rate).
HTTP_EXTRA_ARGS=""
# The request body is HTTP_CHUNK_LEN bytes of HTTP_CHUNK from HTTP_CHUNK_OFF, from a pipe.
HTTP_CHUNK=""
HTTP_CHUNK_OFF=0
HTTP_CHUNK_LEN=0
# 1: the request body is JSON read from the stdin of http, for one call (TASK-1948): the body is written to no file.
HTTP_BODY_STDIN=0

# _chunk_bytes FILE OFFSET LENGTH: LENGTH bytes of FILE from OFFSET on stdout.
_chunk_bytes() {
  tail -c +"$(($2 + 1))" "$1" 2>/dev/null | head -c "$3"
  return 0
}

# hdr NAME: the last value of response header NAME, empty when absent.
hdr() {
  tr -d '\r' <"$HDRS" | awk -v n="$1" '
    { i = index($0, ":") }
    i > 0 && tolower(substr($0, 1, i - 1)) == tolower(n) { v = substr($0, i + 1); sub(/^ */, "", v); last = v }
    END { if (last != "") print last }'
}

# NP-1340: a GET is asked again while its base waits fit in CITT_RETRY_BUDGET_S seconds (100; the environment variable
# CITT_RETRY_BUDGET, 0 to 600, sets another) and the time since the first request plus the next wait stays within it: waits
# of 1, 2, 4, 8, 16, 30, 30 s (7 retries). Each wait is drawn from 80 to 120 % of its base; a Retry-After in seconds on the
# answer is the base of that wait (up to 10 % more). Other methods asked again (HTTP_RETRY=yes) keep 3 retries
# (_retry_delay: Retry-After, else 1, 2, 4 s).
CITT_RETRY_BUDGET_S=100

# _retry_wait_ms ATTEMPT RETRY_AFTER: "BASE_MS WAIT_MS" for the wait after the ATTEMPTth request.
_retry_wait_ms() {
  local attempt="$1" ra="$2" base jit
  if is_uint "$ra"; then
    base=$((ra * 1000))
    # NP-1340 L1: a Retry-After of 0 waits 1 s.
    [ "$base" -ge 1000 ] || base=1000
    jit=$((base * (RANDOM % 101) / 1000))
  else
    case "$attempt" in 1) base=1000 ;; 2) base=2000 ;; 3) base=4000 ;; 4) base=8000 ;; 5) base=16000 ;; *) base=30000 ;; esac
    jit=$((base * ((RANDOM % 401) - 200) / 1000))
  fi
  printf '%s %s' "$base" $((base + jit))
}

# _net_class: the failure class of the last attempt in plain words, from curl's exit code and the bytes received.
_net_class() {
  if [ "$NET_BYTES" -gt 0 ] 2>/dev/null; then
    case "$NET_RC" in 18 | 56 | 92 | 16 | 28)
      printf 'the answer stopped after %s' "$(awk -v b="$NET_BYTES" 'BEGIN { printf "%.1f MB", b / 1048576 }')"
      return
      ;;
    esac
  fi
  case "$NET_RC" in
    6) printf 'name lookup failed' ;;
    7) printf 'could not connect' ;;
    28) printf 'the connection timed out' ;;
    35 | 55 | 56 | 16 | 92) printf 'the connection was reset' ;;
    52) printf 'the connection closed with no answer' ;;
    18) printf 'the answer stopped after 0.0 MB' ;;
    *) printf 'the connection failed' ;;
  esac
}

# _net_line: CITT_NET_LINE with the failure class and the retry count of the last request.
_net_line() {
  local c
  c="$(_net_class)"
  [ "$RETRIED" -gt 0 ] && c="$c; retried $RETRIED times"
  printf 'the service could not be reached (%s); check the network connection and try again' "$c"
}

_retry_delay() {
  local attempt="$1" ra
  if [ "${CITT_TEST_MODE:-}" = "1" ]; then
    printf '0'
    return
  fi
  ra="$(tr -d '\r' <"$HDRS" | awk -F': *' 'tolower($1) == "retry-after" { print $2 }' | tail -n1)"
  case "$ra" in '' | *[!0-9]*) ;; *)
    printf '%s' "$ra"
    return
    ;;
  esac
  case "$attempt" in 1) printf '1' ;; 2) printf '2' ;; *) printf '4' ;; esac
}

# http METHOD PATH [BODY_FILE]: the response body goes to $RESP (or $HTTP_OUT), the status to
# $CODE ("000" when there was no response, with $NET_REASON, NET_RC and NET_BYTES). GETs and, with HTTP_RETRY=yes, other
# methods are asked again on 5xx and network failures within the retry budget (NP-1340, above). HEAD is sent with -I.
http() {
  local method="$1" path="$2" body="${3:-}" out retry attempt=0 rc url h chunk="$HTTP_CHUNK" budget waited=0 t0 w ra base wait wout pre
  REQ_METHOD="$method"
  REQ_PATH="${path%%\?*}"
  out="${HTTP_OUT:-$RESP}"
  retry="$HTTP_RETRY"
  if [ "$retry" = auto ]; then
    if [ "$method" = GET ]; then retry=yes; else retry=no; fi
  fi
  case "$path" in http://* | https://*) url="$path" ;; *) url="$CITT_HOST$path" ;; esac
  local -a args
  args=(-sS -g -o "$out" -D "$HDRS" -w '%{http_code} %{size_download}' --connect-timeout 20)
  if [ "$method" = HEAD ]; then args+=(-I); else args+=(-X "$method"); fi
  [ "$HTTP_CLIENT_HDR" = 0 ] || args+=(-H "X-CITT-Client: $CITT_CLIENT")
  if [ -n "$HTTP_HEADERS" ]; then
    while IFS= read -r h; do
      [ -z "$h" ] || args+=(-H "$h")
    done <<EOF
$HTTP_HEADERS
EOF
  fi
  if [ -n "$HTTP_EXTRA_ARGS" ]; then
    while IFS= read -r h; do
      [ -z "$h" ] || args+=("$h")
    done <<EOF
$HTTP_EXTRA_ARGS
EOF
  fi
  if [ -n "$body" ]; then args+=(-H 'Content-Type: application/json' --data-binary "@$body"); fi
  # TASK-1948: with HTTP_BODY_STDIN=1 curl reads the JSON body from the stdin of http; every other request reads no stdin.
  local stdin=/dev/null
  if [ "$HTTP_BODY_STDIN" = 1 ]; then
    args+=(-H 'Content-Type: application/json' -H 'Expect:' --data-binary @-)
    stdin=/dev/stdin
  fi
  if [ -n "$chunk" ]; then
    args+=(-H 'Content-Type: application/offset+octet-stream' -H 'Expect:' --data-binary @- --max-time 900)
  elif [ "$HTTP_RESUME" = 1 ]; then
    args+=(-C -)
  else
    w="${HTTP_MAX_TIME:-300}"
    [ "${CITT_TEST_MODE:-}" != 1 ] || ! is_uint "${CITT_HTTP_MAX_TIME:-}" || w="$CITT_HTTP_MAX_TIME"
    # NP-1340 M1: one request of a wait loop ends by the loop's deadline (5 s at least).
    if is_uint "$HTTP_DEADLINE"; then
      t0=$((HTTP_DEADLINE - $(now_s)))
      [ "$t0" -ge 5 ] || t0=5
      [ "$w" -le "$t0" ] || w="$t0"
    fi
    args+=(--max-time "$w")
  fi
  budget="$CITT_RETRY_BUDGET_S"
  if is_uint "${CITT_RETRY_BUDGET:-}" && [ "$CITT_RETRY_BUDGET" -le 600 ]; then budget="$CITT_RETRY_BUDGET"; fi
  HTTP_CAPPED=0
  if is_uint "$HTTP_DEADLINE"; then
    w=$((HTTP_DEADLINE - $(now_s)))
    [ "$w" -ge 0 ] || w=0
    if [ "$w" -lt "$budget" ]; then
      budget="$w"
      HTTP_CAPPED=1
    fi
  fi
  budget=$((budget * 1000))
  t0="$(now_s)"
  NET_RC=0
  NET_BYTES=0
  NET_REASON=""
  while :; do
    attempt=$((attempt + 1))
    : >"$HDRS"
    [ "$HTTP_RESUME" = 1 ] || : >"$out"
    pre=0
    [ "$HTTP_RESUME" != 1 ] || [ ! -f "$out" ] || pre="$(file_bytes "$out")"
    if [ "$HTTP_AUTH" != 1 ]; then
      CODE="$(curl -q ${args[@]+"${args[@]}"} "$url" 2>"$_CITT_ERR" </dev/null)"
    elif [ -n "$chunk" ]; then
      CODE="$(_chunk_bytes "$chunk" "$HTTP_CHUNK_OFF" "$HTTP_CHUNK_LEN" | curl -q --config <(_citt_cfg) ${args[@]+"${args[@]}"} "$url" 2>"$_CITT_ERR")"
    else
      CODE="$(curl -q --config <(_citt_cfg) ${args[@]+"${args[@]}"} "$url" 2>"$_CITT_ERR" <"$stdin")"
    fi
    rc=$?
    wout="$CODE"
    CODE="${wout%% *}"
    case "$wout" in *' '*) NET_BYTES="${wout##* }" ;; *) NET_BYTES=0 ;; esac
    is_uint "$NET_BYTES" || NET_BYTES=0
    [ -n "$CODE" ] || CODE=000
    # NP-1340 L4: an answer other than 200 or 206 to a resumed download (a 503 body) leaves the part file at its size before
    # the attempt; the body goes to RESP for the error mapping.
    if [ "$HTTP_RESUME" = 1 ] && [ -f "$out" ]; then
      case "$CODE" in 200 | 206) ;; *)
        if [ "$(file_bytes "$out")" -gt "$pre" ]; then
          [ "$out" = "$RESP" ] || tail -c +"$((pre + 1))" "$out" >"$RESP" 2>/dev/null
          head -c "$pre" "$out" >"$out.cut" && mv -f "$out.cut" "$out"
        fi
        ;;
      esac
    fi
    if [ "$rc" -ne 0 ] && { [ "$CODE" = 000 ] || [ "$HTTP_RESUME" != 1 ]; }; then
      CODE=000
      NET_RC="$rc"
      NET_REASON="$(sed -e 's/^curl: ([0-9]*) //' "$_CITT_ERR" | head -n1)"
      [ -n "$NET_REASON" ] || NET_REASON="curl exit $rc"
    elif [ "$CODE" != 000 ]; then
      NET_RC=0
      NET_REASON=""
    fi
    if [ "$retry" = yes ] && [ "$method" != GET ]; then
      if [ "$attempt" -lt 4 ]; then
        case "$CODE" in 000 | 5??)
          sleep "$(_retry_delay "$attempt")"
          continue
          ;;
        esac
      fi
    elif [ "$retry" = yes ]; then
      case "$CODE" in 000 | 5??)
        ra=""
        [ "$CODE" = 000 ] || { ra="$(hdr Retry-After)"; is_uint "$ra" || ra=""; }
        read -r base wait <<<"$(_retry_wait_ms "$attempt" "$ra")"
        if [ $((waited + base)) -le "$budget" ] && [ $((($(now_s) - t0) * 1000 + base)) -le "$budget" ]; then
          waited=$((waited + base))
          if [ "${CITT_TEST_MODE:-}" != 1 ]; then
            sleep "$((wait / 1000)).$(printf '%03d' $((wait % 1000)))"
          fi
          continue
        fi
        ;;
      esac
    fi
    break
  done
  RETRIED=$((attempt - 1))
  _app_host_from_answer
  HTTP_AUTH=1
  HTTP_CLIENT_HDR=1
  HTTP_RETRY=auto
  HTTP_OUT=""
  HTTP_RESUME=0
  HTTP_HEADERS=""
  HTTP_CHUNK=""
  HTTP_BODY_STDIN=0
  HTTP_MAX_TIME=""
}

# _app_host_from_answer: under an honoured CITT_API_OVERRIDE only, the dashboard host that a local gateway names in
# X-CITT-App-Host (plugin/local/gateway.py --app, TASK-602) becomes CITT_APP_HOST; a value other than
# http[s]://host[:port] is ignored. A production run never reads the header.
_app_host_from_answer() {
  [ "$CITT_OVERRIDDEN" = 1 ] || return 0
  local v
  v="$(hdr X-CITT-App-Host)"
  if printf '%s' "$v" | grep -Eq '^https?://[A-Za-z0-9.-]+(:[0-9]{1,5})?$'; then
    CITT_APP_HOST="$v"
  fi
  return 0
}

ok() { case "$CODE" in 2??) return 0 ;; esac; return 1; }

# body_field FILTER: a jq filter over the response body, raw, empty on failure.
body_field() { jq -r "$1 // empty" "$RESP" 2>/dev/null || true; }

# Context for error messages, set by commands before a call.
E_KIND=project
E_PROJECT_ID=""
E_PROJECT_LABEL=""
E_PROJECT_REF=""
E_PACKAGE=""
E_FINDING=""
E_EXPORT=""
E_EMAIL=""
E_THREAD=""
# TASK-2038: the phone name or device id of citt devices persist (E_KIND=device).
E_DEVICE=""

_retried_suffix() { [ "$RETRIED" -gt 0 ] && printf '; retried %s times' "$RETRIED"; }

# The fixed line for 403 `not_entitled` (SECURITY.md ENT-6). One body on every route, so it also
# covers a shared project whose first owner lost the entitlement (DESIGN-37 D61).
CITT_NOT_ENTITLED_LINE="this needs a Researcher, Deep Researcher or Custom plan (in a shared project, its first owner's plan); on Pay as you go, scan one Android app with citt submit PACKAGE and ask about it with citt prompt; plans: $CITT_PRICING_URL"
# `not_entitled` on a free submit (no project): what a free submit may hold.
CITT_FREE_SUBMIT_LINE="a Pay as you go account scans one Android app per submit with the rule scan; several apps, a deep scan or a prompt need a Researcher, Deep Researcher or Custom plan: $CITT_PRICING_URL"
# The fixed line for a 403 `atlas_not_enabled` on an atlas command (NP-1481, NP-1475). The backend
# gate names the atlas access and the next action; the plugin owns the line so no staff-only string,
# env var or command reaches the user (feedback-no-staff-copy-for-customers, feedback-no-dead-ends).
CITT_ATLAS_DISABLED_LINE="atlas is not enabled for this account; contact support to request access"
# TASK-1948: the line of a 403 `lists_not_enabled` whose own sentence names an internal (the list routes).
CITT_LISTS_DISABLED_LINE="lists are not enabled for this account; contact support to request access"
# NP-1908 AC-07.7 (PO-14): the fixed lines of the customer script routes: 403 `scripts_not_in_plan`, 403
# `scripts_disabled` (exit 3), 503 `scripts_paused` (exit 9), 404 `capture_scripts_off` (exit 10).
CITT_SCRIPTS_NOT_IN_PLAN_LINE="scripts are not enabled for this account; contact support to request access"
CITT_SCRIPTS_DISABLED_LINE="scripts are disabled for this account or project; contact support to have them enabled again"
CITT_SCRIPTS_PAUSED_LINE="scripts are paused on our side"
CITT_SCRIPTS_OFF_LINE="scripts are not offered on this server"

# _plan_name ID: the plan's name on the pricing page.
_plan_name() {
  case "$1" in
    research) printf 'Researcher' ;;
    deep-research) printf 'Deep Researcher' ;;
    custom) printf 'Custom' ;;
    developer) printf 'Developer' ;;
    free | "") printf 'Pay as you go' ;;
    *) printf '%s' "$1" ;;
  esac
}

# _limit_line: the 429 `usage_limit_exceeded` line from its period, counts, reset and plan.
_limit_line() {
  local period resets plan line
  period="$(body_field '.period')"
  case "$period" in
    day) period=daily ;;
    month | "") period=monthly ;;
  esac
  line="$period limit reached for $(body_field '.action'): $(body_field '.used') of $(body_field '.limit') used, this request needs $(body_field '.requested')"
  resets="$(body_field '.resets_at')"
  [ -z "$resets" ] || line="$line; resets $resets"
  plan="$(body_field '.upgrade_plan')"
  [ -z "$plan" ] || line="$line; the $(_plan_name "$plan") plan raises it: $CITT_PRICING_URL"
  printf '%s; see: citt usage' "$line"
}

# The sentences of a failed answer that has none of its own (TASK-597, Filip 2026-10-30: no host, API path, HTTP status,
# API error code or API version in a human line).
CITT_NET_LINE="the service could not be reached; check the network connection and try again"
CITT_SERVER_LINE="the server could not answer this request; try again shortly"
CITT_NO_ROUTE_LINE="this server does not offer this command yet; update the plugin, or try again later"

# plain_message TEXT [CODE]: TEXT when it names no internal (the answer's error CODE, an API path, a host or port, an
# HTTP status, a setting in capitals, a disk path, a database error), else nothing; for the reason of a refusal.
plain_message() {
  local code="${2:-$(body_field '.error')}"
  if [ -n "$code" ] && printf '%s' "$1" | grep -Fq -- "$code"; then
    return 0
  fi
  printf '%s' "$1" | grep -Eq '/api/|https?://[^ ]*(loc[a]lhost|127\.0\.0\.1|:[0-9])|loc[a]lhost|127\.0\.0\.1|HTTP ?[1-5][0-9][0-9]|status [1-5][0-9][0-9]|\([1-5][0-9][0-9]\)|server error|[A-Z][A-Z0-9]+_[A-Z0-9_]+|(^|[ (:])/(data|srv|var|tmp|home|etc|usr|opt|root)/|sqlx|postgres|SQLSTATE|relation "|panicked' \
    || printf '%s' "$1"
}

# _balance_line: the 402 `insufficient_balance` line with the top-up link on the dashboard host.
_balance_line() {
  local url
  url="$(body_field '.topup_url')"
  case "$url" in
    //*) url="$CITT_APP_HOST/settings/billing" ;;
    /*) url="$CITT_APP_HOST$url" ;;
    "$CITT_APP_HOST"/*) ;;
    *) url="$CITT_APP_HOST/settings/billing" ;;
  esac
  local m
  m="$(plain_message "$(body_field '.message')")"
  printf '%s; top up: %s; see: citt usage' "${m:-the prepaid balance does not cover this request}" "$url"
}

# fail_http: the stderr line and exit code for a failed request (DESIGN-11 "HTTP error handling").
fail_http() {
  local error message msg code
  # NP-1340 M1: a wait loop's time ran out while the service did not answer: its re-run line, exit 12.
  if [ "$HTTP_CAPPED" = 1 ] && [ -n "$WAIT_TIMEOUT_LINE" ]; then
    case "$CODE" in 000 | 5??) fail_out 12 "$WAIT_TIMEOUT_LINE" ;; esac
  fi
  error="$(body_field '.error')"
  message="$(mask_server_text "$(body_field '.message')")"
  case "$CODE" in
    000)
      msg="$(_net_line)"
      code=9
      ;;
    400)
      if [ "$error" = csv_invalid ]; then
        message="$(plain_message "$message")"
        msg="CSV rejected${message:+: $message}; the file needs a package_id, play_store_url or app_store_url column (Google Play and Apple App Store headers are accepted)"
      else
        local unknown
        unknown="$(body_field '(.unknown_apps // []) | map(tostring) | join(", ") | select(. != "")')"
        # NP-1358 QA round 2 R2-7: a masked command (citt inbox, citt mailbox) prints no listed value: the Inbox routes send none,
        # and a value the server sent back could hold a number or a code
        [ -z "${CITT_MASK_JQ:-}" ] || unknown=""
        # EPIC-18: a 400 `invalid_feedback` holds its reason in `detail`.
        [ -n "$message" ] || message="$(mask_server_text "$(body_field '.detail | strings')")"
        message="$(plain_message "$message")"
        if [ -n "$message" ]; then
          msg="request rejected: $message${unknown:+: $unknown}"
        elif [ -n "$unknown" ]; then
          msg="request rejected: unknown apps: $unknown"
        else
          msg="the server refused this request; check the arguments of the command"
        fi
      fi
      code=7
      ;;
    401)
      msg="not signed in or the token expired; run: citt auth"
      code=3
      ;;
    402)
      msg="$(_balance_line)"
      code=6
      ;;
    403)
      if [ "$error" = not_entitled ] && [ "$E_KIND" = free_submit ]; then
        msg="$CITT_FREE_SUBMIT_LINE"
      elif [ "$error" = not_entitled ]; then
        msg="$CITT_NOT_ENTITLED_LINE"
      elif [ "$error" = atlas_not_enabled ]; then
        msg="$CITT_ATLAS_DISABLED_LINE"
      elif [ "$error" = lists_not_enabled ]; then
        msg="$(plain_message "$message")"
        msg="${msg:-$CITT_LISTS_DISABLED_LINE}"
      elif [ "$error" = scripts_not_in_plan ]; then
        msg="$CITT_SCRIPTS_NOT_IN_PLAN_LINE"
      elif [ "$error" = scripts_disabled ]; then
        msg="$CITT_SCRIPTS_DISABLED_LINE"
      else
        msg="$(plain_message "$message")"
        msg="${msg:-this account cannot do this}"
        [ -z "$(body_field '.upgrade_plan')" ] || msg="$msg; plans: $CITT_PRICING_URL"
      fi
      code=3
      ;;
    404 | 405)
      if [ -z "$error" ]; then
        msg="$CITT_NO_ROUTE_LINE"
        code=10
      elif [ "$error" = capture_scripts_off ]; then
        msg="$CITT_SCRIPTS_OFF_LINE"
        code=10
      else
        case "$E_KIND" in
          app) msg="$E_PACKAGE is not in project \"$E_PROJECT_LABEL\"" ;;
          finding) msg="finding $E_FINDING not found in your projects" ;;
          export) msg="export $E_EXPORT not found" ;;
          owner) msg="$E_EMAIL is not an owner of project \"$E_PROJECT_LABEL\"" ;;
          thread) msg="thread $E_THREAD not found among your prompt threads" ;;
          upload) msg="the upload or project of this target is not among yours" ;;
          device) msg="phone $E_DEVICE not found among the lab phones open to you (list them: ${CITT_CMD%% *} devices)" ;;
          *) msg="project $E_PROJECT_ID not found, or you are not an owner" ;;
        esac
        code=4
      fi
      ;;
    409)
      case "$error" in
        ambiguous_project)
          local ids
          ids="$(body_field '(.project_ids // []) | map(tostring) | join(", ")')"
          if [ -n "$E_PROJECT_LABEL" ]; then
            msg="several projects named \"$E_PROJECT_LABEL\": ids $ids; re-run with --project-id"
          else
            msg="several projects named differently hold these findings: ids $ids; re-run with --project-id"
          fi
          ;;
        last_owner)
          msg="$E_EMAIL is the only owner of \"$E_PROJECT_LABEL\" and cannot be removed; add another owner first"
          ;;
        not_ready)
          msg="$E_PACKAGE has no finished scan yet (status: $(body_field '.app_status')); run: citt status${E_PROJECT_REF:+ $E_PROJECT_REF} --wait"
          ;;
        root_detected)
          # NP-1535: this version of the app refused to run on a lab phone; the API's sentence and its next action as they are
          msg="$(plain_message "$message")"
          local next
          next="$(mask_server_text "$(body_field '.next_action // .next // empty')")"
          msg="${msg:-This version of the app refuses to run on our lab phones, so it cannot be booked.}${next:+ $next}"
          # fix round 1 F4: an app with no stored build reopens at `offered_again_at`; the API's UTC time prints in local time
          local again e utc
          again="$(body_field '.offered_again_at // empty')"
          if [ -n "$again" ]; then
            e="$(jq -rn --arg t "$again" "$JQ_TS"' $t | ts | floor' 2>/dev/null)"
            if [ -n "$e" ] && [ "$e" != 0 ]; then
              utc="$(TZ=UTC date -d "@$e" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || TZ=UTC date -r "$e" '+%Y-%m-%d %H:%M UTC')"
              msg="${msg//"$utc"/"$(local_time "$e")"}"
            fi
          fi
          ;;
        *)
          msg="$(plain_message "$message")"
          msg="${msg:+conflict: $msg}"
          msg="${msg:-the request conflicts with the current state on the server; check it and try again}"
          ;;
      esac
      code=5
      ;;
    422)
      if [ "$(body_field '.error.code | strings')" = too_broad ] || [ "$error" = too_broad ]; then
        # TASK-2055: an Atlas cohort count or preview that cannot finish in its time limit: the reason and the next action as the
        # service wrote them (Atlas errors are nested: {"error":{"code","message"}})
        msg="$(plain_message "$(mask_server_text "$(body_field '.error.message | strings')")")"
        [ -n "$msg" ] || msg="$(plain_message "$message")"
      fi
      msg="${msg:-this action is not available on this server}"
      code=7
      ;;
    429)
      if [ "$E_KIND" = feedback ]; then
        msg="the daily feedback limit is reached (20 per account in 24 hours); send it again later"
      elif [ "$error" = upload_rate_limit ]; then
        # NP-1920: the hourly upload cap of POST /uploads (script bundles too), not a usage limit of the plan
        local _ra _pm
        _ra="$(body_field '.retry_after')"
        _pm="$(plain_message "$message")"
        msg="upload limit reached: ${_pm:-too many uploads created this hour}"
        case "$_ra" in
          '' | *[!0-9]*) msg="$msg; try again later" ;;
          *)
            # NP-1948: 1 minute, N minutes
            _pm=$(((_ra + 59) / 60))
            if [ "$_pm" -eq 1 ]; then msg="$msg; try again in 1 minute"; else msg="$msg; try again in $_pm minutes"; fi
            ;;
        esac
      else
        msg="$(_limit_line)"
      fi
      code=6
      ;;
    502)
      if [ "$error" = legacy_unavailable ]; then
        msg="the sign-in service is unavailable; try again shortly"
      else
        msg="$CITT_SERVER_LINE"
      fi
      code=8
      ;;
    5??)
      # NP-1340: nginx answers 503 service_restarting while the service restarts (a deploy).
      code=8
      if [ "$CODE" = 503 ] && [ "$error" = service_restarting ]; then
        msg="the service is restarting; try again in a minute"
      elif [ "$CODE" = 503 ] && [ "$error" = scripts_paused ]; then
        # NP-1908 AC-07.7: the pause reason and time of the service's sentence, when it names no internal.
        message="$(plain_message "$message")"
        msg="$CITT_SCRIPTS_PAUSED_LINE${message:+: $message} Try again after that time."
        [ -n "$message" ] || msg="$CITT_SCRIPTS_PAUSED_LINE; try again later"
        code=9
      else
        msg="$CITT_SERVER_LINE"
      fi
      ;;
    *)
      msg="$CITT_SERVER_LINE"
      code=1
      ;;
  esac
  fail_out "$code" "$msg"
}

# mask_server_text TEXT: TEXT from a server answer, through CITT_MASK_JQ's `mask_message` when a command set it (NP-924 QA round 3
# R3-3: citt inbox and citt mailbox, whose answers can hold codes, links and numbers), else unchanged. The text reaches jq on
# stdin, never as an argument.
mask_server_text() {
  if [ -n "${CITT_MASK_JQ:-}" ] && [ -n "$1" ]; then
    printf '%s' "$1" | jq -Rrs "$CITT_MASK_JQ"'mask_message'
  else
    printf '%s' "$1"
  fi
}

# fail_out CODE MESSAGE: the stderr line and, with --json, the response body (or a built error
# document) with http_status and MESSAGE as its message (the API code stays in error), then exit CODE.
fail_out() {
  local code="$1" msg="$2"
  err "$CITT_CMD: $msg"
  if [ "$CITT_JSON" = 1 ]; then
    if [ -n "${CITT_MASK_JQ:-}" ] && jq -e 'type == "object"' "$RESP" >/dev/null 2>&1; then
      # NP-924 QA round 3 R3-3: the error code and the masked message only, none of the body's other fields; NP-1368 (I-2): a code
      # of [a-z_] only, so no digit of a number or code reaches stdout through it
      jq -c --argjson s "${CODE#0}" --arg m "$msg" \
        '{error: ((.error | strings | select(test("^[a-z_]{1,64}$"))) // "http_error"), message: $m,
          http_status: (if $s == 0 then null else $s end)}' "$RESP"
    elif jq -e 'type == "object"' "$RESP" >/dev/null 2>&1; then
      jq -c --argjson s "${CODE#0}" --arg m "$msg" \
        '. + {http_status: (if $s == 0 then null else $s end)} | .message = $m | .error = (.error // "http_error")' "$RESP"
    else
      jq -nc --arg m "$msg" --arg c "$CODE" --argjson rc "${NET_RC:-0}" --argjson n "${RETRIED:-0}" \
        '{error: (if $c == "000" then "network" else "http_error" end), message: $m,
          http_status: (if $c == "000" then null else ($c | tonumber) end)}
         + (if $c == "000" then {curl_exit: $rc, retries: $n} else {} end)'
    fi
  fi
  exit "$code"
}

# call METHOD PATH [BODY_FILE]: http, then fail_http unless 2xx.
call() {
  http "$@"
  ok || fail_http
}

# urlenc STRING: percent-encoded for a path segment or query value.
urlenc() { jq -rn --arg s "$1" '$s | @uri'; }

# query K V [K V...]: "?k=v&..." for the non-empty values.
query() {
  local q="" k v
  while [ $# -ge 2 ]; do
    k="$1"
    v="$2"
    shift 2
    [ -n "$v" ] || continue
    q="$q${q:+&}$k=$(urlenc "$v")"
  done
  [ -n "$q" ] && printf '?%s' "$q"
}

# --- arguments -------------------------------------------------------------

# need_value FLAG COUNT: a flag's value is present.
need_value() { [ "$2" -ge 2 ] || usage_error "$1 needs a value"; }

is_uint() { case "$1" in '' | *[!0-9]*) return 1 ;; esac; return 0; }

# shq WORD: WORD as a shell word for a printed command.
shq() {
  case "$1" in
    '' | *[!A-Za-z0-9._/:@,+=%-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}

# --- project resolution ----------------------------------------------------

OPT_PROJECT=""
OPT_PROJECT_ID=""
PROJECT_ID=""
PROJECT_NAME=""

# take_project_flag ARGS...: consumes --project/--project-id; returns the number of words used
# (0 when the first word is neither).
take_project_flag() {
  case "$1" in
    --project)
      need_value "$1" $#
      OPT_PROJECT="$2"
      return 2
      ;;
    --project=*)
      OPT_PROJECT="${1#--project=}"
      return 1
      ;;
    --project-id)
      need_value "$1" $#
      OPT_PROJECT_ID="$2"
      return 2
      ;;
    --project-id=*)
      OPT_PROJECT_ID="${1#--project-id=}"
      return 1
      ;;
  esac
  return 0
}

# check_project_flags [optional]: exactly one of --project and --project-id.
check_project_flags() {
  if [ -n "$OPT_PROJECT" ] && [ -n "$OPT_PROJECT_ID" ]; then
    usage_error "use --project NAME or --project-id N, not both"
  fi
  if [ -z "$OPT_PROJECT" ] && [ -z "$OPT_PROJECT_ID" ] && [ "${1:-}" != optional ]; then
    usage_error "give --project NAME or --project-id N"
  fi
  if [ -n "$OPT_PROJECT_ID" ] && ! is_uint "$OPT_PROJECT_ID"; then
    usage_error "--project-id needs a number, got: $OPT_PROJECT_ID"
  fi
}

# The flag as the user gave it, for printed commands; empty for the free project (D217).
project_ref() {
  if [ "${FREE_PROJECT:-0}" = 1 ]; then
    return 0
  elif [ -n "$OPT_PROJECT_ID" ]; then
    printf -- '--project-id %s' "$OPT_PROJECT_ID"
  else
    printf -- '--project %s' "$(shq "$OPT_PROJECT")"
  fi
}

# project_arg: " <project_ref>", or empty for the free project; for printed commands.
project_arg() {
  local r
  r="$(project_ref)"
  [ -z "$r" ] || printf ' %s' "$r"
}

# free_account: GET /me; true for an account without `research`, whose FREE_PROJECT_ID is set
# (empty before its first free scan). An account with `research` gets the usage error.
free_account() {
  call GET "$CITT_V1/me"
  if jq -e '(.entitlements // []) | index("research")' "$RESP" >/dev/null 2>&1; then
    usage_error "give --project NAME or --project-id N"
  fi
  FREE_PROJECT_ID="$(jq -r '.free_scans_project_id // empty' "$RESP" 2>/dev/null)" \
    || die 1 "unexpected response from the server"
}

# resolve_project: sets PROJECT_ID and PROJECT_NAME (empty with --project-id). Without a flag,
# the free project of an account without `research` (D217).
resolve_project() {
  if [ -z "$OPT_PROJECT" ] && [ -z "$OPT_PROJECT_ID" ]; then
    free_account
    [ -n "$FREE_PROJECT_ID" ] || die 4 "no free scans yet; start one: citt submit PACKAGE"
    FREE_PROJECT=1
    PROJECT_ID="$FREE_PROJECT_ID"
    PROJECT_NAME="Free scans"
    E_PROJECT_REF=""
    E_PROJECT_ID="$PROJECT_ID"
    E_PROJECT_LABEL="$PROJECT_NAME"
    return 0
  fi
  E_PROJECT_REF="$(project_ref)"
  if [ -n "$OPT_PROJECT_ID" ]; then
    PROJECT_ID="$OPT_PROJECT_ID"
    PROJECT_NAME=""
  else
    local ids n
    call GET "$CITT_V1/projects"
    ids="$(jq -r --arg n "$OPT_PROJECT" '[.projects[] | select(.name == $n) | .project_id] | sort | map(tostring) | join(", ")' "$RESP")" \
      || die 1 "unexpected response from the server"
    n="$(printf '%s' "$ids" | awk -F', ' 'NF { print NF }')"
    case "${n:-0}" in
      0) die 4 "no project named \"$OPT_PROJECT\" among your projects" ;;
      1) ;;
      *) die 5 "several projects named \"$OPT_PROJECT\": ids $ids; re-run with --project-id" ;;
    esac
    PROJECT_ID="$ids"
    PROJECT_NAME="$OPT_PROJECT"
  fi
  E_PROJECT_ID="$PROJECT_ID"
  E_PROJECT_LABEL="${PROJECT_NAME:-$PROJECT_ID}"
}

# --- polling ---------------------------------------------------------------

# wait_deadline TIMEOUT_S LINE: the GETs of a wait loop retry at most until TIMEOUT_S from now, then exit 12 with LINE
# (NP-1340 M1); wait_done clears it.
wait_deadline() {
  HTTP_DEADLINE=$(($(now_s) + $1))
  WAIT_TIMEOUT_LINE="$2"
}
wait_done() {
  HTTP_DEADLINE=""
  WAIT_TIMEOUT_LINE=""
  HTTP_CAPPED=0
}

# poll_sleep SECONDS [MAX]: the response's poll_after_seconds (or 15); CITT_POLL_INTERVAL in test
# mode; at most MAX seconds when given (the time left before a --timeout).
poll_sleep() {
  local s="${1:-}" max="${2:-}"
  if [ "${CITT_TEST_MODE:-}" = "1" ] && [ -n "${CITT_POLL_INTERVAL:-}" ]; then
    s="$CITT_POLL_INTERVAL"
  fi
  is_uint "$s" || s=15
  if is_uint "$max" && [ "$s" -gt "$max" ]; then s="$max"; fi
  [ "$s" -gt 0 ] && sleep "$s"
  return 0
}

now_s() { date +%s; }

# --- output ----------------------------------------------------------------

# table: a JSON array of rows (arrays, header first) on stdin to aligned text, columns padded to
# the widest cell plus 2 characters, the last column unpadded. Widths count characters.
table() {
  jq -r '
    def pad($w): . + ([range(0; $w - length)] | map(" ") | join(""));
    map(map(if . == null then "-" else tostring end)) as $r
    | ($r[0] | length) as $n
    | [range(0; $n) as $i | ($r | map(.[$i] | length) | max)] as $w
    | $r[] | . as $row | [range(0; $n) as $i | ($row[$i] // "") | if $i == $n - 1 then . else pad($w[$i] + 2) end]
    | join("") | sub(" +$"; "")'
}

# CSV cell and row helpers for jq (RFC 4180: quote only when needed).
JQ_CSV='def cell: if . == null then "" elif type == "string" and test("^[=+@-]") then "'"'"'" + . else tostring end
  | if test("[,\"\r\n]") then "\"" + gsub("\""; "\"\"") + "\"" else . end;
  def csvrow: map(cell) | join(",");'

# --- local times -----------------------------------------------------------

# Times print in the machine's time zone with its abbreviation (DESIGN-native-and-tasks D12):
# `2026-10-14 14:02 CDT`; --json keeps the API's ISO UTC strings.
# jq's strflocaltime prints the standard-time abbreviation in summer (jq 1.7), so `date` formats.

# JQ_TS: `ts`, epoch seconds of an API time (fractional seconds, `Z` or `+00:00`); 0 for null.
JQ_TS='def ts: if . == null or . == "" then 0 else
  (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) end;'

# local_time EPOCH: the local date and time with the zone abbreviation.
local_time() {
  date -d "@$1" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || date -r "$1" '+%Y-%m-%d %H:%M %Z'
}

# local_times FILE: a JSON object mapping every API time string in FILE to its local_time, for jq's
# `$L` (with JQ_LT).
local_times() {
  local iso e
  jq -r "$JQ_TS"' [.. | strings | select(test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}"))] | unique[]
    | "\(.)\t\(ts | floor)"' "$1" 2>/dev/null | while IFS=$'\t' read -r iso e; do
    jq -nc --arg k "$iso" --arg v "$(local_time "$e")" '{($k): $v}'
  done | jq -sc 'add // {}'
}

# JQ_LT: `lt`, an API time as local_time through $L; "-" for null. `dur`, seconds as 45s, 12m, 1h 05m, 2d 3h.
# shellcheck disable=SC2016
JQ_LT="$JQ_TS"'
def lt: if . == null then "-" else ($L[.] // .) end;
def dur: (. | floor) as $s
  | if $s < 60 then "\($s)s" elif $s < 3600 then "\($s / 60 | floor)m"
    elif $s < 86400 then "\($s / 3600 | floor)h \($s % 3600 / 60 | floor | tostring | if length < 2 then "0" + . else . end)m"
    else "\($s / 86400 | floor)d \($s % 86400 / 3600 | floor)h" end;'

# --- project apps ----------------------------------------------------------

# resolve_app PACKAGE PLATFORM: sets APP_ID, APP_PLATFORM and APP_PACKAGE, the project app of
# PACKAGE in PROJECT_ID (resolve_project first). PLATFORM empty: either platform, when only one
# has the package.
APP_ID=""
APP_PLATFORM=""
APP_PACKAGE=""
resolve_app() {
  local pkg="$1" platform="$2" rows n
  E_KIND=project
  call GET "$CITT_V1/projects/$PROJECT_ID/apps$(query q "$pkg")"
  # Rows of the package, newest first (a package can be in the project more than once, e.g. re-added builds).
  rows="$(jq -c --arg p "$pkg" --arg pl "$platform" \
    '[.apps[]? | select(.package_id == $p and ($pl == "" or .platform == $pl)) | {project_app_id, platform, added_at: (.added_at // "")}]
     | sort_by([.added_at, .project_app_id]) | reverse' "$RESP" 2>/dev/null)" \
    || die 1 "unexpected response from the server"
  n="$(jq 'length' <<<"$rows")"
  case "$n" in
    0) die 4 "$pkg${platform:+ ($platform)} is not in project \"${PROJECT_NAME:-$PROJECT_ID}\"; add it: citt submit$(project_arg) $pkg" ;;
  esac
  # Both platforms, and none chosen: ask which.
  if [ "$(jq '[.[].platform] | unique | length' <<<"$rows")" -gt 1 ]; then
    usage_error "$pkg is in the project for android and ios; give --platform android or --platform ios"
  fi
  # Several rows of one platform: the newest one.
  if [ "$n" -gt 1 ]; then
    err "${CITT_CMD:-citt}: $pkg is in the project $n times ($(jq -r 'map(.project_app_id | tostring) | join(", ")' <<<"$rows")); using the newest, project app $(jq -r '.[0].project_app_id' <<<"$rows")"
  fi
  APP_ID="$(jq -r '.[0].project_app_id' <<<"$rows")"
  APP_PLATFORM="$(jq -r '.[0].platform' <<<"$rows")"
  APP_PACKAGE="$pkg"
  E_KIND=app
  E_PACKAGE="$pkg"
}

# project_flag_or_id: --project given a number is the project id (as `citt capture-*` take it).
project_flag_or_id() {
  if [ -n "$OPT_PROJECT" ] && [ -z "$OPT_PROJECT_ID" ] && is_uint "$OPT_PROJECT"; then
    OPT_PROJECT_ID="$OPT_PROJECT"
    OPT_PROJECT=""
  fi
  check_project_flags optional
}

# app_url HREF: a dashboard path as a full URL on the app host.
app_url() {
  case "$1" in
    http://* | https://*) printf '%s' "$1" ;;
    /*) printf '%s%s' "$CITT_APP_HOST" "$1" ;;
    *) printf '%s/%s' "$CITT_APP_HOST" "$1" ;;
  esac
}

# JQ_NEXT: `next_line`, a NextAction ({label, href, method}) as words: a POST to start native code
# is the citt native command; another POST is the API call; a page is its URL on the app host.
# shellcheck disable=SC2016
JQ_NEXT='def next_line($host): if . == null then null
  elif .method == "POST" and ((.href // "") | test("^/project-apps/[0-9]+/native-code$")) then
    "\(.label): citt native \(.href | capture("/project-apps/(?<id>[0-9]+)/").id)"
  elif .method == "POST" then "\(.label): POST /api/research/v1\(.href | sub("^/api/research/v1"; ""))"
  elif (.href // "") == "" then .label
  elif (.href | test("^https?://")) then "\(.label): \(.href)"
  else "\(.label): \($host)\(.href)" end;'

# CF-W12: what --tracking changes; printed by capture-options and capture-start --help, and stated in docs/reference.md.
# shellcheck disable=SC2016 # the backticks are literal Markdown, not command substitution
CITT_TRACKING_NOTE='`--tracking` is the answer the bot gives to consent and tracking prompts inside the app: `refuse` taps reject or turns every toggle off, and a prompt with no refusal option is accepted and recorded as `consent_no_refuse_option`. Without `--reset-gaid`, CITT changes no ad setting on the phone: the advertising ID, ad personalisation and other system ad settings stay as they are, as for a user who answers the app'\''s prompts only. `--reset-gaid` gives the phone a new advertising ID before the first session.'
