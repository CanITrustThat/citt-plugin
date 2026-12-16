#!/usr/bin/env bash
# lib/cmd-credentials.sh: citt credentials add|list|replace|delete (TASK-2054): the sign-in values a capture session may type
# (GET and POST /credentials, PUT and DELETE /credentials/{name}).
# Value isolation: a value is read from the hidden prompt, from stdin or from the variable of --from-env into a mode-600 file of
# the private temp folder (removed at exit), is sealed there with openssl, and leaves the machine sealed only. It is never a
# command argument (of this script or of a command it runs), never printed, and never in a request.
# Sealing: SHA-256 of (seal context of the account, 0x00, name), then the value, RSA-OAEP (SHA-256 for the hash and for MGF1)
# with the public key beside this file, base64 on one line. Only the lab phone that runs a session of the account opens it.
# shellcheck shell=bash

CRED_MAX_BYTES=400
CRED_NAME_MAX=100
# RSA-4096: 512 bytes, 684 base64 characters.
CRED_SEALED_CHARS=684
CRED_WAYS="type it at the hidden prompt (run the command in your own terminal), pipe it on stdin, or name an environment variable that holds it with --from-env VAR"
CRED_VALUE=""
CRED_CTX=""
CRED_STTY=""

# _cred_key_file: the public key the value is sealed with: the file beside this library. CITT_CREDENTIAL_PUBLIC_KEY names
# another one only with CITT_TEST_MODE=1 and an overridden host (CITT_OVERRIDDEN), so a production run seals with the shipped key.
_cred_key_file() {
  if [ "${CITT_TEST_MODE:-}" = 1 ] && [ "$CITT_OVERRIDDEN" = 1 ] && [ -n "${CITT_CREDENTIAL_PUBLIC_KEY:-}" ]; then
    printf '%s' "$CITT_CREDENTIAL_PUBLIC_KEY"
  else
    printf '%s' "$CITT_LIB/customer-credentials-public-key.pem"
  fi
}

_cred_require_openssl() {
  command -v openssl >/dev/null 2>&1 || {
    err "citt: openssl is required (brew install openssl@3, or apt install openssl)"
    exit 1
  }
}

# _cred_key_id: the first 16 hex characters of the SHA-256 of the public key in DER form.
_cred_key_id() {
  local der id
  der="$(tmpfile cred_key.der)"
  openssl pkey -pubin -in "$(_cred_key_file)" -outform DER -out "$der" 2>/dev/null || : >"$der"
  id=""
  [ ! -s "$der" ] || id="$(sha256_of "$der" | cut -c1-16)"
  [[ "$id" =~ ^[0-9a-f]{16}$ ]] || die 1 "the public key of the plugin could not be read with this openssl ($(_cred_openssl_version)); install the plugin again, or put an OpenSSL 3 openssl first on PATH"
  printf '%s' "$id"
}

_cred_openssl_version() { openssl version 2>/dev/null | head -n 1 || true; }

# _cred_name NAME: a name has 1 to 100 characters; the service checks the rest.
_cred_name() {
  [ -n "$1" ] || usage_error "give the name of the credential, such as NETFLIX_PASSWORD"
  [ "$(jq -rn --arg n "$1" '$n | length')" -le "$CRED_NAME_MAX" ] || usage_error "a name has 1 to $CRED_NAME_MAX characters"
}

