#!/usr/bin/env bash
# On-device end-to-end checks of the QUIC data plane (plan stages 1.7 and 1.8): the real phone (Rust quinn client through JNI) against the
# real Mac (a Debug build of the Mac app, which serves the debug `echo` kind), over the LAN.
#
#   mobile/scripts/quic-device-test.sh [basic|link|relay|macasked|status|rejoin|nomdns|file|filebig|fileresume|oldmac|all]      (default: basic; `all` = basic, macasked, link, relay)
#   ANDROID_SERIAL=<serial> mobile/scripts/quic-device-test.sh link
#
# Scenarios
#   basic     correct fingerprint + token -> `PASS echo`; one fingerprint character flipped -> `PASS FpMismatch`; one token character flipped
#             -> `PASS TokenRejected`; then a privacy scan of the log.
#   link      a session is held open; the phone's Wi-Fi is switched off; BOTH ends must have closed within 5 s (the phone's session ends, the
#             Mac holds no QUIC socket any more). The phone tells the Mac with a q.end over the relay, so the phone needs MOBILE DATA and a
#             reachable relay; without them the Mac only notices after QUIC's own 30 s idle time and this scenario reports that honestly.
#   relay     Wi-Fi off: asking is refused plainly ("needs the same Wi-Fi") and a FORCED request makes the Mac refuse (`PASS Refused:relay`).
#   macasked  the Mac asks (`open -a <Debug app> linktomac://quic-test`): the phone accepts on its own, runs the echo check, ends the session;
#             the Mac's log says `Completed`.
#   status    (stage 1.9) what the diagnostics report shows, read from the phone's own status function through the debug receiver's STATUS action:
#             idle -> `state=Idle` and no link numbers; a held session -> `state=Connected` with a real round-trip time and loss/congestion
#             counters (numbers, never `null`); once the session has ended (Wi-Fi off) -> the numbers are `null` again.
#   rejoin    (LAN rediscovery) three times: the phone's Wi-Fi off for 6 s, then on. Each time the LAN link must authenticate within 15 s of
#             "wifi up", and not flap (at most 2 authentications in the next 20 s: two connection managers used to evict each other).
#   nomdns    (LAN rediscovery) mDNS is switched off through the debug receiver. (1) the remembered address is forgotten: the LAN must still come up,
#             through the address the Mac announces in its stat (log: "the Mac announced"); (2) after a Wi-Fi toggle the remembered address brings
#             the LAN back within 8 s without any discovery. mDNS is switched on again at the end.
#   file      (stage 2.3) the Mac Debug build PUSHES test files (a fixed byte pattern) over a held QUIC session and the phone's real receiver
#             writes them straight into MediaStore: 64 MB arrives with the right SHA-256 and `PUSHED ok`; a 1 TB request is refused with
#             `space` and leaves no row behind; a malformed id never reaches the receiver. Fast (about a minute).
#   filebig   (stage 2.3) the same with FILE_MB (default 2048) megabytes: the SHA-256 is right, `ok` follows the end of the data without a copy
#             step (the Mac's elapsed time and the phone's accepted->published time agree within 1.5 s) and the phone's free space never fell by
#             much more than the file itself (a temp file + copy would take twice that). Needs FILE_MB megabytes free + 200 MB.
#   fileresume (stage 2.3) pushes RESUME_MB (default 1024) megabytes, kills the app (SIGKILL) once 200 MB are on the phone, reopens it against
#             Metro, pushes the same file again: the transfer must resume (`have` > 0, a multiple of 1 MiB, not more than was there) and the
#             SHA-256 must be right. Needs the dev client's Metro on :8081 (`bun run start`) as the preconditions say.
#   oldmac    the installed pre-QUIC Mac app (v0.13.0) must run INSTEAD of the Debug build: the gate hides QUIC (no `caps`), a FORCED request is
#             ignored by the old app (`PASS NoAnswer` after 10 s) and the Mac's screen is not locked by it.
#
# Preconditions (checked where possible)
#   * the phone runs the DEBUG dev build (`com.grkndev.linktomac.dev`, `bun run android`) with the app OPEN (so its foreground service is
#     up; the dev client needs Metro for that: `bun run start`), linked to the Mac over the LAN, `adb` sees it;
#   * basic/link/relay/macasked: the Debug build of Link to Mac runs on the Mac, paired with that phone, with the installed release app QUIT
#     (two instances fight for the LAN port and the relay room). Start it with its stdout in a log so `macasked` can read the verdict:
#         nohup "<...>/Debug/LinkToMac.app/Contents/MacOS/LinkToMac" > /tmp/linktomac-debug.log 2>&1 &
#   * Mac and phone are on the same Wi-Fi.
set -uo pipefail

