#!/usr/bin/env bash
# lib/cmd-devices.sh: citt devices and citt devices persist (TASK-2038, TASK-2026 child P2). The list is GET /capture-devices
# with the persistent state and the exit pin of each phone the caller owns (plan TASK-2027 2.7); the switch is
# POST /capture-devices/{device_id}/persist or /unpersist with {"reason"} (plan 2.2). --json prints each body unchanged.
# shellcheck shell=bash disable=SC2016,SC2034

# jq: the words of a phone's persistent state, its exit pin and its owed cleanup. Needs JQ_LT and $L. A null part prints
# nothing.
DEV_JQ='
def who: if (.by_name | type) == "string" and .by_name != "" then .by_name elif .by == "staff" then "staff" else "the owner" end;
def pin_words: [([.country, .state] | map(strings | select(. != "")) | join(" ")),
    ([.server, .address] | map(strings | select(. != "")) | join(" "))] | map(select(. != "")) | join(", ");
def persistent_line: "persistent since \(.since | lt), switched on by \(who): \(.reason)";
def cleanup_words: "the cleanup owed since \(.owed_at | lt) removes the kept apps, clears Chrome and drops the exit pin before the phone'"'"'s next run";
def state_cell: if .owned != true then "-" elif (.persistent | type) == "object" then "since \(.persistent.since | lt)"
  elif (.persistent_cleanup | type) == "object" then "no, cleanup owed" else "no" end;'

cmd_devices() {
  local sub=""
  if [ "${1:-}" = persist ]; then
    sub=persist
    shift
  fi
  if [ "$sub" = persist ]; then
    _dev_persist "$@"
    return
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_devices
        exit 0
        ;;
      -*) usage_error "unknown option $1" ;;
      *) usage_error "unknown argument $1; the forms are: citt devices [--json] and citt devices persist NAME|ID [--off] --reason TEXT" ;;
    esac
    shift
  done
  need_auth
  call GET "$CITT_V1/capture-devices"
  if [ "$CITT_JSON" = 1 ]; then
    cat "$RESP"
    printf '\n'
    return 0
  fi
  jq -e '(.devices | type) == "array"' "$RESP" >/dev/null 2>&1 || die 1 "unexpected response from the server"
  if [ "$(jq '.devices | length' "$RESP")" = 0 ]; then
    printf 'No lab phone is open to this account.\n'
    return 0
  fi
  local L
  L="$(local_times "$RESP")"
  jq -c --argjson L "$L" "$JQ_LT$DEV_JQ"'
    [["Phone", "Device", "Status", "Persistent", "Exit pin"]]
    + [.devices[] | [.device_name, .device_id, .status, state_cell,
        (if .owned == true and (.exit_pin | type) == "object" then (.exit_pin | pin_words | if . == "" then null else . end) else null end)]]' \
    "$RESP" | table
  local notes
  notes="$(jq -r --argjson L "$L" "$JQ_LT$DEV_JQ"'
    .devices[] | select(.owned == true) | . as $d
    | (if (.persistent | type) == "object" then "\($d.device_name): \(.persistent | persistent_line)" else empty end),
      (if (.persistent | type) != "object" and (.persistent_cleanup | type) == "object"
       then "\($d.device_name): switched off; \(.persistent_cleanup | cleanup_words)" else empty end)' "$RESP")"
  if jq -e 'any(.devices[]; .owned == true)' "$RESP" >/dev/null; then
    notes="${notes:+$notes
}Switch a phone: citt devices persist NAME|ID --reason TEXT; switch it off with --off"
  fi
  # the notes follow the table after an empty line, so the table ends where its rows end
  [ -z "$notes" ] || printf '\n%s\n' "$notes"
}

# _dev_persist ARGS: citt devices persist NAME|ID [--off] --reason TEXT [--json].
_dev_persist() {
  local phone="" off=0 reason="" have_reason=0 route id body
  while [ $# -gt 0 ]; do
    case "$1" in
      --off) off=1 ;;
      --reason)
        need_value "$1" $#
        reason="$2"
        have_reason=1
        shift
        ;;
      --json) CITT_JSON=1 ;;
      --help | -h)
        help_devices
        exit 0
        ;;
      -*) usage_error "unknown option $1" ;;
      *)
        [ -z "$phone" ] || usage_error "one phone at a time; got $phone and $1"
        phone="$1"
        ;;
    esac
    shift
  done
  [ -n "$phone" ] || usage_error "give the phone: its name or device id as citt devices lists it"
  [ "$have_reason" = 1 ] || usage_error "give the reason of the switch: --reason TEXT (1 to 200 characters)"
  [ -n "$reason" ] || usage_error "--reason is empty; give 1 to 200 characters"
  [ "${#reason}" -le 200 ] || usage_error "--reason has ${#reason} characters; at most 200"
  need_auth
  if is_uint "$phone"; then
    id="$phone"
  else
    call GET "$CITT_V1/capture-devices"
    id="$(jq -r --arg p "$phone" '(.devices // []) as $d
      | ([$d[] | select(.device_name == $p)] + [$d[] | select((.device_name // "" | ascii_downcase) == ($p | ascii_downcase))])
      | first | .device_id // empty' "$RESP" 2>/dev/null)"
    [ -n "$id" ] || die 4 "no phone \"$phone\"; phones: $(jq -r '[(.devices // [])[] | "\(.device_name) (device \(.device_id))"] | join(", ") | if . == "" then "none" else . end' "$RESP")"
  fi
  route=persist
  [ "$off" = 0 ] || route=unpersist
  body="$(tmpfile persist_body)"
  jq -nc --arg r "$reason" '{reason: $r}' >"$body"
  E_KIND=device
  E_DEVICE="$phone"
  http POST "$CITT_V1/capture-devices/$id/$route" "$body"
  if [ "$CODE" = 400 ]; then
    local msg
    msg="$(plain_message "$(mask_server_text "$(body_field '.message')")")"
    fail_out 2 "request rejected: ${msg:-give the reason of the switch: --reason TEXT (1 to 200 characters)}"
  fi
  ok || fail_http
  if [ "$CITT_JSON" = 1 ]; then
    cat "$RESP"
    printf '\n'
    return 0
  fi
  jq -e '(.device | type) == "object" and (.action | type) == "object"' "$RESP" >/dev/null 2>&1 || die 1 "unexpected response from the server"
  jq -r --argjson L "$(local_times "$RESP")" "$JQ_LT$DEV_JQ"'
    .device as $d
    | "\($d.device_name) (device \($d.device_id)): "
      + (if ($d.persistent | type) == "object" then ($d.persistent | persistent_line)
         else "reset between runs" + (if ($d.persistent_cleanup | type) == "object" then "; " + ($d.persistent_cleanup | cleanup_words) else "" end) end),
    (if ($d.persistent | type) == "object" and ($d.exit_pin | type) == "object" and ($d.exit_pin | pin_words) != ""
     then "Exit pin: \($d.exit_pin | pin_words)" else empty end),
    (.action | "Action \(.action_id): \(.action) \(.state) at \(.requested_at | lt)"
      + (if (.detail | type) == "string" and .detail != "" then ": \(.detail)" else "" end))' "$RESP"
}