# _cred_read_value NAME VAR: the value in the file CRED_VALUE, from the variable VAR, else from the hidden prompt when stdin is
# a terminal, else from stdin (one line break at its end is dropped). 1 to 400 bytes, checked before any request.
_cred_read_value() {
  local name="$1" var="$2" n typed=""
  CRED_VALUE="$(tmpfile cred_value)"
  if [ -n "$var" ]; then
    [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || usage_error "--from-env takes the name of an environment variable, such as NETFLIX_PASSWORD"
    [ -n "${!var:-}" ] || usage_error "the environment variable $var is not set or is empty; a value has 1 to $CRED_MAX_BYTES bytes"
    # printf is a builtin: the value is on no command line
    printf '%s' "${!var}" >"$CRED_VALUE"
  elif [ -t 0 ]; then
    # Echo is off before the prompt is printed, so a value typed or pasted at once is not shown; Ctrl-C at the prompt leaves
    # the terminal as it was.
    CRED_STTY="$(stty -g 2>/dev/null || true)"
    trap '[ -z "$CRED_STTY" ] || stty "$CRED_STTY" 2>/dev/null; printf "\n" >&2; exit 130' INT TERM
    stty -echo 2>/dev/null || true
    printf 'Value of %s (hidden, then Enter): ' "$name" >&2
    IFS= read -rs typed || true
    [ -z "$CRED_STTY" ] || stty "$CRED_STTY" 2>/dev/null || true
    trap - INT TERM
    printf '\n' >&2
    printf '%s' "$typed" >"$CRED_VALUE"
    typed=""
  else
    # 3 bytes over the limit are enough to refuse; the rest of stdin is never read
    head -c $((CRED_MAX_BYTES + 3)) >"$CRED_VALUE"
    n="$(file_bytes "$CRED_VALUE")"
    if [ "$n" -gt 0 ] && [ "$(tail -c 1 "$CRED_VALUE" | od -An -tx1 | tr -d ' \n')" = 0a ]; then
      head -c $((n - 1)) "$CRED_VALUE" >"$CRED_VALUE.cut" && mv -f "$CRED_VALUE.cut" "$CRED_VALUE"
    fi
  fi
  n="$(file_bytes "$CRED_VALUE")"
  [ "$n" -gt 0 ] || usage_error "the value is empty; a value has 1 to $CRED_MAX_BYTES bytes. To give it: $CRED_WAYS"
  [ "$n" -le "$CRED_MAX_BYTES" ] || usage_error "the value is over $CRED_MAX_BYTES bytes; a value has 1 to $CRED_MAX_BYTES bytes"
}

# _cred_context: GET /credentials; CRED_CTX is the seal context of the account.
_cred_context() {
  call GET "$CITT_V1/credentials"
  CRED_CTX="$(jq -r '.seal_context | if type == "number" then tostring else strings end' "$RESP" 2>/dev/null)"
  [ -n "$CRED_CTX" ] || die 1 "unexpected response from the server"
}

# _cred_seal NAME OUT: the value of CRED_VALUE sealed for NAME into the file OUT. The plaintext passes through pipes only.
_cred_seal() {
  local name="$1" out="$2" key rc
  key="$(_cred_key_file)"
  {
    { printf '%s' "$CRED_CTX"; printf '\0'; printf '%s' "$name"; } | openssl dgst -sha256 -binary
    cat "$CRED_VALUE"
  } | openssl pkeyutl -encrypt -pubin -inkey "$key" -pkeyopt rsa_padding_mode:oaep -pkeyopt rsa_oaep_md:sha256 \
    -pkeyopt rsa_mgf1_md:sha256 2>"$_CITT_ERR" | openssl base64 -A >"$out" 2>/dev/null
  rc="${PIPESTATUS[1]}"
  if [ "$rc" != 0 ] || [ "$(file_bytes "$out")" != "$CRED_SEALED_CHARS" ] || ! grep -Eq '^[A-Za-z0-9+/]+=*$' "$out"; then
    : >"$out"
    # shellcheck disable=SC2016
    die 1 "this openssl ($(_cred_openssl_version)) could not seal the value: it needs RSA-OAEP with SHA-256 (openssl pkeyutl with rsa_oaep_md), which the LibreSSL openssl of macOS may lack. Put an OpenSSL 3 openssl first on PATH and run the command again; on macOS: brew install openssl@3, then PATH=\"\$(brew --prefix openssl@3)/bin:\$PATH\". Nothing was saved"
  fi
}

# _cred_not_found NAME: a 404 with an error code on PUT or DELETE.
_cred_not_found() {
  [ "$CODE" = 404 ] && [ -n "$(body_field '.error')" ] || return 0
  fail_out 4 "no credential named $1; list yours with: citt credentials list; add it with: citt credentials add $(shq "$1")"
}

# _cred_save add|replace ARGS...
_cred_save() {
  local action="$1" name="" have_name=0 desc="" have_desc=0 var="" opt
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --description)
        need_value "$1" $#
        desc="$2"
        have_desc=1
        shift
        ;;
      --from-env)
        need_value "$1" $#
        var="$2"
        shift
        ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_credentials
        exit 0
        ;;
      -?*)
        # the option's name only: text after = may be a value typed by mistake
        opt="${1%%=*}"
        usage_error "unknown option $opt; the value is never a command argument. To give it: $CRED_WAYS"
        ;;
      *)
        [ "$have_name" = 0 ] || usage_error "one name at a time, and the value is never a command argument. To give it: $CRED_WAYS"
        name="$1"
        have_name=1
        ;;
    esac
    shift
  done
  [ "$have_name" = 1 ] || usage_error "give the name of the credential: citt credentials $action NAME"
  _cred_name "$name"
  _cred_require_openssl
  need_auth
  _cred_read_value "$name" "$var"
  local kid sealed body
  kid="$(_cred_key_id)" || exit $?
  _cred_context
  sealed="$(tmpfile cred_sealed)"
  _cred_seal "$name" "$sealed"
  body="$(tmpfile cred_body)"
  jq -nc --arg n "$name" --arg d "$desc" --arg hd "$have_desc" --arg k "$kid" --arg a "$action" --rawfile s "$sealed" \
    '(if $a == "add" then {name: $n} else {} end) + (if $hd == "1" then {description: $d} else {} end) + {sealed: $s, key_id: $k}' >"$body"
  if [ "$action" = add ]; then
    http POST "$CITT_V1/credentials" "$body"
    if [ "$CODE" = 409 ] && [ "$(body_field '.error')" = credential_exists ]; then
      fail_out 5 "a credential named $name exists; replace its value with: citt credentials replace $(shq "$name")"
    fi
  else
    http PUT "$CITT_V1/credentials/$(urlenc "$name")" "$body"
    _cred_not_found "$name"
  fi
  ok || fail_http
  if [ "$CITT_JSON" = 1 ]; then
    jq -nc --arg n "$name" --arg a "$action" '{name: $n, action: (if $a == "add" then "added" else "replaced" end)}'
    return 0
  fi
  if [ "$action" = add ]; then
    printf 'Saved %s. The value is stored sealed and is shown nowhere again; to change it: citt credentials replace %s\n' "$name" "$(shq "$name")"
    printf 'Use it in a session: citt capture-start APP --project NAME --duration 30m --state CA --goal TEXT --credential %s --credential-instruction "where to type it"\n' "$(shq "$name")"
  else
    printf 'Replaced the value of %s. Sessions that start after this get the new value.\n' "$name"
  fi
}