SCENARIO="${1:-basic}"
PKG="${PKG:-com.grkndev.linktomac.dev}"
RECEIVER="expo.modules.selfadb.QuicSelfTestReceiver"
ACTION="expo.modules.selfadb.QUIC_SELFTEST"
MAC_LOG="${MAC_LOG:-/tmp/linktomac-debug.log}"
ADB=(adb)
[[ -n "${ANDROID_SERIAL:-}" ]] && ADB=(adb -s "$ANDROID_SERIAL")

command -v adb >/dev/null || { echo "adb not found"; exit 2; }
"${ADB[@]}" get-state >/dev/null 2>&1 || { echo "no device (set ANDROID_SERIAL if several are attached)"; exit 2; }
"${ADB[@]}" shell pm list packages --user 0 "$PKG" 2>/dev/null | grep -q "$PKG" || { echo "$PKG is not installed on the phone"; exit 2; }

MAC_IP="${MAC_IP:-$(ipconfig getifaddr en0 2>/dev/null || true)}"
# The Mac's QUIC certificate fingerprint(s): what the phone pins. Read from the login keychain (CN "LinkToMac").
FPS="$(security find-certificate -a -c LinkToMac -p 2>/dev/null | awk '/BEGIN CERT/{c=""} {c=c $0 "\n"} /END CERT/{print c "\0"}' | while IFS= read -r -d '' pem; do printf '%s' "$pem" | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//' | tr -d ':' | tr 'A-F' 'a-f'; done)"

LOG="$(mktemp)"
fail=0
now() { python3 -c 'import time; print(time.time())'; }
mac_debug_pid() { pgrep -f "Debug/LinkToMac.app/Contents/MacOS/LinkToMac" | head -1; }
# QUIC sockets the Mac Debug app holds (anything but mDNS).
mac_quic_sockets() {
  local pid; pid="$(mac_debug_pid)"
  [[ -z "$pid" ]] && { echo 0; return; }
  lsof -nP -a -p "$pid" -iUDP 2>/dev/null | tail -n +2 | grep -vc ':5353' || true
}
mac_locked() {
  swift -e 'import CoreGraphics
let d = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
print((d["CGSSessionScreenIsLocked"] as? Bool) == true ? "locked" : "unlocked")' 2>/dev/null | tail -1
}
phone_log() { "${ADB[@]}" logcat -d -s LinkToMac:I; }
keep_log() { phone_log >>"$LOG"; }
wifi() { "${ADB[@]}" shell svc wifi "$1" >/dev/null 2>&1; }
restore_wifi() { wifi enable; }
trap restore_wifi EXIT
wait_for_lan() { # up to 60 s
  for _ in $(seq 1 120); do phone_log | grep -q 'lan authenticated' && return 0; sleep 0.5; done
  return 1
}
broadcast() { "${ADB[@]}" shell am broadcast -n "$PKG/$RECEIVER" -a "$ACTION" --es tamper "$1" >/dev/null 2>&1; }
verdict() { phone_log | grep -o 'quic-selftest: .*' | tail -1; }
ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; fail=1; }

run() { # mode, expected verdict text, seconds to wait
  local mode="$1" expect="$2" wait="${3:-30}" v=""
  "${ADB[@]}" logcat -c
  broadcast "$mode"
  for _ in $(seq 1 $((wait * 2))); do sleep 0.5; v="$(verdict)"; [[ -n "$v" ]] && break; done
  keep_log
  if [[ "$v" == "quic-selftest: $expect" ]]; then ok "mode=$mode -> $v"; else bad "mode=$mode -> '${v:-no verdict}' (expected 'quic-selftest: $expect')"; fi
  sleep 2
}

privacy_scan() {
  echo "-- privacy scan of ${LOG}"
  local leaks=0 qlog; qlog="$(mktemp)"
  grep -i 'quic' "$LOG" >"$qlog" || true
  # The app's other code legitimately logs numbers (the on-device daemon bridge listens on 53125 too), so what is address-, port- and
  # session-shaped is checked on the QUIC lines only; a fingerprint or a token has no business ANYWHERE in the log.
  scan() { [[ -z "$3" ]] && return; if grep -qF "$3" "$1"; then echo "LEAK: the log contains $2"; leaks=1; fi; }
  scan "$qlog" "the Mac's address" "$MAC_IP"
  scan "$qlog" "the QUIC port" "53125"
  for fp in $FPS; do scan "$LOG" "a certificate fingerprint" "$fp"; done
  if grep -Eq '[A-Za-z0-9_-]{43}' "$LOG"; then echo "LEAK?: something shaped like a token (43 base64url characters) is in the log:"; grep -Eo '.{0,30}[A-Za-z0-9_-]{43}.{0,10}' "$LOG" | head -3; leaks=1; fi
  echo "   ($(wc -l <"$qlog" | tr -d ' ') QUIC log lines scanned, $(wc -l <"$LOG" | tr -d ' ') lines in all)"
  if [[ $leaks -eq 0 ]]; then ok "no address, port, fingerprint or token in the QUIC log lines"; else fail=1; fi
}

need_debug_mac() { [[ -n "$(mac_debug_pid)" ]] || { echo "the Mac Debug app is not running (see the header)"; exit 2; }; }

scenario_basic() {
  need_debug_mac
  run none "PASS echo"
  run fp "PASS FpMismatch"
  run tok "PASS TokenRejected"
}

scenario_link() {
  need_debug_mac
  "${ADB[@]}" logcat -c
  broadcast hold
  local held=""
  for _ in $(seq 1 30); do sleep 0.5; held="$(phone_log | grep -c 'quic-selftest: HOLDING')"; [[ "$held" -ge 1 ]] && break; done
  [[ "$held" -ge 1 ]] || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  [[ "$(mac_quic_sockets)" -ge 1 ]] || { bad "the Mac holds no QUIC socket although the session is open"; keep_log; return; }
  ok "session open: the phone holds it and the Mac has its QUIC socket"
  local t0 t_phone="" t_mac="" t
  t0="$(now)"; wifi disable
  for _ in $(seq 1 120); do
    t="$(now)"
    if [[ -z "$t_phone" ]] && phone_log | grep -q 'quic-selftest: PASS held until it ended'; then t_phone="$(python3 -c "print(round($t - $t0, 1))")"; fi
    if [[ -z "$t_mac" && "$(mac_quic_sockets)" -eq 0 ]]; then t_mac="$(python3 -c "print(round($t - $t0, 1))")"; fi
    [[ -n "$t_phone" && -n "$t_mac" ]] && break
    sleep 0.25
  done
  keep_log
  echo "   Wi-Fi off at 0 s: the phone's session ended at ${t_phone:-never} s, the Mac released its QUIC socket at ${t_mac:-never} s"
  for pair in "phone:$t_phone" "Mac:$t_mac"; do
    side="${pair%%:*}"; secs="${pair#*:}"
    if [[ -n "$secs" ]] && python3 -c "import sys; sys.exit(0 if $secs <= 5.0 else 1)"; then ok "the $side side closed within 5 s ($secs s)"; else bad "the $side side did not close within 5 s (${secs:-never}); without mobile data / relay the Mac only notices after QUIC's 30 s idle time"; fi
  done
  restore_wifi; wait_for_lan || echo "   (the phone did not rejoin the LAN within 60 s)"
}

status_line() { # asks the phone for its status and prints the STATUS line it logs
  local v=""
  "${ADB[@]}" logcat -c
  "${ADB[@]}" shell am broadcast -n "$PKG/$RECEIVER" -a "expo.modules.selfadb.QUIC_STATUS" >/dev/null 2>&1
  for _ in $(seq 1 20); do sleep 0.25; v="$(phone_log | grep -o 'quic-selftest: STATUS .*' | tail -1)"; [[ -n "$v" ]] && break; done
  keep_log
  echo "$v"
}
field() { echo "$1" | grep -o " $2=[^ ]*" | head -1 | cut -d= -f2; }
is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