_cred_list() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_credentials
        exit 0
        ;;
      *) usage_error "citt credentials list takes no argument other than --json, got: ${1%%=*}" ;;
    esac
    shift
  done
  need_auth
  call GET "$CITT_V1/credentials"
  jq -e '(.items | type) == "array"' "$RESP" >/dev/null 2>&1 || die 1 "unexpected response from the server"
  # the named fields only: no other field of the answer is printed
  if [ "$CITT_JSON" = 1 ]; then
    jq -c '{items: [.items[] | {name, description, created_at, replaced_at, last_used_at}]}' "$RESP"
    return 0
  fi
  if [ "$(jq '.items | length' "$RESP")" = 0 ]; then
    printf 'No credentials saved. Add one with: citt credentials add NAME\n'
    return 0
  fi
  local lt
  lt="$(local_times "$RESP")"
  jq -c --argjson L "$lt" "$JQ_LT"'
    def one: if . == null or . == "" then "-" else gsub("[\\s]+"; " ") end;
    [["NAME", "DESCRIPTION", "ADDED", "REPLACED", "LAST SESSION"]]
    + [.items[] | [(.name | one), (.description | one), (.created_at | lt), (.replaced_at | lt), (.last_used_at | lt)]]' "$RESP" | table
}

_cred_delete() {
  local name="" have_name=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_credentials
        exit 0
        ;;
      -?*) usage_error "unknown option ${1%%=*}" ;;
      *)
        [ "$have_name" = 0 ] || usage_error "one name at a time"
        name="$1"
        have_name=1
        ;;
    esac
    shift
  done
  [ "$have_name" = 1 ] || usage_error "give the name of the credential: citt credentials delete NAME"
  _cred_name "$name"
  need_auth
  http DELETE "$CITT_V1/credentials/$(urlenc "$name")"
  _cred_not_found "$name"
  ok || fail_http
  if [ "$CITT_JSON" = 1 ]; then
    jq -nc --arg n "$name" '{name: $n, action: "deleted"}'
    return 0
  fi
  printf 'Deleted %s. A session that is running keeps it until it ends; a session that starts after this does not get it.\n' "$name"
}

cmd_credentials() {
  local sub="${1:-list}"
  [ $# -eq 0 ] || shift
  case "$sub" in
    add | replace) _cred_save "$sub" "$@" ;;
    list) _cred_list "$@" ;;
    delete) _cred_delete "$@" ;;
    --json) _cred_list --json "$@" ;;
    --help | -h)
      help_credentials
      exit 0
      ;;
    *) usage_error "unknown subcommand ${sub%%=*}; use add, list, replace or delete (citt credentials --help)" ;;
  esac
}