# ---- LAN rediscovery helpers ----
# epoch seconds of the first log line matching $1 in the current log, or empty
log_epoch() { "${ADB[@]}" logcat -d -v epoch -s LinkToMac:I | grep -m1 "$1" | awk '{print $1}'; }
log_epoch_after() { # pattern, epoch: the first matching line at or after that time
  "${ADB[@]}" logcat -d -v epoch -s LinkToMac:I | grep "$1" | awk -v t="$2" '$1 >= t {print $1; exit}'
}
lan_auth_count() { "${ADB[@]}" logcat -d -s LinkToMac:I | grep -c "lan authenticated"; }
debug_broadcast() { "${ADB[@]}" shell am broadcast -n "$PKG/$RECEIVER" -a "$1" "${@:2}" >/dev/null 2>&1; }
lan_is_up() { # asks the app which link is active (a debug-receiver line), instead of inferring it from older log lines
  "${ADB[@]}" shell am broadcast -n "$PKG/$RECEIVER" -a expo.modules.selfadb.LAN_STATUS >/dev/null 2>&1
  sleep 0.7
  [[ "$("${ADB[@]}" logcat -d -s LinkToMac:I | grep 'lan-debug: link is' | tail -1)" == *"link is lan"* ]]
}
wait_for_lan_up() { # seconds
  for _ in $(seq 1 $(($1 * 2))); do lan_is_up && return 0; sleep 0.5; done; return 1
}
wait_for_auth() { # seconds; returns 0 when "lan authenticated" is in the log
  for _ in $(seq 1 $(($1 * 2))); do "${ADB[@]}" logcat -d -s LinkToMac:I | grep -q "lan authenticated" && return 0; sleep 0.5; done; return 1
}

scenario_rejoin() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  sleep 5
  for i in 1 2 3; do
    "${ADB[@]}" logcat -c
    wifi disable; sleep 6; wifi enable
    if ! wait_for_auth 40; then keep_log; bad "round $i: the LAN did not come back within 40 s"; continue; fi
    local up auth delta
    up="$(log_epoch 'wifi up')"; auth="$(log_epoch_after 'lan authenticated' "${up:-0}")"
    delta="$(python3 -c "print(round($auth - $up, 1))" 2>/dev/null || echo "?")"
    sleep 20
    local n; n="$(lan_auth_count)"
    keep_log
    if [[ "$delta" != "?" ]] && python3 -c "import sys; sys.exit(0 if $delta <= 15 else 1)"; then ok "round $i: the LAN link authenticated ${delta} s after Wi-Fi came back"; else bad "round $i: LAN took ${delta} s (limit 15 s)"; fi
    if [[ "$n" -le 2 ]]; then ok "round $i: no flapping ($n authentication(s) in 20+ s)"; else bad "round $i: the LAN link flapped ($n authentications)"; fi
  done
}

scenario_nomdns() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  # (1) forget the remembered address, switch mDNS off, reconnect: only the Mac's own announcement can bring the LAN back
  "${ADB[@]}" logcat -c
  debug_broadcast expo.modules.selfadb.LAN_FORGET
  sleep 2
  debug_broadcast expo.modules.selfadb.LAN_DISCOVERY --ez on false
  if wait_for_auth 60; then
    keep_log
    ok "(1) the LAN came up with mDNS off and no remembered address"
    "${ADB[@]}" logcat -d -s LinkToMac:I | grep -q "the Mac announced" && ok "(1) it was the Mac's own announcement (stat.lan)" || bad "(1) no 'the Mac announced' line: the LAN came from somewhere else"
    "${ADB[@]}" logcat -d -s LinkToMac:I | grep -q "mdns: found Mac" && bad "(1) mDNS found the Mac although it was switched off" || ok "(1) mDNS stayed off"
  else
    keep_log; bad "(1) the LAN did not come up within 60 s with mDNS off"
  fi
  sleep 5
  # (2) the address is remembered now: a Wi-Fi toggle must bring the LAN back at once, with mDNS still off
  "${ADB[@]}" logcat -c
  wifi disable; sleep 6; wifi enable
  if wait_for_auth 30; then
    local up auth delta
    up="$(log_epoch 'wifi up')"; auth="$(log_epoch_after 'lan authenticated' "${up:-0}")"
    delta="$(python3 -c "print(round($auth - $up, 1))" 2>/dev/null || echo "?")"
    keep_log
    if [[ "$delta" != "?" ]] && python3 -c "import sys; sys.exit(0 if $delta <= 8 else 1)"; then ok "(2) the remembered address brought the LAN back ${delta} s after Wi-Fi (mDNS off)"; else bad "(2) the LAN took ${delta} s (limit 8 s)"; fi
  else
    keep_log; bad "(2) the LAN did not come back within 30 s"
  fi
  debug_broadcast expo.modules.selfadb.LAN_DISCOVERY --ez on true
  echo "   mDNS switched on again"
}

scenario_status() {
  need_debug_mac
  local v
  v="$(status_line)"; echo "   idle:      $v"
  [[ "$(field "$v" available)" == "true" ]] || bad "QUIC is not available on the phone ($v)"
  if [[ "$(field "$v" state)" == "Idle" && "$(field "$v" rtt)" == "null" && "$(field "$v" lost)" == "null" && "$(field "$v" congestion)" == "null" ]]; then ok "idle: no session, no link numbers"; else bad "idle status is not Idle with null numbers ($v)"; fi

  "${ADB[@]}" logcat -c
  broadcast hold
  local held=""
  for _ in $(seq 1 30); do sleep 0.5; held="$(phone_log | grep -c 'quic-selftest: HOLDING')"; [[ "$held" -ge 1 ]] && break; done
  [[ "$held" -ge 1 ]] || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  sleep 2   # statistics arrive every 500 ms
  v="$(status_line)"; echo "   connected: $v"
  if [[ "$(field "$v" state)" == "Connected" ]] && is_number "$(field "$v" rtt)" && is_number "$(field "$v" lost)" && is_number "$(field "$v" congestion)"; then
    ok "connected: a real round-trip time ($(field "$v" rtt) ms), lost=$(field "$v" lost), congestion=$(field "$v" congestion)"
  else bad "a held session must show state=Connected and numbers ($v)"; fi

  wifi disable
  for _ in $(seq 1 40); do sleep 0.5; phone_log | grep -q 'quic-selftest: PASS held until it ended' && break; done
  v="$(status_line)"; echo "   ended:     $v"
  if [[ "$(field "$v" rtt)" == "null" && "$(field "$v" lost)" == "null" && "$(field "$v" congestion)" == "null" ]]; then ok "ended: the link numbers are gone again"; else bad "numbers outlived the session ($v)"; fi
  restore_wifi; wait_for_lan || echo "   (the phone did not rejoin the LAN within 60 s)"
}

scenario_relay() {
  need_debug_mac
  wifi disable; sleep 4
  run force "PASS Refused:relay" 30
  run none "FAIL the Mac does not offer QUIC here (no q1 or not on the LAN)" 15
  restore_wifi; wait_for_lan || echo "   (the phone did not rejoin the LAN within 60 s)"
}

scenario_macasked() {
  need_debug_mac
  [[ -f "$MAC_LOG" ]] || { echo "no Mac log at $MAC_LOG (start the Debug app with its stdout there, see the header)"; exit 2; }
  local app; app="$(ps -o command= -p "$(mac_debug_pid)" | sed 's#/Contents/MacOS/.*##')"
  "${ADB[@]}" logcat -c
  : >"$MAC_LOG.mark"; local before; before="$(wc -l <"$MAC_LOG" | tr -d ' ')"
  open -a "$app" "linktomac://quic-test"
  local done_line=""
  for _ in $(seq 1 60); do sleep 0.5; done_line="$(tail -n +"$((before + 1))" "$MAC_LOG" | grep -E '\[QuicTest\] (Completed|The phone refused|No answer|The phone never|Ended)' | tail -1)"; [[ -n "$done_line" ]] && break; done
  keep_log
  if [[ "$done_line" == *"Completed"* ]]; then ok "Mac: $done_line"; else bad "Mac: '${done_line:-no verdict}' ($(tail -n +"$((before + 1))" "$MAC_LOG" | grep '\[QuicTest\]' | tail -3 | tr '\n' ' '))"; fi
  phone_log | grep -q 'quic-selftest: PASS echo' && ok "phone: PASS echo" || bad "phone: no PASS echo"
}

# ---- stage 2.3: files the Mac pushes over QUIC ----

DOWNLOADS='/sdcard/Download/Link to Mac'
# Transfer ids are 8 hex digits; one run uses RUN plus a digit per transfer, so a file left by an earlier run is never resumed or clashed with.
RUN="$(printf '%07x' $(( $(date +%s) % 268435455 )))"
# SHA-256 of the first $1 bytes of the test pattern (byte i = (i*31+7) % 251), optionally from offset $2: what the Mac Debug build sends.
pattern_sha() {
  python3 -I - "$1" "${2:-0}" <<'PY'
import hashlib, sys
size, off = int(sys.argv[1]), int(sys.argv[2])
big = bytes((i * 31 + 7) % 251 for i in range(251)) * 4400
h, pos = hashlib.sha256(), off
while pos < size:
    n = min(1 << 20, size - pos); s = pos % 251; h.update(big[s:s + n]); pos += n
print(h.hexdigest())
PY
}
free_kb() { "${ADB[@]}" shell df -k /sdcard | tail -1 | awk '{print $4}'; }
hold_file_session() { # opens the held session the Mac pushes through (once more if the very first connection after a Mac restart times out)
  local attempt
  for attempt in 1 2; do
    broadcast end; sleep 1   # whatever session an earlier run left open
    "${ADB[@]}" logcat -c
    broadcast file
    for _ in $(seq 1 24); do sleep 0.5; phone_log | grep -q 'quic-selftest: HOLDING' && return 0; done
    echo "   (no session after attempt $attempt)"
  done
  return 1
}
end_file_session() { broadcast end; sleep 1; }
pull() { debug_broadcast expo.modules.selfadb.QUIC_FILE_PULL --el size "$1" --es id "$2"; }
pushed_line() { phone_log | grep -o 'quic-file-pull: PUSHED .*' | tail -1; }
wait_pushed() { # seconds; prints the verdict line
  local v=""
  for _ in $(seq 1 $(($1 * 2))); do sleep 0.5; v="$(pushed_line)"; [[ -n "$v" ]] && break; done
  echo "$v"
}
# adb joins its arguments into one remote command line, so a path with a space needs its own quotes INSIDE the string.
phone_sha() { "${ADB[@]}" shell "sha256sum '$DOWNLOADS/$1'" 2>/dev/null | awk '{print $1}'; }
phone_size() { "${ADB[@]}" shell "stat -c %s '$DOWNLOADS/$1'" 2>/dev/null | tr -d '\r'; }

check_file() { # id, size, label
  local id="$1" size="$2" label="$3" want got have
  want="$(pattern_sha "$size")"; got="$(phone_sha "pull-$id.bin")"; have="$(phone_size "pull-$id.bin")"
  if [[ "$have" == "$size" ]]; then ok "$label: the file in Downloads is $size bytes"; else bad "$label: the file is '${have:-missing}' bytes, expected $size"; fi
  if [[ -n "$got" && "$got" == "$want" ]]; then ok "$label: SHA-256 matches the pattern"; else bad "$label: SHA-256 is '${got:-none}', expected $want"; fi
}

scenario_file() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  "${ADB[@]}" shell "rm -f '$DOWNLOADS'/pull-${RUN}*.bin" >/dev/null 2>&1
  hold_file_session || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  local v size=$((64 * 1000 * 1000))
  pull "$size" ${RUN}1
  v="$(wait_pushed 60)"; echo "   64 MB:   ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-pull: PUSHED ok have=0 "* ]]; then ok "the Mac heard ok for 64 MB"; else bad "64 MB: '${v:-no verdict}'"; fi
  check_file ${RUN}1 "$size" "64 MB"
  phone_log | grep -q 'quic file: published' && ok "the receiver published the row" || bad "no 'published' line in the phone log"

  # a request nobody can satisfy: refused with `space`, nothing left behind
  "${ADB[@]}" logcat -c
  pull 1000000000000 ${RUN}2
  v="$(wait_pushed 30)"; echo "   1 TB:    ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-pull: PUSHED err space" ]]; then ok "1 TB was refused with 'space'"; else bad "1 TB: '${v:-no verdict}' (expected 'PUSHED err space')"; fi
  [[ -z "$(phone_size pull-${RUN}2.bin)" ]] && ok "no file or row was left behind for the refusal" || bad "a file exists for the refused request"

  # a malformed id must never reach the receiver (the Mac side builds the header: the phone's session line is what carries the id)
  "${ADB[@]}" logcat -c
  pull 1000 NOT-AN-ID
  v="$(wait_pushed 15)"; echo "   bad id:  ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-pull: PUSHED err bad-id" ]]; then ok "a malformed id was refused with 'bad-id'"; else bad "bad id: '${v:-no verdict}'"; fi
  "${ADB[@]}" shell "rm -f '$DOWNLOADS'/pull-${RUN}*.bin" >/dev/null 2>&1
  end_file_session
}

scenario_filebig() {
  need_debug_mac
  local mb="${FILE_MB:-2048}" size id=${RUN}3
  size=$((mb * 1000 * 1000))
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  "${ADB[@]}" shell "rm -f '$DOWNLOADS'/pull-$id.bin" >/dev/null 2>&1
  hold_file_session || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  local before min_free v; before="$(free_kb)"; min_free="$before"
  echo "   free before: $((before / 1024)) MB; pushing $mb MB"
  pull "$size" "$id"
  local waited=0
  while [[ -z "$(pushed_line)" && $waited -lt 900 ]]; do
    sleep 2; waited=$((waited + 2))
    local f; f="$(free_kb)"; [[ "$f" -lt "$min_free" ]] && min_free="$f"
  done
  v="$(pushed_line)"; echo "   verdict: ${v:-none}"
  keep_log
  [[ "$v" == "quic-file-pull: PUSHED ok have=0 "* ]] || { bad "$mb MB: '${v:-no verdict}'"; return; }
  ok "the Mac heard ok for $mb MB"
  local mac_ms drop_kb limit_kb accepted published span
  mac_ms="$(echo "$v" | sed -n 's/.* ms=\([0-9]*\)$/\1/p')"
  drop_kb=$((before - min_free)); limit_kb=$((size / 1024 * 105 / 100 + 65536))
  echo "   the phone's free space fell by at most $((drop_kb / 1024)) MB during the transfer (file: $((size / 1024 / 1024)) MiB)"
  if [[ "$drop_kb" -le "$limit_kb" ]]; then ok "free space fell by about the file size, not twice it"; else bad "free space fell by $((drop_kb / 1024)) MB (limit $((limit_kb / 1024)) MB): a temp file + copy?"; fi
  accepted="$("${ADB[@]}" logcat -d -v epoch -s LinkToMac:I | grep -m1 'quic file: accepted' | awk '{print $1}')"
  published="$("${ADB[@]}" logcat -d -v epoch -s LinkToMac:I | grep 'quic file: published' | tail -1 | awk '{print $1}')"
  if [[ -n "$accepted" && -n "$published" && -n "$mac_ms" ]]; then
    span="$(python3 -c "print(round($mac_ms / 1000 - ($published - $accepted), 2))")"
    echo "   Mac elapsed ${mac_ms} ms; phone accepted->published $(python3 -c "print(round($published - $accepted, 1))") s; difference ${span} s"
    if python3 -c "import sys; sys.exit(0 if abs($span) < 1.5 else 1)"; then ok "no step between the last byte and the receipt (difference ${span} s)"; else bad "the receipt came ${span} s after the file was published"; fi
  else bad "could not read the accepted/published times from the logs"; fi
  check_file "$id" "$size" "$mb MB"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS'/pull-$id.bin" >/dev/null 2>&1
  end_file_session
}

scenario_fileresume() {
  need_debug_mac
  local mb="${RESUME_MB:-1024}" size id=${RUN}4 pending="" got=0 v have
  size=$((mb * 1000 * 1000))
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  "${ADB[@]}" shell "rm -f '$DOWNLOADS'/pull-$id.bin '$DOWNLOADS'/.pending*pull-$id.bin" >/dev/null 2>&1
  hold_file_session || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  pull "$size" "$id"
  # wait until at least 200 MB are on the phone, then kill the app the hard way
  for _ in $(seq 1 240); do
    sleep 0.5
    pending="$("${ADB[@]}" shell "ls -A '$DOWNLOADS' | grep 'pull-$id.bin'" 2>/dev/null | head -1 | tr -d '\r')"
    [[ -n "$pending" ]] && got="$("${ADB[@]}" shell "stat -c %s '$DOWNLOADS/$pending'" 2>/dev/null | tr -d '\r')"
    [[ "${got:-0}" -ge 200000000 ]] && break
  done
  [[ "${got:-0}" -ge 200000000 ]] || { bad "the transfer never reached 200 MB (${got:-0} B)"; keep_log; return; }
  local pid; pid="$("${ADB[@]}" shell pidof "$PKG" | tr -d '\r')"
  "${ADB[@]}" shell "run-as $PKG kill -9 $pid"
  sleep 2
  got="$("${ADB[@]}" shell "stat -c %s '$DOWNLOADS/$pending'" 2>/dev/null | tr -d '\r')"
  echo "   killed at about $((got / 1000000)) MB on the phone; reopening the app"
  "${ADB[@]}" reverse tcp:8081 tcp:8081 >/dev/null 2>&1
  "${ADB[@]}" shell input keyevent KEYCODE_WAKEUP
  "${ADB[@]}" shell am start -a android.intent.action.VIEW -p "$PKG" -d "exp+linktomac://expo-development-client/?url=http%3A%2F%2Flocalhost%3A8081" >/dev/null 2>&1
  sleep 20
  wait_for_lan_up 90 || { bad "the LAN link did not come back after the restart"; keep_log; return; }
  hold_file_session || { bad "the second session did not open (no HOLDING)"; keep_log; return; }
  pull "$size" "$id"
  v="$(wait_pushed 300)"; echo "   second try: ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-pull: PUSHED ok have="* ]]; then ok "the Mac heard ok"; else bad "'${v:-no verdict}'"; return; fi
  have="$(echo "$v" | sed -n 's/.*have=\([0-9]*\) .*/\1/p')"
  if [[ "${have:-0}" -gt 0 && $((have % 1048576)) -eq 0 && "$have" -le "$got" ]]; then ok "resumed after $((have / 1048576)) MiB (the file held $((got / 1000000)) MB when it was killed)"; else bad "have=$have is not a resume point (a positive multiple of 1 MiB, at most $got)"; fi
  check_file "$id" "$size" "$mb MB resumed"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS'/pull-$id.bin" >/dev/null 2>&1
  end_file_session
}

scenario_oldmac() {
  [[ -z "$(mac_debug_pid)" ]] || { echo "quit the Mac Debug app first: this scenario needs the installed (old) app instead"; exit 2; }
  pgrep -f "/Applications/LinkToMac.app/Contents/MacOS" >/dev/null || { echo "the installed Link to Mac app is not running"; exit 2; }
  local v; v="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Applications/LinkToMac.app/Contents/Info.plist 2>/dev/null)"
  echo "   installed app: v${v:-?}"
  [[ "$(mac_locked)" == "unlocked" ]] || { echo "the Mac is locked before the test starts"; exit 2; }
  run none "FAIL the Mac does not offer QUIC here (no q1 or not on the LAN)" 15
  run force "PASS NoAnswer" 40
  [[ "$(mac_locked)" == "unlocked" ]] && ok "the old Mac ignored the request and did not lock" || bad "the Mac LOCKED"
}

case "$SCENARIO" in
  basic) scenario_basic ;;
  link) scenario_link ;;
  relay) scenario_relay ;;
  macasked) scenario_macasked ;;
  status) scenario_status ;;
  rejoin) scenario_rejoin ;;
  nomdns) scenario_nomdns ;;
  file) scenario_file ;;
  filebig) scenario_filebig ;;
  fileresume) scenario_fileresume ;;
  oldmac) scenario_oldmac ;;
  all) scenario_basic; scenario_macasked; scenario_link; scenario_relay ;;
  *) echo "unknown scenario '$SCENARIO'"; exit 2 ;;
esac

privacy_scan
echo "log kept at $LOG"
[[ $fail -eq 0 ]]
