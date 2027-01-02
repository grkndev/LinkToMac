#!/usr/bin/env bash
# On-device end-to-end checks of the QUIC data plane (plan stages 1.7 and 1.8): the real phone (Rust quinn client through JNI) against the
# real Mac (a Debug build of the Mac app, which serves the debug `echo` kind), over the LAN.
#
#   mobile/scripts/quic-device-test.sh [basic|link|relay|macasked|status|rejoin|nomdns|file|filebig|fileresume|macfile|macfilebig|macfileext|macfileresume|send2mac|send2phone|send2macresume|send2phoneresume|cross2phone|cross2mac|crossback2phone|crossback2mac|wait2mac|wait2phone|freeze2mac|freeze2phone|sleepstage|sleep2mac|cancel2mac|cancel2phone|reject2mac|reject2phone|folder2mac|folder2phone|relaylimit|regress|cast|castenc|castenc2|castvideo|castadapt|videosynth|castwindow|castpace|castapp|castsleep|castnight|castfinal|castreal|castold|oldmac|all]      (default: basic; `all` = basic, macasked, link, relay)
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
#   fileresume (stage 2.3) pushes RESUME_MB (default 1024) megabytes, kills the app (SIGKILL) once 200 MB are on the phone, restarts
#             the service (through the debug receiver: no screen, no Metro), pushes the same file again: the transfer must resume (`have` > 0,
#             a multiple of 1 MiB, not more than was there) and the SHA-256 must be right.
#   macfile   (stage 2.4) the phone's debug sender PUSHES test files TO THE MAC (QUIC_FILE_PUSH) over a held session and the Mac's real receiver
#             writes them: 64 MB arrives with the right SHA-256 in the Mac's save folder, the `.qpart` is gone, the inbox folder is excluded from
#             Time Machine; a 100 TB request is refused `space` and leaves no `.qpart`; a malformed id is refused `bad-id`. Fast (about a minute).
#   macfilebig (stage 2.4) the same with FILE_MB (default 2048) megabytes: SHA-256 right, speed reported, nothing left in the inbox folder.
#   macfileext (stage 2.4) macfilebig into a save folder on ANOTHER volume (MAC_SAVE=/Volumes/<disk>/<folder>): the final move is a copy, the
#             session must not go idle during it, SHA-256 right. The Mac Debug app must have been started with `-downloadFolder "$MAC_SAVE"`
#             (an argument-domain default: nothing in the user's real settings changes).
#   macfileresume (stage 2.4) pushes RESUME_MB (default 1024) megabytes, kills the Mac Debug app (SIGKILL) once 200 MB are in its inbox, starts it
#             again with the same command line, pushes the same file again: `have` must be a positive multiple of 1 MiB, not more than was
#             there, and the SHA-256 must be right.
#   send2mac  (stage 2.5) the phone's REAL sender: a SEND_MB (default 200) megabyte pattern file is staged in the app's cache and sent like the share
#             sheet's "Send as a File" does (debug SEND_FILE). It must go over QUIC (the phone's log says so), arrive with the right SHA-256 and leave
#             no `.qpart`.
#   send2phone (stage 2.5) the Mac's REAL sender (`linktomac://send-test`, the same `sendFilesToPhone` a drop uses): SEND_MB megabytes arrive in
#             Downloads/Link to Mac with the right SHA-256, over QUIC (the phone's receiver logs `quic file: accepted`).
#   send2macresume / send2phoneresume (stage 2.5; KILL_MODE=am ends the phone app with `am kill` first, stage 2.6) the same with RESUME_MB (default 1024) and a hard kill (the Mac app / the phone app) once 200 MB
#             have arrived; sending the same file again must resume at a positive multiple of 1 MiB and end with the right SHA-256.
#   cross2phone / cross2mac (stage 2.7) a CROSS_MB (default 100; CROSS_AT bytes, default 8 000 000, is where Wi-Fi is cut) megabyte file starts over QUIC (Mac -> phone / phone -> Mac), the phone's Wi-Fi is
#             switched off once ~25 MB have arrived (the phone falls back to mobile data and the relay: THIS USES MOBILE DATA, about the rest of the
#             file), and the sender must finish the SAME file over the WebSocket path on its own, continuing in the QUIC partial: SHA-256 right.
#   crossback2phone / crossback2mac (stage 2.7; CROSSBACK_AT bytes, default 20 000 000, is where mobile data is cut: a phone's mobile upload can be very slow) the other way: with Wi-Fi off the file starts over the WebSocket path (relay), mobile data is cut as
#             well so the sender gives up, Wi-Fi comes back, the same file is sent again and QUIC must take over the WebSocket partial
#             (`resume at` a positive multiple of 1 MiB): SHA-256 right.
#   wait2mac / wait2phone (stage 2.8) a WAIT_MB (default 3000, must be above the relay's 1 GiB) megabyte file goes over QUIC, the phone's Wi-Fi is switched
#             off at WAIT_AT bytes (default 200 000 000): the file must PAUSE (no failure, nothing more arrives although the relay is up), and go on BY
#             ITSELF when Wi-Fi is back, from a positive multiple of 1 MiB, SHA-256 right. About 4 minutes each at 18 MB/s; needs WAIT_MB free twice on the phone.
#   freeze2mac / freeze2phone (stage 2.11) the RECEIVING app is frozen (SIGSTOP) in the middle of a FREEZE_MB (default 1500, must be above 1 GiB)
#             megabyte file: like a Mac that falls asleep, it says no goodbye. The sender must find out, let the file WAIT instead of failing it, and go
#             on by itself after SIGCONT, SHA-256 right. About 3 minutes each: the quick stand-in for sleep2mac.
#   sleep2mac (stage 2.11) a SLEEP_MB (default 3000) megabyte file goes phone -> Mac, the Mac is put to sleep (`pmset sleepnow`) at SLEEP_AT bytes (default
#             500 000 000) and WOKEN BY A PERSON at least SLEEP_MIN seconds (default 1700) later: the file must go on by itself from what the Mac held,
#             never over the relay, SHA-256 right. Run it ON BATTERY: on mains power network traffic keeps waking the Mac and nothing breaks. `sleepstage` puts the file on the phone beforehand. Run a copy of this script from the internal
#             disk when the repository is on an external one: that disk may go away while the Mac sleeps.
#   cancel2mac / cancel2phone (stage 2.9) the SENDER cancels a SEND_MB file once CANCEL_AT bytes (default 40 000 000) have arrived: nothing more arrives,
#             the receiver shows no transfer any more and lists one incomplete file; sending it again resumes, SHA-256 right.
#   reject2mac / reject2phone (stage 2.9) the same, but the RECEIVER cancels: the sender must say "cancelled" (not a lost link) and must NOT send the
#             file again by itself; sending it again by hand resumes, SHA-256 right.
#   folder2mac / folder2phone (stage 2.9) a folder of FOLDER_N (default 50) small files is one batch: every file arrives, in its folder.
#   relaylimit (stage 2.11) Wi-Fi off: 20 MB goes over the WebSocket path both ways, 1100 MB waits from the start both ways and not a byte of it is
#             sent; Wi-Fi back: both big files go by themselves, SHA-256 right. Uses about 40 MB of mobile data.
#   regress   (stage 2.11) what QUIC must not have broken: clipboard text both ways, a clipboard image, a mirrored notification, the battery.
#             It overwrites both clipboards.
#   MEM=1 with send2mac / send2phone samples both apps' memory every 5 s and fails when it grows; STAGE_DIR=<dir> stages big files on another disk.
#   cast      (stage 3.2) seeing the phone's screen: the request, the user's consent and every way to end it; no picture yet. First what needs nobody
#             (no LAN, Decline, the Mac giving up, nobody answering for 60 s, a file under way), then what needs A PERSON AT THE PHONE: a
#             notification on the Mac says each time what to tap (yes four times, no once, Android's own stop button once, unlock once).
#             CAST_PART=auto or =user runs one half. About 6 minutes. Uses little mobile data (a few KB over the relay).
#   castenc   (stage 3.3) the encoder, measured on the phone: ENC_SECONDS (default 180) of a moving 1080p60 pattern, key frames asked for on a still
#             screen, still -> moving, four turns, a wait longer than the screen's timeout, the power key; then HEVC at 720. Two yeses on the phone
#             and one unlock; nobody touches the phone in between. The screen timeout is set to 15 s for a moment and put back.
#             ENC_PART=hevc runs the last part alone (one yes, half a minute).
#   castenc2  (stage 3.3) within ONE yes: the moving screen, the key frames, the wake-ups and a panel at 60 Hz; with ENC_ROUNDS=2 also rounds of
#             20 s each of h264 and hevc at 1080 and 720, with the panel's refresh rate beside them.
#   castvideo (stage 3.4) the frames' way to the Mac, within ONE yes: a minute of a moving 1080p60 pattern with at most 1 in 100 missing, key frames the
#             Mac asks for on a still screen, turning the phone, and ten seconds kept as
#             /tmp/linktomac-cast-record.h264 that ffmpeg must decode without an error (the test pattern only; remove it afterwards).
#             VIDEO_FULL=1 (stage 3.10) measures three minutes, asks ten times, turns four times and sends a 300 MB file phone -> Mac at the same time.
#   castadapt (stage 3.5) quality that follows the network, within ONE yes: half a minute on the network as it is; then `narrow_link` (start the Mac Debug app
#             with LTM_QUIC_OFFER_PORT=53126) plays a busy 2.4 GHz Wi-Fi, gives the phone 3, then 1 Mbit/s, then everything again; then 720p at 30 chosen on the Mac during the
#             picture; then the Mac stops it. Measured with a page that scrolls (`MotionActivity --es mode page`): noise does not get
#             smaller than 3 Mbit/s whatever the encoder is told.
#   videosynth (stage 3.5) the same rules on the REAL network, with made-up frames over a file session: no capture, nobody has to tap. SYNTH_SECONDS
#             (default 60); prints how the quality moved. SYNTH_NARROW=1 goes through `narrow_link` instead: 1 Mbit/s, then open again. Good for tuning.
#   castwindow (stage 3.6) the window on the Mac, within ONE yes: a scrolling page at 1080p60, how long this Mac decodes H.264 and HEVC, turning the phone, a
#             decoder that loses its state, the app's CPU; then the person tries the window by hand and closes it, which must end the sharing.
#   castpace  (stage 3.6) whether the picture is even, within ONE yes, about 2 minutes: counts the frames that are never seen, shows the same page as it
#             was before and as it is now, then the person looks around and closes the window.
#   castapp   (stage 3.7) TWO yeses, about 5 minutes. First a single app (the person picks LinkToMac (Dev) in Android's window): turning it, leaving it and
#             coming back, the notification shade, closing it. Then the whole screen: a page that hides itself, an encoder that is taken away, the screen going off
#             (the phone has to be unlocked afterwards). CAST_PART=app or CAST_PART=screen does only one of them, CAST_PART=rest the shade and the encoder within one yes.
#   castsleep (stage 3.8) no touch, no consent, about 7 minutes: the screen goes off, then Android is told to sleep lightly and deeply (`deviceidle force-idle`,
#             `battery unplug`), with and without the debug app's battery exemption. How long the Mac's request needs to become a notification. Puts everything back.
#   castnight (stage 3.8) the same for real: the person unplugs the phone and leaves it alone; the Mac asks after NIGHT_AT minutes (10 20 35), then the cable goes
#             back in and the phone's own log says when each request arrived.
#   castfinal (stage 3.10) the phase's general test within ONE yes, about 8 minutes, the person is needed for the first: a single app is shared through
#             `narrow_link` (Mac app started with LTM_QUIC_OFFER_PORT=53126). The notification shade, an encoder that is taken away, three minutes at 1080p60 with
#             the whole way of a frame in ms, ten key frames, four turns, 300 MB from the phone beside the picture, two packets in a hundred lost.
#   castreal  (stage 3.10) a minute on the network as it really is, within ONE yes. For 2.4 GHz; prints the band.
#   castold   (stage 3.2) the same request to the RELEASED app on the phone (PKG_OLD, default com.grkndev.linktomac): the Mac says to update it.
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
# The phone's own log buffer forgets within minutes on a busy phone: a long scenario streams our lines into a file instead (`stream_log`).
STREAM=""; STREAM_FROM=1; STREAM_PID=""
phone_log() { if [[ -n "$STREAM" ]]; then tail -n +"$STREAM_FROM" "$STREAM"; else "${ADB[@]}" logcat -d -s LinkToMac:I; fi; }
stream_log() { STREAM="$(mktemp)"; "${ADB[@]}" logcat -c; "${ADB[@]}" logcat -s LinkToMac:I >"$STREAM" 2>/dev/null </dev/null & STREAM_PID=$!; }
forget_log() { if [[ -n "$STREAM" ]]; then STREAM_FROM=$(( $(wc -l <"$STREAM") + 1 )); else "${ADB[@]}" logcat -c; fi; }
keep_log() { phone_log >>"$LOG"; }
wifi() { "${ADB[@]}" shell svc wifi "$1" >/dev/null 2>&1; }
mobile_data() { "${ADB[@]}" shell svc data "$1" >/dev/null 2>&1; }
FROZEN_MAC=""; FROZEN_PHONE=""
thaw() {
  [[ -n "$FROZEN_MAC" ]] && kill -CONT "$FROZEN_MAC" 2>/dev/null; FROZEN_MAC=""
  [[ -n "$FROZEN_PHONE" ]] && "${ADB[@]}" shell "run-as $PKG kill -CONT $FROZEN_PHONE" >/dev/null 2>&1; FROZEN_PHONE=""
}
SCREEN_TIMEOUT=""
screen_timeout_back() { [[ -n "$SCREEN_TIMEOUT" ]] && "${ADB[@]}" shell settings put system screen_off_timeout "$SCREEN_TIMEOUT" >/dev/null 2>&1; SCREEN_TIMEOUT=""; }
restore_wifi() { thaw; [[ -n "$STREAM_PID" ]] && kill "$STREAM_PID" 2>/dev/null; screen_timeout_back; wifi enable; mobile_data enable; }
# What the sleep scenarios (stage 3.8) change on the phone. Only what was changed is put back; PUT_BACK_EXEMPT is how the debug app was before.
PUT_BACK_SLEEP=""; PUT_BACK_EXEMPT=""; AWAKE_PID=""
restore_sleep() {
  [[ -n "$AWAKE_PID" ]] && kill "$AWAKE_PID" 2>/dev/null; AWAKE_PID=""
  [[ -n "$PUT_BACK_SLEEP" ]] || return 0
  "${ADB[@]}" shell dumpsys deviceidle unforce >/dev/null 2>&1; "${ADB[@]}" shell dumpsys battery reset >/dev/null 2>&1
  [[ "$PUT_BACK_EXEMPT" == yes ]] && "${ADB[@]}" shell dumpsys deviceidle whitelist "+$PKG" >/dev/null 2>&1
  [[ "$PUT_BACK_EXEMPT" == no ]] && "${ADB[@]}" shell dumpsys deviceidle whitelist "-$PKG" >/dev/null 2>&1
  PUT_BACK_SLEEP=""
}
trap 'restore_sleep; restore_wifi' EXIT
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
  while [[ -z "$(pushed_line)" && $waited -lt $(deliver_timeout "$size") ]]; do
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
  for _ in $(seq 1 1200); do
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
  echo "   killed at about $((got / 1000000)) MB on the phone; starting the service again (no screen involved)"
  # The debug receiver starts the foreground service without the UI; its own self-test then fails harmlessly because the LAN is not up yet.
  broadcast none
  sleep 8
  wait_for_lan_up 90 || { bad "the LAN link did not come back after the restart"; keep_log; return; }
  hold_file_session || { bad "the second session did not open (no HOLDING)"; keep_log; return; }
  pull "$size" "$id"
  v="$(wait_pushed "$(deliver_timeout "$size")")"; echo "   second try: ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-pull: PUSHED ok have="* ]]; then ok "the Mac heard ok"; else bad "'${v:-no verdict}'"; return; fi
  have="$(echo "$v" | sed -n 's/.*have=\([0-9]*\) .*/\1/p')"
  if [[ "${have:-0}" -gt 0 && $((have % 1048576)) -eq 0 && "$have" -le "$got" ]]; then ok "resumed after $((have / 1048576)) MiB (the file held $((got / 1000000)) MB when it was killed)"; else bad "have=$have is not a resume point (a positive multiple of 1 MiB, at most $got)"; fi
  check_file "$id" "$size" "$mb MB resumed"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS'/pull-$id.bin" >/dev/null 2>&1
  end_file_session
}

# ---- stage 2.4: files the phone pushes to the Mac over QUIC ----

MAC_BUNDLE="${MAC_BUNDLE:-dev.grkn.LinkToMac}"
# The Mac's save folder: MAC_SAVE, else what the running Debug app was started with (`-downloadFolder`, an argument-domain default), else the
# app's setting, else the default.
mac_save() {
  if [[ -n "${MAC_SAVE:-}" ]]; then echo "$MAC_SAVE"; return; fi
  local pid arg; pid="$(mac_debug_pid)"
  arg="$(ps -o command= -p "$pid" 2>/dev/null | sed -n 's/.* -downloadFolder \(.*\)$/\1/p')"
  if [[ -n "$arg" ]]; then echo "$arg"; return; fi
  defaults read "$MAC_BUNDLE" downloadFolder 2>/dev/null || echo "$HOME/Downloads/Link to Mac"
}
MAC_INBOX="${MAC_INBOX:-$HOME/Library/Application Support/LinkToMac/inbox}"
push() { debug_broadcast expo.modules.selfadb.QUIC_FILE_PUSH --el size "$1" --es id "$2"; }
sent_line() { phone_log | grep -o 'quic-file-push: SENT .*' | tail -1; }
wait_sent() { # seconds; prints the verdict line
  local v=""
  for _ in $(seq 1 $(($1 * 2))); do sleep 0.5; v="$(sent_line)"; [[ -n "$v" ]] && break; done
  echo "$v"
}
mac_sha() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'; }
mac_size() { stat -f %z "$1" 2>/dev/null; }
qparts() { ls -A "$MAC_INBOX" 2>/dev/null | grep -c '\.qpart$' || true; }

check_mac_file() { # id, size, label: the file the Mac saved for this id
  local id="$1" size="$2" label="$3" save file want got have
  save="$(mac_save)"; file="$save/push-$id.bin"
  have="$(mac_size "$file")"
  if [[ "$have" == "$size" ]]; then ok "$label: the Mac's file is $size bytes ($file)"; else bad "$label: the Mac's file is '${have:-missing}' bytes, expected $size"; return; fi
  want="$(pattern_sha "$size")"; got="$(mac_sha "$file")"
  if [[ -n "$got" && "$got" == "$want" ]]; then ok "$label: SHA-256 matches the pattern"; else bad "$label: SHA-256 is '${got:-none}', expected $want"; fi
  if [[ ! -e "$MAC_INBOX/$id.qpart" ]]; then ok "$label: no .qpart is left in the inbox folder"; else bad "$label: $id.qpart is still in the inbox folder"; fi
}
# Removes only this run's files (ids start with $RUN). Every variable is guarded: an empty one stops the script instead of widening the glob.
mac_clean() {
  local save; save="$(mac_save)"
  rm -f "${save:?}"/push-"${RUN:?}"*.bin
  rm -f "${MAC_INBOX:?}"/"${RUN:?}"*.qpart
}

scenario_macfile() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  mac_clean
  hold_file_session || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  local v size=$((64 * 1000 * 1000)) id=${RUN}5
  "${ADB[@]}" logcat -c
  push "$size" "$id"
  v="$(wait_sent 90)"; echo "   64 MB:    ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-push: SENT ok have=0 "* ]]; then ok "the phone heard ok for 64 MB"; else bad "64 MB: '${v:-no verdict}'"; fi
  check_mac_file "$id" "$size" "64 MB"
  if tmutil isexcluded "$MAC_INBOX" 2>/dev/null | grep -q '\[Excluded\]'; then ok "the inbox folder is excluded from Time Machine"; else bad "the inbox folder is NOT excluded: $(tmutil isexcluded "$MAC_INBOX" 2>&1 | head -1)"; fi

  # nobody can satisfy 100 TB: refused with `space`, nothing left behind
  "${ADB[@]}" logcat -c
  push 100000000000000 "${RUN}6"
  v="$(wait_sent 30)"; echo "   100 TB:   ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-push: SENT err space" ]]; then ok "100 TB was refused with 'space'"; else bad "100 TB: '${v:-no verdict}' (expected 'SENT err space')"; fi
  [[ ! -e "$MAC_INBOX/${RUN}6.qpart" ]] && ok "no .qpart was created for the refusal" || bad "a .qpart exists for the refused request"

  # an id that is not 8 lower-case hex: the Mac answers bad-id before it touches any file
  "${ADB[@]}" logcat -c
  push 1000 NOT-AN-ID
  v="$(wait_sent 15)"; echo "   bad id:   ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-push: SENT err bad-id" ]]; then ok "a malformed id was refused with 'bad-id'"; else bad "bad id: '${v:-no verdict}'"; fi
  mac_clean
  end_file_session
}

scenario_macfilebig() {
  need_debug_mac
  local mb="${FILE_MB:-2048}" size id=${RUN}7 v ms
  size=$((mb * 1000 * 1000))
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  mac_clean
  hold_file_session || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  echo "   saving into: $(mac_save)"
  "${ADB[@]}" logcat -c
  push "$size" "$id"
  local waited=0
  while [[ -z "$(sent_line)" && $waited -lt $(deliver_timeout "$size") ]]; do sleep 2; waited=$((waited + 2)); done
  v="$(sent_line)"; echo "   verdict: ${v:-none}"
  keep_log
  [[ "$v" == "quic-file-push: SENT ok have=0 "* ]] || { bad "$mb MB: '${v:-no verdict}'"; return; }
  ok "the phone heard ok for $mb MB"
  ms="$(echo "$v" | sed -n 's/.* ms=\([0-9]*\)$/\1/p')"
  echo "   $mb MB in ${ms} ms = $(python3 -c "print(round($size / 1e6 / ($ms / 1000), 1))") MB/s (the whole transfer, including the move into the save folder)"
  check_mac_file "$id" "$size" "$mb MB"
  [[ "$(qparts)" == "0" ]] && ok "the inbox folder holds no .qpart at all" || bad "$(qparts) .qpart file(s) are left in the inbox folder"
  mac_clean
  end_file_session
}

scenario_macfileext() {
  [[ -n "${MAC_SAVE:-}" ]] || { echo "set MAC_SAVE=/Volumes/<disk>/<folder> (a folder on another volume) and start the Mac Debug app with -downloadFolder \"\$MAC_SAVE\""; exit 2; }
  mkdir -p "$MAC_SAVE" || { echo "cannot create $MAC_SAVE"; exit 2; }
  local pid cmd; pid="$(mac_debug_pid)"; cmd="$(ps -o command= -p "$pid" 2>/dev/null)"
  [[ "$cmd" == *"-downloadFolder $MAC_SAVE"* ]] || { echo "the running Mac Debug app was not started with -downloadFolder \"$MAC_SAVE\" (its command line: ${cmd:-none})"; exit 2; }
  # The save folder must really be on another volume than the inbox folder, or this tests nothing.
  [[ "$(stat -f %d "$MAC_SAVE")" != "$(stat -f %d "$HOME/Library")" ]] || { echo "$MAC_SAVE is on the same volume as the inbox folder"; exit 2; }
  ok "the save folder is on another volume than the inbox folder"
  scenario_macfilebig
}

scenario_macfileresume() {
  need_debug_mac
  local mb="${RESUME_MB:-1024}" size id=${RUN}8 got=0 v have pid cmd
  size=$((mb * 1000 * 1000))
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  mac_clean
  hold_file_session || { bad "the session did not open (no HOLDING)"; keep_log; return; }
  "${ADB[@]}" logcat -c
  push "$size" "$id"
  # wait until at least 200 MB are in the Mac's inbox, then kill the Mac app the hard way
  for _ in $(seq 1 1200); do
    sleep 0.5
    got="$(mac_size "$MAC_INBOX/$id.qpart")"
    [[ "${got:-0}" -ge 200000000 ]] && break
  done
  [[ "${got:-0}" -ge 200000000 ]] || { bad "the transfer never reached 200 MB in the inbox (${got:-0} B)"; keep_log; return; }
  pid="$(mac_debug_pid)"; cmd="$(ps -o command= -p "$pid" 2>/dev/null)"
  kill -9 "$pid"; sleep 2
  got="$(mac_size "$MAC_INBOX/$id.qpart")"
  echo "   killed the Mac app at about $((got / 1000000)) MB in its inbox; starting it again"
  if [[ -n "$got" ]]; then ok "the .qpart survived the kill ($((got / 1000000)) MB)"; else bad "the .qpart is gone after the kill"; return; fi
  # A Mac that died without a goodbye leaves the phone's LAN socket half open: the phone only notices when its LAN ping goes unanswered
  # (60 s), and a request sent before that goes into the dead socket. An OLD `lan authenticated` line in the log proves nothing, so the log
  # is cleared first and the NEW authentication is what is waited for.
  "${ADB[@]}" logcat -c
  nohup bash -c "exec $cmd" >>"$MAC_LOG" 2>&1 &
  local fresh=0
  for _ in $(seq 1 300); do phone_log | grep -q 'lan authenticated' && { fresh=1; break; }; sleep 0.5; done
  [[ $fresh == 1 ]] || { bad "the LAN link did not authenticate again within 150 s of the Mac restarting"; keep_log; return; }
  echo "   the phone re-authenticated to the restarted Mac"
  hold_file_session || { bad "the second session did not open (no HOLDING)"; keep_log; return; }
  "${ADB[@]}" logcat -c
  push "$size" "$id"
  v="$(wait_sent "$(deliver_timeout "$size")")"; echo "   second try: ${v:-no verdict}"
  keep_log
  if [[ "$v" == "quic-file-push: SENT ok have="* ]]; then ok "the phone heard ok"; else bad "'${v:-no verdict}'"; return; fi
  have="$(echo "$v" | sed -n 's/.*have=\([0-9]*\) .*/\1/p')"
  if [[ "${have:-0}" -gt 0 && $((have % 1048576)) -eq 0 && "$have" -le "$got" ]]; then ok "resumed after $((have / 1048576)) MiB (the .qpart held $((got / 1000000)) MB when the Mac was killed)"; else bad "have=$have is not a resume point (a positive multiple of 1 MiB, at most $got)"; fi
  check_mac_file "$id" "$size" "$mb MB resumed"
  mac_clean
  end_file_session
}

# ---- stage 2.5: the REAL senders (no held session: the sender asks for its own) ----

mac_app() { local pid; pid="$(mac_debug_pid)"; ps -o command= -p "$pid" 2>/dev/null | sed -n 's|^\(.*/LinkToMac\.app\)/Contents/MacOS/LinkToMac.*|\1|p'; }
deliver_timeout() { echo $(($1 / 1500000 + 300)); }   # bytes -> seconds: a busy Wi-Fi was seen at 2-4 MB/s
MAC_LOG_LINES() { wc -l <"$MAC_LOG" | tr -d ' '; }
# A pattern file of `size` bytes, staged in the app's cache/outbox with a FIXED modification time (the transfer id includes it, so staging
# the same name again is the same transfer: what a resume needs).
stage_phone_file() { # name, size
  local name="$1" size="$2" local_file
  local_file="$(mktemp "${STAGE_DIR:-${TMPDIR:-/tmp}}/ltm-send.XXXXXX")"   # STAGE_DIR: another disk when the Mac's own one is short of space
  python3 - "$size" "$local_file" <<'PY'
import sys
size, path = int(sys.argv[1]), sys.argv[2]
big = bytes((i * 31 + 7) % 251 for i in range(251)) * 4400
with open(path, "wb") as f:
    pos = 0
    while pos < size:
        n = min(1 << 20, size - pos); s = pos % 251; f.write(big[s:s + n]); pos += n
PY
  "${ADB[@]}" push "$local_file" "/data/local/tmp/$name" >/dev/null
  rm -f "$local_file"
  "${ADB[@]}" shell "chmod 644 /data/local/tmp/$name; run-as $PKG sh -c 'mkdir -p cache/outbox && cp /data/local/tmp/$name cache/outbox/$name && touch -d 2023-11-14T22:13:20 cache/outbox/$name'" \
    || { bad "could not stage the file with run-as"; return 1; }
  "${ADB[@]}" shell "rm -f /data/local/tmp/$name"
}
phone_send_staged() { debug_broadcast expo.modules.selfadb.SEND_FILE --es name "$1"; }
send_line() { phone_log | grep -o 'quic file send: .*' | tail -1; }
wait_send_line() { # seconds; prints the verdict
  local v=""
  for _ in $(seq 1 $(($1 * 2))); do sleep 0.5; v="$(send_line)"; [[ -n "$v" ]] && break; done
  echo "$v"
}
mac_send_test() { # name, size: asks the Mac Debug app to send a pattern file to the phone through its real sender
  open -a "$(mac_app)" "linktomac://send-test?size=$2&name=$1"
}
wait_mac_done() { # first log line number to look from, seconds; prints the "done" line
  local from="$1" v=""
  for _ in $(seq 1 $(($2 * 2))); do
    sleep 0.5
    v="$(tail -n +"$from" "$MAC_LOG" | grep -o '\[QuicSendTest\] done: .*' | tail -1)"
    [[ -n "$v" ]] && break
  done
  echo "$v"
}
check_phone_named() { # file name, size, label
  local name="$1" size="$2" label="$3" want got have
  want="$(pattern_sha "$size")"; got="$(phone_sha "$name")"; have="$(phone_size "$name")"
  if [[ "$have" == "$size" ]]; then ok "$label: the file in Downloads is $size bytes"; else bad "$label: the file is '${have:-missing}' bytes, expected $size"; fi
  if [[ -n "$got" && "$got" == "$want" ]]; then ok "$label: SHA-256 matches the pattern"; else bad "$label: SHA-256 is '${got:-none}', expected $want"; fi
}
check_mac_named() { # file name, size, label
  local name="$1" size="$2" label="$3" file want got have
  file="$(mac_save)/$name"
  have="$(mac_size "$file")"
  if [[ "$have" == "$size" ]]; then ok "$label: the Mac's file is $size bytes"; else bad "$label: the Mac's file is '${have:-missing}' bytes, expected $size"; return; fi
  want="$(pattern_sha "$size")"; got="$(mac_sha "$file")"
  if [[ -n "$got" && "$got" == "$want" ]]; then ok "$label: SHA-256 matches the pattern"; else bad "$label: SHA-256 is '${got:-none}', expected $want"; fi
  [[ "$(qparts)" == "0" ]] && ok "$label: no .qpart is left in the inbox folder" || bad "$label: $(qparts) .qpart file(s) are left in the inbox folder"
}

# Ends the phone app the way a scenario wants: KILL_MODE=am asks the activity manager like an app cleaner would (`am kill` only ends a process it
# considers safe to kill, which a process with a running foreground service is not: when it lives on, that is said and SIGKILL finishes it);
# the default is SIGKILL.
kill_phone_app() {
  local pid after; pid="$("${ADB[@]}" shell pidof "$PKG" | tr -d '\r')"
  if [[ "${KILL_MODE:-kill9}" == "am" ]]; then
    "${ADB[@]}" shell am kill "$PKG" >/dev/null 2>&1; sleep 2
    after="$("${ADB[@]}" shell pidof "$PKG" | tr -d '\r')"
    if [[ "$after" == "$pid" ]]; then echo "   (am kill left the process alive, as a foreground service allows: ending it with SIGKILL)"; "${ADB[@]}" shell "run-as $PKG kill -9 $pid"; else echo "   (am kill ended the process)"; fi
  else
    "${ADB[@]}" shell "run-as $PKG kill -9 $pid"
  fi
}

# --- stage 2.11: memory while a big file goes, the Files history row ---
MEMLOG=""; MEMPID=""
watch_memory() { # every 5 s: what the Mac app and the phone app hold (resident memory, KB)
  local mac phone; mac="$(mac_debug_pid)"; phone="$("${ADB[@]}" shell pidof "$PKG" | tr -d '\r')"; MEMLOG="$(mktemp)"
  ( while sleep 5; do echo "$(ps -o rss= -p "$mac" | tr -d ' ') $("${ADB[@]}" shell "run-as $PKG cat /proc/$phone/status" 2>/dev/null | awk '/VmRSS/{print $2}')"; done >"$MEMLOG" ) &
  MEMPID=$!
}
judge_memory() { # constant = the last third is not more than 64 MB above the first third (medians), and no sample is 256 MB above it
  kill "$MEMPID" 2>/dev/null; wait "$MEMPID" 2>/dev/null
  python3 - "$MEMLOG" <<'PY' && ok "memory stayed flat on both sides" || bad "memory grew during the transfer"
import statistics as st, sys
rows = [l.split() for l in open(sys.argv[1])]; rows = [(int(a) / 1024, int(b) / 1024) for a, b in (r for r in rows if len(r) == 2)]
if len(rows) < 9: print(f"   only {len(rows)} memory samples: too few to judge"); sys.exit(1)
good = True; k = len(rows) // 3
for side, v in (("Mac", [r[0] for r in rows]), ("phone", [r[1] for r in rows])):
    first, last = st.median(v[:k]), st.median(v[-k:])
    print(f"   {side}: {first:.0f} MB in the first third, {last:.0f} MB in the last, at most {max(v):.0f} MB ({len(v)} samples)")
    good &= last - first <= 64 and max(v) - first <= 256
sys.exit(0 if good else 1)
PY
}
check_history() { # name, size, out|in, [newest]: the phone's Files history has one finished row for it (`newest`: older rows of that name are allowed)
  local row
  row="$("${ADB[@]}" shell "run-as $PKG cat files/file-history.json" 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin); d=d if isinstance(d,list) else d.get("items",[]); r=[e for e in d if e["name"]==sys.argv[1]]
print(len(r), *([r[0]["status"], r[0]["size"]] if r else []))' "$1")"
  [[ "${4:-}" == newest ]] && row="1 ${row#* }"
  [[ "$row" == "1 done $2" ]] && ok "the phone's Files history has one finished row with the right size ($3)" || bad "the phone's Files history says '${row:-nothing}' ($3)"
}

scenario_send2mac() {
  need_debug_mac
  local mb="${SEND_MB:-200}" size name v; size=$((mb * 1000 * 1000)); name="ltm-send-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  rm -f "$(mac_save)/$name"
  stage_phone_file "$name" "$size" || return
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  [[ -n "${MEM:-}" ]] && watch_memory
  v="$(wait_send_line "$(deliver_timeout "$size")")"; echo "   verdict: ${v:-none}"
  [[ -n "${MEM:-}" ]] && judge_memory
  keep_log
  phone_log | grep -q 'files: transport choice quic' && ok "the file took the QUIC path" || bad "the phone did not choose QUIC for it"
  if [[ "$v" == "quic file send: delivered have=0" ]]; then ok "the Mac said the file is in its final place"; else bad "verdict '${v:-none}'"; fi
  check_mac_named "$name" "$size" "$mb MB"
  check_history "$name" "$size" out
  rm -f "$(mac_save)/$name"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
}

scenario_send2phone() {
  need_debug_mac
  local mb="${SEND_MB:-200}" size name from v; size=$((mb * 1000 * 1000)); name="ltm-send-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  [[ -n "${MEM:-}" ]] && watch_memory
  v="$(wait_mac_done "$from" "$(deliver_timeout "$size")")"; echo "   Mac: ${v:-no verdict}"
  [[ -n "${MEM:-}" ]] && judge_memory
  keep_log
  if [[ "$v" == "[QuicSendTest] done: 1 sent, 0 failed, 0 not sent" ]]; then ok "the Mac's own sender reports the file sent"; else bad "the Mac said '${v:-nothing}'"; fi
  phone_log | grep -q 'quic file: accepted' && ok "the phone's QUIC receiver took it (not the WebSocket path)" || bad "no 'quic file: accepted' in the phone log"
  check_phone_named "$name" "$size" "$mb MB"
  check_history "$name" "$size" in
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}

scenario_send2macresume() {
  need_debug_mac
  local mb="${RESUME_MB:-1024}" size name got=0 v have pid; size=$((mb * 1000 * 1000)); name="ltm-send-${RUN}r.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  rm -f "$(mac_save)/$name"; rm -f "${MAC_INBOX:?}"/*.qpart
  stage_phone_file "$name" "$size" || return
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  local q
  for _ in $(seq 1 240); do
    sleep 0.5
    q="$(ls "$MAC_INBOX"/*.qpart 2>/dev/null | head -1)"
    [[ -n "$q" ]] && got="$(mac_size "$q")"
    [[ "${got:-0}" -ge 200000000 ]] && break
  done
  [[ "${got:-0}" -ge 200000000 ]] || { bad "the transfer never reached 200 MB in the Mac's inbox (${got:-0} B)"; keep_log; return; }
  kill_phone_app
  sleep 2
  got="$(mac_size "$q")"
  echo "   killed the phone app with about $((got / 1000000)) MB in the Mac's inbox"
  [[ -n "$got" ]] && ok "the Mac kept the .qpart ($((got / 1000000)) MB)" || { bad "the .qpart is gone after the kill"; return; }
  "${ADB[@]}" logcat -c
  broadcast none; sleep 8
  wait_for_lan_up 90 || { bad "the LAN link did not come back after the restart"; keep_log; return; }
  stage_phone_file "$name" "$size" || return
  phone_send_staged "$name"
  v="$(wait_send_line 600)"; echo "   second try: ${v:-none}"
  keep_log
  have="$(echo "$v" | sed -n 's/.*have=\([0-9]*\)$/\1/p')"
  if [[ "${have:-0}" -gt 0 && $((have % 1048576)) -eq 0 && "$have" -le "$got" ]]; then ok "resumed after $((have / 1048576)) MiB (the Mac held $((got / 1000000)) MB when the phone was killed)"; else bad "have=${have:-none} is not a positive multiple of 1 MiB up to $got"; fi
  check_mac_named "$name" "$size" "$mb MB resumed"
  rm -f "$(mac_save)/$name"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
}

scenario_send2phoneresume() {
  need_debug_mac
  local mb="${RESUME_MB:-1024}" size name got=0 v pending="" from pid; size=$((mb * 1000 * 1000)); name="ltm-send-${RUN}r.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name' '$DOWNLOADS'/.pending*$name" >/dev/null 2>&1
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  for _ in $(seq 1 240); do
    sleep 0.5
    pending="$("${ADB[@]}" shell "ls -A '$DOWNLOADS' | grep '$name'" 2>/dev/null | head -1 | tr -d '\r')"
    [[ -n "$pending" ]] && got="$("${ADB[@]}" shell "stat -c %s '$DOWNLOADS/$pending'" 2>/dev/null | tr -d '\r')"
    [[ "${got:-0}" -ge 200000000 ]] && break
  done
  [[ "${got:-0}" -ge 200000000 ]] || { bad "the transfer never reached 200 MB on the phone (${got:-0} B)"; keep_log; return; }
  kill_phone_app
  sleep 2
  got="$("${ADB[@]}" shell "stat -c %s '$DOWNLOADS/$pending'" 2>/dev/null | tr -d '\r')"
  echo "   killed the phone app at about $((got / 1000000)) MB; the Mac's sender must give up on its own"
  v="$(wait_mac_done "$from" 120)"; echo "   Mac: ${v:-no verdict}"
  [[ "$v" == "[QuicSendTest] done: 0 sent, 1 failed, 0 not sent" ]] && ok "the Mac ended the interrupted file with an error, not a hang" || bad "the Mac said '${v:-nothing}'"
  "${ADB[@]}" logcat -c
  broadcast none; sleep 8
  wait_for_lan_up 90 || { bad "the LAN link did not come back after the restart"; keep_log; return; }
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  v="$(wait_mac_done "$from" 600)"; echo "   Mac, second try: ${v:-no verdict}"
  keep_log
  [[ "$v" == "[QuicSendTest] done: 1 sent, 0 failed, 0 not sent" ]] && ok "the second try went through" || bad "the Mac said '${v:-nothing}'"
  local have; have="$(phone_log | grep -o 'quic file: accepted, [0-9]* B, resume at [0-9]*' | tail -1 | sed -n 's/.*resume at \([0-9]*\)$/\1/p')"
  if [[ "${have:-0}" -gt 0 && $((have % 1048576)) -eq 0 && "$have" -le "$got" ]]; then ok "resumed after $((have / 1048576)) MiB (the phone held $((got / 1000000)) MB when it was killed)"; else bad "resume at ${have:-none} is not a positive multiple of 1 MiB up to $got"; fi
  check_phone_named "$name" "$size" "$mb MB resumed"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}

# ---- stage 2.7: one file on both paths ----

MAC_WS_TMP="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)LinkToMac-inbox"
phone_ws_partial_size() { "${ADB[@]}" shell "run-as $PKG sh -c 'stat -c %s cache/inbox/in-* 2>/dev/null | head -1'" 2>/dev/null | tr -d '\r'; }
mac_ws_partial_size() { local f; f="$(ls "$MAC_WS_TMP"/*.part 2>/dev/null | head -1)"; [[ -n "$f" ]] && mac_size "$f"; }
phone_pending_size() { # the QUIC partial of $1 in Downloads
  local pending; pending="$("${ADB[@]}" shell "ls -A '$DOWNLOADS' | grep '$1'" 2>/dev/null | head -1 | tr -d '\r')"
  [[ -n "$pending" ]] && "${ADB[@]}" shell "stat -c %s '$DOWNLOADS/$pending'" 2>/dev/null | tr -d '\r'
}
wait_size() { # "command args" that prints a size (word-split on purpose), bytes, seconds: waits until it reaches the number
  local got=0
  for _ in $(seq 1 $(($3 * 10))); do got="$($1)"; [[ "${got:-0}" -ge "$2" ]] && break; sleep 0.05; done   # polled as fast as adb answers: a LAN moves ~18 MB/s
  echo "${got:-0}"
}
wait_mac_complete() { # name, size, seconds: until the Mac's file has the whole size
  for _ in $(seq 1 $(($3 * 2))); do sleep 0.5; [[ "$(mac_size "$(mac_save)/$1")" == "$2" ]] && return 0; done
  return 1
}
relay_settle() { sleep 15; }   # the phone's relay link and the Mac's view of it need a moment after Wi-Fi goes

# The first QUIC connection after the Mac app (re)starts times out once (a known finding of stage 2.3, cause not found): a file sent right then
# silently goes the WebSocket way. These scenarios must START over QUIC, so a 1 MB file is sent first (up to three times) until the phone's
# receiver says it took one over QUIC.
warm_quic() {
  local i from
  for i in 1 2 3; do
    "${ADB[@]}" logcat -c
    from=$(( $(MAC_LOG_LINES) + 1 ))
    mac_send_test "ltm-warm-${RUN}-$i.bin" 1000000
    wait_mac_done "$from" 90 >/dev/null
    "${ADB[@]}" shell "rm -f '$DOWNLOADS'/ltm-warm-${RUN}-*.bin" >/dev/null 2>&1
    if phone_log | grep -q 'quic file: accepted'; then echo "   (QUIC is warm after $i warm-up file(s))"; return 0; fi
  done
  echo "   (QUIC did not warm up: the scenario may start over the WebSocket path)"; return 1
}   # the phone's relay link and the Mac's view of it need a moment after Wi-Fi goes

scenario_cross2phone() {
  need_debug_mac
  local mb="${CROSS_MB:-100}" size name from v got; size=$((mb * 1000 * 1000)); name="ltm-cross-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  warm_quic
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name' '$DOWNLOADS'/.pending*$name" >/dev/null 2>&1
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  got="$(wait_size "phone_pending_size $name" "${CROSS_AT:-8000000}" 120)"
  [[ "${got:-0}" -ge "${CROSS_AT:-8000000}" ]] || { bad "the transfer never reached ${CROSS_AT:-8000000} B over QUIC (${got:-0} B)"; keep_log; return; }
  wifi disable
  echo "   Wi-Fi off with about $((got / 1000000)) MB on the phone: the file must finish over the relay on its own"
  v="$(wait_mac_done "$from" 600)"; echo "   Mac: ${v:-no verdict}"
  keep_log
  [[ "$v" == "[QuicSendTest] done: 1 sent, 0 failed, 0 not sent" ]] && ok "the Mac's sender finished the file without any help" || bad "the Mac said '${v:-nothing}'"
  phone_log | grep -q 'quic file: accepted' && ok "the file began over QUIC" || bad "no 'quic file: accepted' in the phone log"
  phone_log | grep -q 'file: continuing a QUIC partial over the WebSocket path' && ok "the WebSocket path continued in the QUIC partial" || bad "the phone never continued the QUIC partial over the WebSocket path"
  wifi enable; mobile_data enable
  check_phone_named "$name" "$size" "$mb MB across both paths"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}

scenario_cross2mac() {
  need_debug_mac
  local mb="${CROSS_MB:-100}" size name got=0 q; size=$((mb * 1000 * 1000)); name="ltm-cross-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  warm_quic
  rm -f "$(mac_save)/$name"; rm -f "${MAC_INBOX:?}"/*.qpart
  stage_phone_file "$name" "$size" || return
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  mac_first_qpart() { q="$(ls "$MAC_INBOX"/*.qpart 2>/dev/null | head -1)"; [[ -n "$q" ]] && mac_size "$q"; }
  got="$(wait_size mac_first_qpart "${CROSS_AT:-8000000}" 120)"
  [[ "${got:-0}" -ge "${CROSS_AT:-8000000}" ]] || { bad "the transfer never reached ${CROSS_AT:-8000000} B over QUIC (${got:-0} B)"; keep_log; return; }
  wifi disable
  echo "   Wi-Fi off with about $((got / 1000000)) MB in the Mac's inbox: the file must finish over the relay on its own"
  wait_mac_complete "$name" "$size" 600 && ok "the Mac has the whole file" || { bad "the file never completed on the Mac"; keep_log; return; }
  sleep 3; keep_log
  phone_log | grep -q 'files: the link moved to the relay' && ok "the phone moved the same file to the WebSocket path" || bad "no 'the link moved to the relay' line in the phone log"
  wifi enable; mobile_data enable
  check_mac_named "$name" "$size" "$mb MB across both paths"
  rm -f "$(mac_save)/$name"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
}

scenario_crossback2phone() {
  need_debug_mac
  local mb="${CROSS_MB:-100}" size name from v got have; size=$((mb * 1000 * 1000)); name="ltm-cross-${RUN}b.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  warm_quic
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name' '$DOWNLOADS'/.pending*$name; run-as $PKG sh -c 'rm -f cache/inbox/in-*'" >/dev/null 2>&1
  wifi disable; relay_settle
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  got="$(wait_size phone_ws_partial_size "${CROSSBACK_AT:-20000000}" 120)"
  [[ "${got:-0}" -ge "${CROSSBACK_AT:-20000000}" ]] || { bad "the WebSocket transfer never reached ${CROSSBACK_AT:-20000000} B over the relay (${got:-0} B)"; keep_log; wifi enable; mobile_data enable; return; }
  mobile_data disable
  echo "   mobile data cut as well at about $((got / 1000000)) MB: the Mac's sender must give up"
  v="$(wait_mac_done "$from" 180)"; echo "   Mac: ${v:-no verdict}"
  [[ "$v" == "[QuicSendTest] done: 0 sent, 1 failed, 0 not sent" ]] && ok "the WebSocket transfer was interrupted" || bad "the Mac said '${v:-nothing}'"
  got="$(phone_ws_partial_size)"   # what the phone really holds now: the bound for `resume at` (the sample above was taken before the cut)
  keep_log
  "${ADB[@]}" logcat -c
  wifi enable; mobile_data enable
  wait_for_lan_up 90 || { bad "the LAN link did not come back"; return; }
  # On purpose no wait here: the relay needs up to 100 s to notice a phone that vanished without a goodbye, and the Mac must use the LAN the
  # phone just joined, not that stale relay entry (`PhoneLinks`, stage 2.11).
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  v="$(wait_mac_done "$from" 600)"; echo "   Mac, second try: ${v:-no verdict}"
  keep_log
  [[ "$v" == "[QuicSendTest] done: 1 sent, 0 failed, 0 not sent" ]] && ok "the same file went through over QUIC" || bad "the Mac said '${v:-nothing}'"
  phone_log | grep -q 'quic file: took over a WebSocket partial' && ok "QUIC took over the WebSocket partial" || bad "no 'took over a WebSocket partial' in the phone log"
  have="$(phone_log | grep -o 'quic file: accepted, [0-9]* B, resume at [0-9]*' | tail -1 | sed -n 's/.*resume at \([0-9]*\)$/\1/p')"
  if [[ "${have:-0}" -gt 0 && $((have % 1048576)) -eq 0 && "$have" -le "$got" ]]; then ok "QUIC resumed at $((have / 1048576)) MiB (the WebSocket path had $((got / 1000000)) MB)"; else bad "resume at ${have:-none} is not a positive multiple of 1 MiB up to $got"; fi
  check_phone_named "$name" "$size" "$mb MB across both paths"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}

scenario_crossback2mac() {
  need_debug_mac
  local mb="${CROSS_MB:-100}" size name got v have; size=$((mb * 1000 * 1000)); name="ltm-cross-${RUN}b.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with (open the app against Metro first)"; return; }
  warm_quic
  rm -f "$(mac_save)/$name" "${MAC_WS_TMP:?}"/*.part; rm -f "${MAC_INBOX:?}"/*.qpart
  wifi disable; relay_settle
  stage_phone_file "$name" "$size" || { wifi enable; mobile_data enable; return; }
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  got="$(wait_size mac_ws_partial_size "${CROSSBACK_AT:-20000000}" 120)"
  [[ "${got:-0}" -ge "${CROSSBACK_AT:-20000000}" ]] || { bad "the WebSocket transfer never reached ${CROSSBACK_AT:-20000000} B over the relay (${got:-0} B)"; keep_log; wifi enable; mobile_data enable; return; }
  mobile_data disable
  echo "   mobile data cut as well at about $((got / 1000000)) MB: the phone's sender must give up"
  for _ in $(seq 1 120); do sleep 0.5; phone_log | grep -q 'share: timed out waiting for ack' && break; done
  phone_log | grep -q 'share: timed out waiting for ack' && ok "the WebSocket transfer was interrupted" || bad "the phone's sender never gave up"
  got="$(mac_ws_partial_size)"   # what the Mac really holds now: the bound for `have` (the sample above was taken before the cut)
  keep_log
  "${ADB[@]}" logcat -c
  wifi enable; mobile_data enable
  wait_for_lan_up 90 || { bad "the LAN link did not come back"; return; }
  stage_phone_file "$name" "$size" || return
  phone_send_staged "$name"
  v="$(wait_send_line 600)"; echo "   second try: ${v:-none}"
  keep_log
  have="$(echo "$v" | sed -n 's/.*have=\([0-9]*\)$/\1/p')"
  if [[ "${have:-0}" -gt 0 && $((have % 1048576)) -eq 0 && "$have" -le "$got" ]]; then ok "QUIC resumed at $((have / 1048576)) MiB (the WebSocket path had $((got / 1000000)) MB on the Mac)"; else bad "have=${have:-none} is not a positive multiple of 1 MiB up to $got"; fi
  check_mac_named "$name" "$size" "$mb MB across both paths"
  rm -f "$(mac_save)/$name"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
}

# ---- stage 2.8: a file too big for the relay waits for the LAN ----

wait_log() { # pattern, seconds: until the phone logged it
  for _ in $(seq 1 $(($2 * 2))); do phone_log | grep -q "$1" && return 0; sleep 0.5; done
  return 1
}
check_have() { # bytes the transfer resumed at, bytes that were there when Wi-Fi went
  if [[ "${1:-0}" -gt 0 && $(($1 % 1048576)) -eq 0 ]]; then ok "it went on at $(($1 / 1048576)) MiB"; else bad "it went on at '${1:-nothing}', expected a positive multiple of 1 MiB"; fi
  [[ "${1:-0}" -ge $(($2 - 1048576)) ]] || bad "it lost data: $2 bytes were there"
}
check_steady() { # "command args" printing the partial's size: with the relay up nothing may arrive any more
  local a b; relay_settle; a="$($1)"; sleep 10; b="$($1)"
  if [[ -n "$a" && "$a" == "$b" ]]; then ok "nothing arrives while it waits ($((a / 1000000)) MB kept)"; else bad "the partial changed while waiting: ${a:-none} -> ${b:-none}"; fi
}
first_qpart_size() { local q; q="$(ls "$MAC_INBOX"/*.qpart 2>/dev/null | head -1)"; [[ -n "$q" ]] && mac_size "$q"; }

scenario_wait2mac() {
  need_debug_mac
  local mb="${WAIT_MB:-3000}" size name got have; size=$((mb * 1000 * 1000)); name="ltm-wait-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  [[ "$(qparts)" == "0" ]] || { bad "the Mac's inbox already holds a .qpart: this scenario could not tell its own from it"; return; }
  stage_phone_file "$name" "$size" || return
  warm_quic
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  got="$(wait_size first_qpart_size "${WAIT_AT:-200000000}" 120)"
  [[ "${got:-0}" -ge "${WAIT_AT:-200000000}" ]] || { bad "the transfer never got going over QUIC (${got:-0} B)"; keep_log; return; }
  wifi disable
  echo "   Wi-Fi off with about $((got / 1000000)) MB in the Mac's inbox"
  wait_log 'files: a file is waiting for the LAN' 60 && ok "the file waits" || bad "the phone never said the file is waiting"
  "${ADB[@]}" shell "run-as $PKG cat files/file-history.json" 2>/dev/null | grep -q '"status":"waitForLan"' && ok "the Files history says waitForLan" || bad "no waitForLan row in the Files history"
  check_steady first_qpart_size
  [[ -n "${ON_WAIT:-}" ]] && eval "$ON_WAIT"
  wifi enable
  wait_log 'files: the LAN is back, continuing 1 waiting file' 60 && ok "it went on by itself" || bad "it did not go on after Wi-Fi came back"
  wait_log 'quic file send: delivered' "$(deliver_timeout "$size")" || bad "it was never delivered (last: $(send_line))"
  keep_log
  have="$(send_line | grep -o 'have=[0-9]*' | cut -d= -f2)"; check_have "$have" "$got"
  phone_log | grep -q 'files: the link moved to the relay' && bad "the file was tried over the relay" || ok "the relay was never tried"
  check_mac_named "$name" "$size" "$mb MB with a wait"
  rm -f "$(mac_save)/$name"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
}

scenario_freeze2mac() {
  need_debug_mac
  local mb="${FREEZE_MB:-1500}" size name got have at; size=$((mb * 1000 * 1000)); name="ltm-freeze-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  [[ "$(qparts)" == "0" ]] || { bad "the Mac's inbox already holds a .qpart: this scenario could not tell its own from it"; return; }
  stage_phone_file "$name" "$size" || return
  warm_quic
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  got="$(wait_size first_qpart_size "${FREEZE_AT:-100000000}" 1200)"
  [[ "${got:-0}" -ge "${FREEZE_AT:-100000000}" ]] || { bad "the transfer never got going over QUIC (${got:-0} B)"; keep_log; return; }
  FROZEN_MAC="$(mac_debug_pid)"; kill -STOP "$FROZEN_MAC"; at="$(date +%s)"
  echo "   the Mac app is frozen with about $((got / 1000000)) MB in its inbox"
  wait_log 'files: a file is waiting for the LAN' 180 && ok "the file waits, $(($(date +%s) - at)) s after the freeze" || bad "the phone never said the file is waiting"
  phone_log | grep -o 'files: the Mac .*\|files: transport choice .*' | tail -2 | sed 's/^/   /'
  "${ADB[@]}" shell "run-as $PKG cat files/file-history.json" 2>/dev/null | grep -q '"status":"waitForLan"' && ok "the Files history says waitForLan" || bad "no waitForLan row in the Files history"
  thaw; at="$(date +%s)"
  wait_log 'files: the LAN is back, continuing 1 waiting file' 90 && ok "it went on by itself, $(($(date +%s) - at)) s after the thaw" || bad "it did not go on after the thaw"
  wait_log 'quic file send: delivered' "$(deliver_timeout "$size")" || bad "it was never delivered (last: $(send_line))"
  keep_log
  have="$(send_line | grep -o 'have=[0-9]*' | cut -d= -f2)"; check_have "$have" "$got"
  check_mac_named "$name" "$size" "$mb MB with a freeze"
  rm -f "$(mac_save)/$name"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
}
scenario_freeze2phone() {
  need_debug_mac
  local mb="${FREEZE_MB:-1500}" size name from v got have at; size=$((mb * 1000 * 1000)); name="ltm-freeze-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  warm_quic
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  got="$(wait_size "phone_pending_size $name" "${FREEZE_AT:-100000000}" 1200)"
  [[ "${got:-0}" -ge "${FREEZE_AT:-100000000}" ]] || { bad "the transfer never got going over QUIC (${got:-0} B)"; keep_log; return; }
  FROZEN_PHONE="$("${ADB[@]}" shell pidof "$PKG" | tr -d '\r')"; "${ADB[@]}" shell "run-as $PKG kill -STOP $FROZEN_PHONE"; at="$(date +%s)"
  echo "   the phone app is frozen with about $((got / 1000000)) MB on the phone"
  v=""; for _ in $(seq 1 360); do v="$(tail -n +"$from" "$MAC_LOG" | grep -o '\[QuicSendTest\] waiting: .*' | tail -1)"; [[ -n "$v" ]] && break; sleep 0.5; done
  [[ "$v" == "[QuicSendTest] waiting: 1" ]] && ok "the Mac's file waits, $(($(date +%s) - at)) s after the freeze" || bad "the Mac said '${v:-nothing}' instead of waiting"
  tail -n +"$from" "$MAC_LOG" | grep -q 'done: 0 sent, 0 failed, 0 not sent' && ok "and it is not a failure" || bad "the Mac reported: $(tail -n +"$from" "$MAC_LOG" | grep -o 'done: .*' | tail -1)"
  [[ "$("${ADB[@]}" shell pidof "$PKG" | tr -d '\r')" == "$FROZEN_PHONE" ]] || echo "   note: Android replaced the frozen process"
  from=$(( $(MAC_LOG_LINES) + 1 ))
  thaw
  v="$(wait_mac_done "$from" "$(deliver_timeout "$size")")"; keep_log
  [[ "$v" == "[QuicSendTest] done: 1 sent, 0 failed, 0 not sent" ]] && ok "it went on by itself and was delivered" || bad "the Mac said '${v:-nothing}'"
  have="$(phone_log | grep 'quic file: accepted' | tail -1 | grep -o 'resume at [0-9]*' | grep -o '[0-9]*$')"; check_have "$have" "$got"
  check_phone_named "$name" "$size" "$mb MB with a freeze"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}

SLEEP_FILE="ltm-sleep.bin"
sleep_staged() { [[ "$("${ADB[@]}" shell "run-as $PKG stat -c %s cache/outbox/$SLEEP_FILE" 2>/dev/null | tr -d '\r')" == "$1" ]]; }
scenario_sleepstage() {
  local size=$((${SLEEP_MB:-3000} * 1000 * 1000))
  sleep_staged "$size" || stage_phone_file "$SLEEP_FILE" "$size" || return
  sleep_staged "$size" && ok "$SLEEP_FILE ($size bytes) is on the phone" || bad "$SLEEP_FILE is not on the phone"
}
scenario_sleep2mac() {
  need_debug_mac
  local mb="${SLEEP_MB:-3000}" size got have last now_s slept=0 awake=0 limit v=""; size=$((mb * 1000 * 1000))
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  [[ "$(qparts)" == "0" ]] || { bad "the Mac's inbox already holds a .qpart: this scenario could not tell its own from it"; return; }
  rm -f "$(mac_save)/$SLEEP_FILE"
  sleep_staged "$size" || stage_phone_file "$SLEEP_FILE" "$size" || return
  warm_quic
  "${ADB[@]}" logcat -c
  phone_send_staged "$SLEEP_FILE"
  # 6000: about an hour of polling, so a slow Wi-Fi can still reach a late SLEEP_AT.
  got="$(wait_size first_qpart_size "${SLEEP_AT:-500000000}" 6000)"
  [[ "${got:-0}" -ge "${SLEEP_AT:-500000000}" ]] || { bad "the transfer never got going over QUIC (${got:-0} B)"; keep_log; return; }
  echo "   $(date +%T) putting the Mac to sleep with about $((got / 1000000)) MB in its inbox"
  last="$(date +%s)"; limit="$(deliver_timeout "$size")"
  pmset sleepnow >/dev/null
  # The clock jumps while the Mac sleeps: every gap is sleep. macOS may wake briefly on its own (Power Nap), so there can be several.
  while [[ "$awake" -lt "$limit" ]]; do
    sleep 5; now_s="$(date +%s)"
    if [[ $((now_s - last)) -gt 30 ]]; then
      slept=$((slept + now_s - last)); echo "   $(date +%T) awake after $((now_s - last)) s, the Mac holds $(($(first_qpart_size || echo 0) / 1000000)) MB"
    else awake=$((awake + now_s - last)); fi
    last="$now_s"
    v="$(send_line)"; [[ "$v" == *delivered* ]] && break
  done
  keep_log
  echo "   $(date +%T) verdict: ${v:-none}; asleep $slept s, awake $awake s"
  [[ "$slept" -ge "${SLEEP_MIN:-1700}" ]] && ok "the Mac slept $((slept / 60)) minutes" || bad "the Mac slept only $slept s"
  [[ "$v" == *delivered* ]] && ok "the file was delivered without any help" || bad "it was never delivered"
  have="$(grep -o 'quic file send: delivered have=[0-9]*' <<<"$v" | cut -d= -f2)"; check_have "$have" "$got"
  phone_log | grep -q 'files: the link moved to the relay' && bad "the file was tried over the relay" || ok "the relay was never tried"
  check_mac_named "$SLEEP_FILE" "$size" "$mb MB with a sleep"
  check_history "$SLEEP_FILE" "$size" out newest   # the name is fixed, so cancelled earlier tries leave rows
  rm -f "$(mac_save)/$SLEEP_FILE"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$SLEEP_FILE" 2>/dev/null
}

scenario_wait2phone() {
  need_debug_mac
  local mb="${WAIT_MB:-3000}" size name from v got have; size=$((mb * 1000 * 1000)); name="ltm-wait-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  warm_quic
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  got="$(wait_size "phone_pending_size $name" "${WAIT_AT:-200000000}" 180)"
  [[ "${got:-0}" -ge "${WAIT_AT:-200000000}" ]] || { bad "the transfer never got going over QUIC (${got:-0} B)"; keep_log; return; }
  wifi disable
  echo "   Wi-Fi off with about $((got / 1000000)) MB on the phone"
  v=""; for _ in $(seq 1 120); do v="$(tail -n +"$from" "$MAC_LOG" | grep -o '\[QuicSendTest\] waiting: .*' | tail -1)"; [[ -n "$v" ]] && break; sleep 0.5; done
  [[ "$v" == "[QuicSendTest] waiting: 1" ]] && ok "the Mac's file waits" || bad "the Mac said '${v:-nothing}' instead of waiting"
  tail -n +"$from" "$MAC_LOG" | grep -q 'done: 0 sent, 0 failed, 0 not sent' && ok "and it is not a failure" || bad "the Mac reported: $(tail -n +"$from" "$MAC_LOG" | grep -o 'done: .*' | tail -1)"
  check_steady "phone_pending_size $name"
  [[ -n "${ON_WAIT:-}" ]] && eval "$ON_WAIT"
  from=$(( $(MAC_LOG_LINES) + 1 ))
  wifi enable
  v="$(wait_mac_done "$from" "$(deliver_timeout "$size")")"; keep_log
  [[ "$v" == "[QuicSendTest] done: 1 sent, 0 failed, 0 not sent" ]] && ok "it went on by itself and was delivered" || bad "the Mac said '${v:-nothing}'"
  have="$(phone_log | grep 'quic file: accepted' | tail -1 | grep -o 'resume at [0-9]*' | grep -o '[0-9]*$')"; check_have "$have" "$got"
  check_phone_named "$name" "$size" "$mb MB with a wait"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}

# --- stage 2.9: cancelling from either side, and folders ---
mac_url() { open -g -a "$(mac_app)" "linktomac://$1"; }
mac_state() { # "incoming=<percent or -1> cancellable=<0|1> notes=<n> battery=<percent or -1> partials=<n>", asked through a debug URL
  local from; from=$(( $(MAC_LOG_LINES) + 1 )); mac_url transfer-state
  for _ in $(seq 1 20); do
    sleep 0.25
    tail -n +"$from" "$MAC_LOG" | grep -o 'state: incoming=.*' | tail -1 | grep . && return
  done
}
phone_partials() { "${ADB[@]}" logcat -c; debug_broadcast expo.modules.selfadb.PARTIALS; sleep 1; phone_log | grep -o 'partials=[0-9]*' | tail -1 | cut -d= -f2; }
phone_transfer_bars() { "${ADB[@]}" shell dumpsys notification --noredact | grep -c 'android.title=String (Receiving from your Mac)'; }
phone_save_errors() { "${ADB[@]}" shell dumpsys notification --noredact | grep -A1 "android.title=String (Couldn't save file)" | grep -c "$1"; }
expect_have() { # verdict's have, bytes held when it stopped
  if [[ "${1:-0}" -gt 0 && $(($1 % 1048576)) -eq 0 && "$1" -le "$2" ]]; then ok "sent again: it resumed at $(($1 / 1048576)) MiB"; else bad "sent again: have=${1:-none}, expected a positive multiple of 1 MiB up to $2"; fi
}

stop_to_mac() { # who: send (the phone cancels) | receive (the Mac cancels)
  need_debug_mac
  local who="$1" mb="${SEND_MB:-200}" size name v got have want st; size=$((mb * 1000 * 1000)); name="ltm-$who-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  [[ "$(qparts)" == "0" ]] || { bad "the Mac's inbox already holds a .qpart: this scenario could not tell its own from it"; return; }
  stage_phone_file "$name" "$size" || return
  warm_quic
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  got="$(wait_size first_qpart_size "${CANCEL_AT:-40000000}" 120)"
  [[ "${got:-0}" -ge "${CANCEL_AT:-40000000}" ]] || { bad "the transfer never got going over QUIC (${got:-0} B)"; keep_log; return; }
  st="$(mac_state)"; echo "   the Mac while receiving: $st"
  [[ "$st" == *"cancellable=1"* && "$st" != *"incoming=-1"* ]] && ok "the Mac shows the arriving file with a Cancel button" || bad "the Mac's state is '$st'"
  if [[ "$who" == send ]]; then debug_broadcast expo.modules.selfadb.CANCEL_SEND; want="quic file send: cancelled"
  else mac_url cancel-receive; want="quic file send: refused cancelled"; fi
  v="$(wait_send_line 20)"; echo "   verdict: ${v:-none}"
  [[ "$v" == "$want"* ]] && ok "the phone's sender says so" || bad "expected '$want', got '${v:-none}'"
  sleep 8
  got="$(first_qpart_size)"; keep_log
  [[ "$(phone_log | grep -c 'files: transport choice')" == "1" ]] && ok "the file was not sent again by itself" || bad "the phone started it again"
  sleep 2; [[ "$(first_qpart_size)" == "$got" && "$got" -lt "$size" ]] && ok "nothing more arrives ($((got / 1000000)) MB kept)" || bad "the partial moved or is whole: $got"
  "${ADB[@]}" shell "run-as $PKG cat files/file-history.json" 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); d=d if isinstance(d,list) else d.get("items",[]); r=[e for e in d if e["name"]==sys.argv[1]]; print(r[0]["status"] if r else "missing")' "$name" | grep -qx cancelled && ok "the phone's row says cancelled" || bad "the phone's row does not say cancelled"
  st="$(mac_state)"; [[ "$st" == *"incoming=-1"*"partials=1" ]] && ok "the Mac shows no transfer and one incomplete file" || bad "the Mac's state is '$st'"
  [[ -n "${ON_PARTIAL:-}" ]] && eval "$ON_PARTIAL"
  stage_phone_file "$name" "$size" || return
  "${ADB[@]}" logcat -c
  phone_send_staged "$name"
  v="$(wait_send_line 300)"; echo "   second try: ${v:-none}"; keep_log
  have="$(echo "$v" | sed -n 's/.*delivered have=\([0-9]*\)$/\1/p')"; expect_have "$have" "$got"
  check_mac_named "$name" "$size" "$mb MB"
  sleep 1; st="$(mac_state)"; [[ "$st" == *"partials=0" ]] && ok "the incomplete file is gone from the Mac's list" || bad "the Mac's state is '$st'"
  rm -f "$(mac_save)/$name"
  "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
}

stop_to_phone() { # who: send (the Mac cancels) | receive (the phone cancels)
  need_debug_mac
  local who="$1" mb="${SEND_MB:-200}" size name v got have from; size=$((mb * 1000 * 1000)); name="ltm-$who-${RUN}.bin"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  [[ "$(phone_partials)" == "0" ]] || { bad "the phone already holds an incomplete file"; return; }
  warm_quic
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  got="$(wait_size "phone_pending_size $name" "${CANCEL_AT:-40000000}" 120)"
  [[ "${got:-0}" -ge "${CANCEL_AT:-40000000}" ]] || { bad "the transfer never got going over QUIC (${got:-0} B)"; keep_log; return; }
  [[ "$(phone_transfer_bars)" -ge 1 ]] && ok "the phone shows the progress notification" || bad "no progress notification while receiving"
  if [[ "$who" == send ]]; then mac_url cancel-send; else debug_broadcast expo.modules.selfadb.CANCEL_RECEIVE; fi
  v="$(wait_mac_done "$from" 20)"; echo "   Mac: ${v:-no verdict}"
  [[ "$v" == "[QuicSendTest] done: 0 sent, 0 failed, 0 not sent" ]] && ok "the Mac's batch ended without an error" || bad "the Mac said '${v:-nothing}'"
  sleep 8
  got="$(phone_pending_size "$name")"; keep_log
  [[ "$(phone_log | grep -c 'quic file: accepted')" == "1" ]] && ok "the file was not sent again by itself" || bad "the Mac started it again"
  sleep 2; [[ "$(phone_pending_size "$name")" == "$got" && "$got" -lt "$size" ]] && ok "nothing more arrives ($((got / 1000000)) MB kept)" || bad "the partial moved or is whole: $got"
  [[ "$(phone_transfer_bars)" == "0" ]] && ok "the progress notification is gone" || bad "a progress notification is still up"
  [[ "$(phone_save_errors "$name")" == "0" ]] && ok "and no error notification" || bad "the phone says it couldn't save the file"
  "${ADB[@]}" shell "run-as $PKG cat files/file-history.json" 2>/dev/null | grep -q "$name" && bad "a cancelled file is in the phone's history" || ok "and no history row"
  [[ "$(phone_partials)" == "1" ]] && ok "the phone lists one incomplete file" || bad "the phone does not list exactly one incomplete file"
  [[ -n "${ON_PARTIAL:-}" ]] && eval "$ON_PARTIAL"
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_send_test "$name" "$size"
  v="$(wait_mac_done "$from" 300)"; echo "   second try: ${v:-none}"; keep_log
  have="$(phone_log | grep 'quic file: accepted' | tail -1 | grep -o 'resume at [0-9]*' | grep -o '[0-9]*$')"; expect_have "$have" "$got"
  check_phone_named "$name" "$size" "$mb MB"
  [[ "$(phone_partials)" == "0" ]] && ok "the incomplete file is gone from the phone's list" || bad "the phone still lists an incomplete file"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}
scenario_cancel2mac() { stop_to_mac send; }
scenario_reject2mac() { stop_to_mac receive; }
scenario_cancel2phone() { stop_to_phone send; }
scenario_reject2phone() { stop_to_phone receive; }

folder_sha() { echo "$1" | sort | uniq -c | awk '{print $1" "$2}'; }   # hashes, one per line -> "<count> <hash>" per different hash
scenario_folder2mac() {
  need_debug_mac
  local n="${FOLDER_N:-50}" size="${FOLDER_SIZE:-300000}" dir="ltm-folder-${RUN}" i local_dir got dest
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  dest="$(mac_save)/$dir"; [[ ! -e "$dest" ]] || { bad "$dest exists already"; return; }
  local_dir="$(mktemp -d)"; mkdir "$local_dir/$dir"
  python3 -c 'import sys; b=bytes((i*31+7)%251 for i in range(int(sys.argv[2]))); [open("%s/file-%03d.bin"%(sys.argv[1],i),"wb").write(b) for i in range(1,int(sys.argv[3])+1)]' "$local_dir/$dir" "$size" "$n"
  "${ADB[@]}" push "$local_dir/$dir" /data/local/tmp/ >/dev/null; rm -r "${local_dir:?}"
  "${ADB[@]}" shell "chmod -R a+rX /data/local/tmp/$dir; run-as $PKG sh -c 'mkdir -p cache/outbox && cp -r /data/local/tmp/$dir cache/outbox/'; rm -r /data/local/tmp/$dir"
  "${ADB[@]}" logcat -c
  debug_broadcast expo.modules.selfadb.SEND_FOLDER --es name "$dir"
  for _ in $(seq 1 120); do [[ "$(phone_log | grep -c 'quic file send: delivered')" -ge "$n" ]] && break; sleep 0.5; done
  sleep 1; keep_log
  [[ "$(phone_log | grep -c 'quic file send: delivered')" == "$n" ]] && ok "$n files delivered over QUIC" || bad "$(phone_log | grep -c 'quic file send: delivered') of $n delivered"
  got="$(folder_sha "$(shasum -a 256 "$dest"/*.bin 2>/dev/null | awk '{print $1}')")"
  [[ "$got" == "$n $(pattern_sha "$size")" ]] && ok "all $n are in the folder with the right SHA-256" || bad "the folder holds: $got"
  [[ "$(mac_state)" == *"incoming=-1"*"partials=0" ]] && ok "no transfer and nothing incomplete is left on the Mac" || bad "the Mac's state is '$(mac_state)'"
  rm -f "${dest:?}"/file-*.bin; rmdir "$dest" 2>/dev/null
  "${ADB[@]}" shell "run-as $PKG sh -c 'rmdir cache/outbox/$dir'" >/dev/null 2>&1
}

scenario_folder2phone() {
  need_debug_mac
  local n="${FOLDER_N:-50}" size="${FOLDER_SIZE:-300000}" dir="ltm-folder-${RUN}" from v got notes
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 ))
  mac_url "send-test-folder?name=$dir&count=$n&size=$size"
  v="$(wait_mac_done "$from" 120)"; echo "   Mac: ${v:-no verdict}"; sleep 1; keep_log
  [[ "$v" == "[QuicSendTest] done: $n sent, 0 failed, 0 not sent" ]] && ok "one batch: $n sent" || bad "the Mac said '${v:-nothing}'"
  [[ "$(tail -n +"$from" "$MAC_LOG" | grep -c '\[QuicSendTest\] done:')" == "1" ]] && ok "one summary" || bad "more than one summary"
  [[ "$(phone_log | grep -c 'quic file: accepted')" == "$n" ]] && ok "all over QUIC" || bad "$(phone_log | grep -c 'quic file: accepted') of $n over QUIC"
  got="$(folder_sha "$("${ADB[@]}" shell "sha256sum '$DOWNLOADS/$dir'/*.bin" 2>/dev/null | awk '{print $1}')")"
  [[ "$got" == "$n $(pattern_sha "$size")" ]] && ok "all $n are in the folder with the right SHA-256" || bad "the folder holds: $got"
  # Files of the 30 s before this one count in too (one burst), so the number is at least n.
  notes="$("${ADB[@]}" shell dumpsys notification --noredact | sed -n 's/.*android.text=String (\([0-9]*\) files.*/\1/p' | sort -un | tr '\n' ' ')"
  [[ "$notes" =~ ^[0-9]+\ $ && "${notes% }" -ge "$n" ]] && ok "one notification counts them (${notes% } files)" || bad "expected one notification with at least $n files, got '${notes}'"
  [[ "$(phone_transfer_bars)" == "0" && "$(phone_partials)" == "0" ]] && ok "no progress bar and nothing incomplete is left" || bad "a progress bar or an incomplete file is left"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$dir'/file-*.bin; rmdir '$DOWNLOADS/$dir'" >/dev/null 2>&1
}

# ---- stage 3.2: the phone's screen ----

cast_from() { CAST_FROM=$(( $(MAC_LOG_LINES) + 1 )); }
cast_line() { tail -n +"$CAST_FROM" "$MAC_LOG" | grep -o '\[CastTest\] .*' | grep -vE '\] (VIDEO|KEY|RECORDED|WINDOW|DECODE|PICTURE|PACE|LATENCY|APP|HINT) ' | tail -1 | cut -c12-; }
cast_says() { # text, seconds: until the Mac says it (only what was said since cast_from counts)
  for _ in $(seq 1 $(($2 * 4))); do tail -n +"$CAST_FROM" "$MAC_LOG" | grep -qF "[CastTest] $1" && return 0; sleep 0.25; done; return 1
}
cast_ask() { forget_log; cast_from; mac_url "cast${CAST_QUERY:-}"; }
phone_says() { for _ in $(seq 1 $(($2 * 4))); do phone_log | grep -qF "$1" && return 0; sleep 0.25; done; return 1; }
notif_up() { "${ADB[@]}" shell cmd notification list | grep -qF "|$PKG|$1|"; }   # the ones that are up; dumpsys also lists those that are gone
capture_up() { [[ -n "$("${ADB[@]}" shell dumpsys activity services "$PKG" | grep 'ServiceRecord.*CaptureService')" ]]; }
consent_up() { "${ADB[@]}" shell dumpsys window | grep -E 'mCurrentFocus|mFocusedApp' | grep -qE 'MediaProjection|CastConsent'; }
within() { # seconds, command...: until the command FAILS; prints how long it took
  local n="$1" t0; shift; t0="$(python3 -c 'import time; print(time.time())')"
  for _ in $(seq 1 $((n * 5))); do "$@" || { python3 -c "import time; print(round(time.time()-$t0,1))"; return 0; }; sleep 0.1; done; return 1
}
tell() { echo "   >> $1"; osascript -e "display notification \"$1\" with title \"Link to Mac testi\" sound name \"Glass\"" >/dev/null 2>&1; }
open_consent() { "${ADB[@]}" shell am start -n "$PKG/expo.modules.selfadb.quic.CastConsentActivity" >/dev/null 2>&1; }
cast_yes() { # what the person should do: asks, gets a yes, checks that it is open
  cast_ask; phone_says 'quic: asking the user' 10 || { bad "the phone never asked"; return 1; }
  [[ "${2:-}" == tap ]] || open_consent
  tell "$1"
  cast_says 'Connected. Your phone is sharing its screen.' 60 && ok "yes: the session is open" || { bad "the Mac says '$(cast_line)'"; return 1; }
  capture_up && phone_log | grep -q 'cast: sharing' && ok "the capture runs" || bad "no capture on the phone"
}
cast_over() { # what the Mac must say, what ended it
  cast_says "$1" 15 && ok "$2: the Mac says '$1'" || bad "$2: the Mac says '$(cast_line)'"
  phone_says 'capture: ended' 5; capture_up && bad "$2: the capture still runs" || ok "$2: the capture is over ($(phone_log | grep -o 'capture: ended.*' | tail -1))"
  phone_says 'quic: session closed' 5 && ok "$2: the session is closed on the phone" || bad "$2: the phone still holds the session"
}

cast_auto() {
  local name size from v t
  echo "-- no LAN"; wifi disable; relay_settle; cast_ask
  cast_says 'Needs your phone on the same Wi-Fi.' 5 && ok "off the LAN the Mac says so at once" || bad "the Mac says '$(cast_line)'"
  phone_log | grep -q 'quic request received' && bad "the phone was asked anyway" || ok "the phone hears nothing"
  wifi enable; wait_for_lan_up 60 || { bad "the LAN link did not come back"; return; }; sleep 2

  echo "-- Decline"; cast_ask; phone_says 'quic: asking the user' 10; sleep 1; notif_up 1007 && ok "the phone shows the request" || bad "no request notification"
  debug_broadcast expo.modules.selfadb.NOTIF_ACTION --ei id 1007 --es title Decline
  cast_says 'Declined on your phone.' 5 && ok "Decline reaches the Mac" || bad "the Mac says '$(cast_line)'"
  sleep 1; notif_up 1007 && bad "the request is still shown" || ok "the request is gone"; capture_up && bad "something captures" || ok "nothing captures"

  echo "-- the Mac gives up"; cast_ask; phone_says 'quic: asking the user' 10; open_consent; sleep 2.5; consent_up && ok "Android's consent screen is open" || bad "the consent screen did not open"
  mac_url cast-stop; t="$(within 5 consent_up)" && ok "the consent screen closed by itself after ${t} s" || bad "the consent screen stayed"
  notif_up 1007 && bad "the request is still shown" || ok "the request is gone"; cast_says 'Idle' 3 && ok "the Mac is idle again" || bad "the Mac says '$(cast_line)'"; capture_up && bad "something captures" || ok "nothing captures"

  echo "-- nobody answers (60 s)"; cast_ask; cast_says 'Tap the notification on your phone. No notification?' 9 && ok "after 5 s the Mac says what to do" || bad "no hint"
  cast_says 'Nobody answered on your phone.' 62 && ok "after 60 s the Mac gives up" || bad "the Mac says '$(cast_line)'"
  sleep 1.5; notif_up 1007 && bad "the request is still shown" || ok "the request is gone"

  echo "-- a file is under way"; name="ltm-cast-${RUN}.bin"; size=300000000; from=$(( $(MAC_LOG_LINES) + 1 )); "${ADB[@]}" logcat -c; mac_send_test "$name" "$size"
  wait_size "phone_pending_size $name" 5000000 60 >/dev/null; cast_from; mac_url cast
  cast_says 'A file is being transferred. Try again when it is done.' 5 && ok "a running transfer is not interrupted" || bad "the Mac says '$(cast_line)'"
  v="$(wait_mac_done "$from" 300)"; [[ "$v" == *"1 sent, 0 failed"* ]] && ok "the file arrived" || bad "the Mac's sender says '$v'"
  check_phone_named "$name" "$size" "the file beside the request"; "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name'" >/dev/null 2>&1
}

cast_user() {
  local name size from v t
  echo "-- yes, right after a file (its idle session makes room)"; name="ltm-cast-${RUN}w.bin"; from=$(( $(MAC_LOG_LINES) + 1 )); mac_send_test "$name" 1000000; wait_mac_done "$from" 60 >/dev/null
  cast_yes "1/5: Telefondaki 'Your Mac wants to see this screen' bildirimine dokun, sonra Şimdi başlat" tap || return
  sleep 42; [[ "$(cast_line)" == Connected* ]] && capture_up && ok "still open after 42 s of nothing" || bad "it did not last: the Mac says '$(cast_line)'"
  size=50000000; name="ltm-cast-${RUN}d.bin"; from=$(( $(MAC_LOG_LINES) + 1 )); mac_send_test "$name" "$size"; v="$(wait_mac_done "$from" 120)"; [[ "$v" == *"1 sent, 0 failed"* ]] || bad "Mac -> phone during the share: '$v'"
  check_phone_named "$name" "$size" "Mac -> phone during the share"; "${ADB[@]}" shell "rm -f '$DOWNLOADS/$name' '$DOWNLOADS/ltm-cast-${RUN}w.bin'" >/dev/null 2>&1
  name="ltm-cast-${RUN}u.bin"; stage_phone_file "$name" "$size" && { phone_send_staged "$name"; wait_send_line 120 >/dev/null; check_mac_named "$name" "$size" "phone -> Mac during the share"; rm -f "$(mac_save)/$name"; "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null; }
  [[ "$(cast_line)" == Connected* ]] && ok "the share went on through both files" || bad "the Mac says '$(cast_line)'"
  mac_url cast-stop; t="$(within 5 capture_up)" && ok "stopped on the Mac: the capture ended after ${t} s (limit 2)" || bad "stopped on the Mac: the capture goes on"
  python3 -c "import sys; sys.exit(0 if ${t:-9} <= 2.3 else 1)" || bad "that took too long"; phone_says 'quic: session closed' 3 && ok "the phone closed the session" || bad "the phone still holds the session"; cast_says 'Idle' 3 && ok "the Mac is idle again" || bad "the Mac says '$(cast_line)'"

  echo "-- no, on Android's own screen"; cast_ask; phone_says 'quic: asking the user' 10; open_consent; tell "2/5: İptal'e dokun"
  cast_says 'Declined on your phone.' 58 && ok "a no reaches the Mac" || bad "the Mac says '$(cast_line)'"; capture_up && bad "something captures" || ok "nothing captures"; notif_up 1007 && bad "the request is still shown" || ok "the request is gone"

  echo "-- stopped on the phone"; cast_yes "3/5: Şimdi başlat'a dokun" && { sleep 1; tell "3/5: Şimdi telefondan durdur: durum çubuğundaki paylaşım simgesi ya da bildirim panelindeki Durdur"; for _ in $(seq 1 90); do phone_log | grep -q 'capture: ended' && break; sleep 1; done; cast_over 'Stopped on your phone.' "stopped on the phone"; }

  echo "-- the screen goes off"; cast_yes "4/5: Şimdi başlat'a dokun" && { sleep 1; "${ADB[@]}" shell input keyevent SLEEP; cast_over 'Stopped on your phone.' "screen off"; "${ADB[@]}" shell input keyevent WAKEUP; tell "Telefonun kilidini aç"; for _ in $(seq 1 120); do "${ADB[@]}" shell dumpsys window | grep -q 'isKeyguardShowing=false' && break; sleep 1; done; sleep 2; wait_for_lan_up 60; }

  echo "-- the Wi-Fi goes"; cast_yes "5/5: Son kez Şimdi başlat'a dokun" && { sleep 1; wifi disable; cast_over 'The connection to your phone was lost.' "Wi-Fi off"; wifi enable; wait_for_lan_up 60 && ok "linked directly again" || bad "the LAN link did not come back"; }
}

scenario_cast() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" shell svc power stayon usb
  [[ "${CAST_PART:-}" == user ]] || cast_auto
  [[ "${CAST_PART:-}" == auto ]] || cast_user
  keep_log; "${ADB[@]}" shell svc power stayon false
}

# ---- stage 3.3: the encoder ----

motion() { "${ADB[@]}" shell am start -n "$PKG/expo.modules.selfadb.MotionActivity" "$@" >/dev/null 2>&1; }
enc() { debug_broadcast "expo.modules.selfadb.ENC_$1" "${@:2}"; }
enc_configs() { phone_log | grep -c 'encoder: now '; }
enc_config() { phone_log | grep -o 'encoder: now .*' | tail -1 | cut -c14-; }
enc_stats() { # [--ez steady true]: what was measured since ENC_MARK
  local n; n="$(phone_log | grep -c 'encoder: STATS')"; enc STATS "$@"
  for _ in $(seq 1 20); do sleep 0.25; [[ "$(phone_log | grep -c 'encoder: STATS')" -gt "$n" ]] && break; done
  phone_log | grep -o 'encoder: STATS .*' | tail -1
}
val() { sed -n "s/.* $2=\([0-9.-]*\).*/\1/p" <<<" $1 "; }
num() { python3 -c "import sys; sys.exit(0 if $1 else 1)" 2>/dev/null; }

enc_moving() { # seconds, label, frames in a hundred that may be lost (default 0): a steadily moving screen
  local st; motion --es mode motion --es turn portrait; sleep 5; enc MARK; sleep "$1"; st="$(enc_stats --ez steady true)"; echo "   $2: $st"
  num "$(val "$st" median) <= 30" && ok "$2: median $(val "$st" median) ms (limit 30)" || bad "$2: median '$(val "$st" median)' ms"
  num "$(val "$st" fps) >= 59" && ok "$2: $(val "$st" fps) frames a second" || bad "$2: '$(val "$st" fps)' frames a second"
  num "$(val "$st" dropped) <= ${3:-0} * $(val "$st" frames) / 100" && ok "$2: $(val "$st" dropped) frames dropped (limit ${3:-0} in a hundred, panel $(hz_now) Hz)" || bad "$2: $(val "$st" dropped) frames dropped (panel $(hz_now) Hz)"
}

enc_still() { # key frames asked for on a still screen, and the first frame after one
  local i n ms before st
  echo "-- a key frame asked for on a still screen"; motion --es mode still; sleep 4; n=0
  for i in 1 2 3 4 5 6 7 8 9 10; do before="$(phone_log | grep -c 'encoder: key frame after')"; enc KEY; sleep $((2 + i % 3))
    [[ "$(phone_log | grep -c 'encoder: key frame after')" -gt "$before" ]] || { bad "try $i: no key frame"; continue; }
    ms="$(phone_log | grep -o 'encoder: key frame after [0-9]*' | tail -1 | grep -o '[0-9]*$')"; echo "   try $i: $ms ms"; [[ "$ms" -le 200 ]] && n=$((n + 1)) || bad "try $i: $ms ms (limit 200)"; done
  [[ "$n" == 10 ]] && ok "10 of 10 key frames within 200 ms on a still screen"

  echo "-- from still to moving"; motion --es mode still; sleep 3; enc MARK
  for i in $(seq 1 15); do sleep 2.6; motion --es mode motion; sleep 0.6; motion --es mode still; done; sleep 1; st="$(enc_stats)"; echo "   woke $(val "$st" woke) times, median $(val "$st" wake_median) ms"
  num "$(val "$st" woke) >= 15" || bad "only $(val "$st" woke) wake-ups were seen"; num "$(val "$st" slowest_wake) <= 50" && ok "the first frame after a still screen: slowest $(val "$st" slowest_wake) ms (limit 50)" || bad "the slowest first frame took $(val "$st" slowest_wake) ms"
}

enc_60hz() { # Android loses a few frames there whatever the encoder is told (stage 3.3)
  local hz st
  echo "-- a panel that runs at 60 Hz"; motion --es mode motion --ei hz 60; sleep 4; "${ADB[@]}" shell dumpsys gfxinfo "$PKG" reset >/dev/null; enc MARK; sleep 30; hz="$(hz_now)"; st="$(enc_stats --ez steady true)"
  echo "   panel $hz Hz: fps $(val "$st" fps), median $(val "$st" median) ms, dropped $(val "$st" dropped) of $(val "$st" frames), the pattern itself was late $(late_draws) times"
  num "$(val "$st" dropped) <= 0.01 * $(val "$st" frames)" && ok "less than one frame in a hundred is lost on a 60 Hz panel" || bad "$(val "$st" dropped) frames lost on a 60 Hz panel"
}

enc_hevc() { # what to ask the user: the Mac wishes for HEVC at 720
  echo "-- HEVC at 720"; motion --es mode motion --es turn portrait; sleep 1
  CAST_QUERY="?codecs=hevc,h264&max_res=720" cast_yes "$1" || return
  phone_says 'encoder: now ' 10; [[ "$(enc_config)" == "hevc 720x1560 at 60 fps" ]] && ok "the Mac's wish is met: $(enc_config)" || bad "the encoder says '$(enc_config)'"
  enc_moving 20 "HEVC 720" 1; mac_url cast-stop; within 5 capture_up >/dev/null && ok "stopped on the Mac" || bad "the capture goes on"; phone_says 'encoder: stopped' 5 && ok "the encoder is gone" || bad "the encoder still runs"
  "${ADB[@]}" shell input keyevent HOME; keep_log
}

scenario_castenc() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" shell svc power stayon false
  local st i n ms turn want before t0
  stream_log
  [[ "${ENC_PART:-all}" == hevc ]] && { enc_hevc "Tek onay: Şimdi başlat'a dokun"; return; }
  motion --es mode motion --es turn portrait; sleep 1
  cast_yes "1/2: Şimdi başlat'a dokun, sonra telefona dokunma" || return
  phone_says 'encoder: now ' 10; [[ "$(enc_config)" == *" 1080x2340 at 60 fps" ]] && ok "the encoder runs: $(enc_config)" || bad "the encoder says '$(enc_config)' (expected h264 1080x2340 at 60 fps on a 1440x3120 screen)"

  t0="$(temperature)"; echo "-- a moving screen, ${ENC_SECONDS:-180} s"; enc_moving "${ENC_SECONDS:-180}" "1080p60"; echo "   the battery went from $t0 to $(temperature) degrees"

  enc_still
  enc_60hz

  echo "-- four turns"; motion --es mode motion --ei hz 0; sleep 1
  for turn in landscape portrait reverse portrait; do before="$(enc_configs)"; motion --es turn "$turn"; sleep 4
    [[ "$turn" == portrait ]] && want="h264 1080x2340 at 60 fps" || want="h264 2340x1080 at 60 fps"
    ms="$(phone_log | grep -o 'encoder: first frame [0-9]* ms' | tail -1 | grep -oE '[0-9]+')"
    if [[ "$(enc_configs)" == $((before + 1)) && "$(enc_config)" == "$want" && "${ms:-9999}" -le 1000 ]]; then ok "$turn: one new encoder, $(enc_config), going on after $ms ms"; else bad "$turn: $(( $(enc_configs) - before )) new encoder(s), '$(enc_config)', after '${ms:-?}' ms"; fi; done

  echo "-- longer than the screen's timeout"; motion --es mode still; SCREEN_TIMEOUT="$("${ADB[@]}" shell settings get system screen_off_timeout | tr -d '\r')"; "${ADB[@]}" shell settings put system screen_off_timeout 15000; sleep 40
  "${ADB[@]}" shell dumpsys power | grep -q 'mWakefulness=Awake' && ok "the screen is still on after 40 s with a timeout of 15 s" || bad "the screen went off"
  [[ "$(cast_line)" == Connected* ]] && ok "and the share goes on" || bad "the Mac says '$(cast_line)'"; want="$SCREEN_TIMEOUT"; screen_timeout_back
  [[ "$("${ADB[@]}" shell settings get system screen_off_timeout | tr -d '\r')" == "$want" ]] && ok "the timeout is back at $want ms" || bad "the screen timeout was not put back"

  echo "-- the power key"; "${ADB[@]}" shell input keyevent SLEEP; cast_over 'Stopped on your phone.' "screen off"; phone_says 'encoder: stopped' 5 && ok "the encoder is gone" || bad "the encoder still runs"
  "${ADB[@]}" shell dumpsys display | grep -q 'link-to-mac' && bad "the virtual display is still there" || ok "the virtual display is gone"
  "${ADB[@]}" shell dumpsys power | grep -q 'LinkToMac:screen-sharing.*ACQ\|SCREEN_DIM_WAKE_LOCK.*LinkToMac' && bad "the phone is still kept awake" || ok "the phone may sleep again"
  keep_log; "${ADB[@]}" shell input keyevent WAKEUP; tell "Telefonun kilidini aç"; for _ in $(seq 1 120); do "${ADB[@]}" shell dumpsys window | grep -q 'isKeyguardShowing=false' && break; sleep 1; done; sleep 2; wait_for_lan_up 60

  enc_hevc "2/2: Son kez Şimdi başlat'a dokun"
}

hz_now() { "${ADB[@]}" shell dumpsys display | grep -oE 'renderFrameRate [0-9.]+' | head -1 | cut -d' ' -f2 | cut -d. -f1; }
late_draws() { "${ADB[@]}" shell dumpsys gfxinfo "$PKG" | grep -m1 'Number Missed Vsync' | grep -oE '[0-9]+'; }   # frames the pattern itself was late with
temperature() { "${ADB[@]}" shell dumpsys battery | awk '/^ *temperature:/{printf "%.1f", $2/10; exit}'; }

scenario_castenc2() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" shell svc power stayon usb
  local round codec res st hz t0
  stream_log; motion --es mode motion --es turn portrait --ei hz 0; sleep 1
  cast_yes "Tek onay: Şimdi başlat'a dokun, sonra telefona dokunma" || return
  phone_says 'encoder: now ' 10; t0="$(temperature)"
  echo "-- a moving screen, ${ENC_SECONDS:-180} s"; enc_moving "${ENC_SECONDS:-180}" "1080p60"; echo "   the battery went from $t0 to $(temperature) degrees"
  enc_still
  enc_60hz
  if [[ "${ENC_ROUNDS:-0}" -gt 0 ]]; then
    echo "-- the settings side by side, 20 s each"; motion --es mode motion --ei hz 0; sleep 1
    for round in $(seq 1 "$ENC_ROUNDS"); do for codec in h264 hevc; do for res in 1080 720; do
      enc WISH --es codec "$codec" --ei max_res "$res" --ei fps 60; sleep 4; enc MARK; sleep 19; hz="$(hz_now)"; st="$(enc_stats --ez steady true)"
      echo "   round $round, $codec $res, panel $hz Hz: fps $(val "$st" fps), median $(val "$st" median), p99 $(val "$st" p99), dropped $(val "$st" dropped), longest gap $(val "$st" gap) ms, $(val "$st" kbps) kbit/s"
    done; done; done
  fi
  mac_url cast-stop; within 5 capture_up >/dev/null && ok "stopped on the Mac" || bad "the capture goes on"; "${ADB[@]}" shell input keyevent HOME; "${ADB[@]}" shell svc power stayon false; keep_log
}

video_said() { tail -n +"$CAST_FROM" "$MAC_LOG" | grep -o "\[CastTest\] $1.*" | cut -c12-; }
video_more() { # text, how many were there, seconds: until the Mac says it once more; prints the newest
  for _ in $(seq 1 $(($3 * 10))); do [[ "$(video_said "$1" | grep -c .)" -gt "$2" ]] && { video_said "$1" | tail -1; return 0; }; sleep 0.1; done; return 1
}
video_stats() { local n; n="$(video_said 'VIDEO STATS' | grep -c .)"; mac_url cast-stats; video_more 'VIDEO STATS' "$n" 5; }

scenario_castvideo() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" shell svc power stayon usb
  local i n ms good st turn want got name size=300000000 file=/tmp/linktomac-cast-record.h264
  local seconds=60 keys=3 turns="landscape portrait"; [[ "${VIDEO_FULL:-}" == 1 ]] && { seconds=180; keys=10; turns="landscape portrait reverse portrait"; }
  stream_log; motion --es mode motion --es turn portrait --ei hz 0; sleep 1
  cast_yes "Tek onay: Şimdi başlat'a dokun, sonra telefona dokunma" || return
  got="$(video_more 'VIDEO now' 0 10)"; [[ "$got" == "VIDEO now "*" 1080x2340"* ]] && ok "the picture is at the Mac: ${got%%,*}" || bad "the Mac got '$got'"

  echo "-- a moving screen, $seconds s"; sleep 4; mac_url cast-mark; sleep "$seconds"; st="$(video_stats)"; echo "   $st"
  num "$(val "$st" shown) >= 59 * $seconds" && ok "$(val "$st" shown) frames" || bad "only '$(val "$st" shown)' frames"
  # A network that pauses makes the picture jump (that is the rule); more than one frame in a hundred is too much.
  num "$(val "$st" missing) <= 0.01 * $(val "$st" shown)" && ok "$(val "$st" missing) missing (limit 1 in a hundred), late $(val "$st" late), asked $(val "$st" asked)" || bad "missing $(val "$st" missing), late $(val "$st" late), asked $(val "$st" asked)"
  echo "   the phone fell behind $(phone_log | grep -c 'video: the link fell behind') times"

  echo "-- the Mac asks for a key frame on a still screen"; motion --es mode still; sleep 4; good=0
  for i in $(seq 1 "$keys"); do n="$(video_said 'KEY after' | grep -c .)"; mac_url cast-key; ms="$(video_more 'KEY after' "$n" 3 | grep -oE '[0-9]+')"; echo "   try $i: ${ms:-none} ms"; [[ "${ms:-9999}" -le 500 ]] && good=$((good + 1)); sleep $((1 + i % 3)); done
  [[ "$good" == "$keys" ]] && ok "$good of $keys within 500 ms" || bad "$good of $keys within 500 ms"

  echo "-- turning the phone"; motion --es mode motion; sleep 1
  for turn in $turns; do n="$(video_said 'VIDEO now' | grep -c .)"; motion --es turn "$turn"; got="$(video_more 'VIDEO now' "$n" 5)"
    [[ "$turn" == portrait ]] && want=1080x2340 || want=2340x1080; ms="$(grep -oE ', [0-9]+' <<<"$got" | grep -oE '[0-9]+')"
    [[ "$got" == *" $want,"* && "${ms:-9999}" -le 1000 ]] && ok "$turn: the Mac sees $want, $ms ms after the last frame" || bad "$turn: '$got'"; sleep 3; done

  if [[ "${VIDEO_FULL:-}" == 1 ]]; then
  echo "-- a file from the phone at the same time"; name="ltm-video-${RUN}.bin"; stage_phone_file "$name" "$size"; mac_url cast-mark; phone_send_staged "$name"; wait_send_line 300 >/dev/null; st="$(video_stats)"; echo "   $st"
  check_mac_named "$name" "$size" "the file beside the picture"; rm -f "$(mac_save)/$name"; "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
  num "$(val "$st" fps) >= 30" && ok "the picture went on: $(val "$st" fps) frames a second, $(val "$st" missing) missing" || bad "the picture stood: '$st'"
  phone_log | grep -o 'video: the link.*' | sed 's/^/   /'
  fi

  echo "-- ten seconds as a file"; rm -f "$file"; mac_url "cast-wish?codecs=h264"; sleep 2; n="$(video_said RECORDED | grep -c .)"; mac_url "cast-record?seconds=10"; mac_url cast-key; got="$(video_more RECORDED "$n" 20)"; n="$(grep -oE '[0-9]+' <<<"$got" | head -1)"
  if [[ "$got" == *", written" ]]; then
    st="$(ffmpeg -v error -i "$file" -f null - 2>&1 | head -3)"; [[ -z "$st" ]] && ok "ffmpeg decodes it without an error" || bad "ffmpeg: $st"
    ms="$(ffprobe -v error -select_streams v -count_frames -show_entries stream=nb_read_frames -of csv=p=0 "$file" | tr -dc 0-9)"; [[ "$ms" == "$n" ]] && ok "all $n frames are in it" || bad "$n frames kept, $ms decoded"
  else bad "nothing was kept: '$got'"; fi

  mac_url cast-stop; within 5 capture_up >/dev/null && ok "stopped on the Mac" || bad "the capture goes on"; phone_says 'encoder: stopped' 5 && ok "the encoder is gone" || bad "the encoder still runs"
  "${ADB[@]}" shell input keyevent HOME; "${ADB[@]}" shell svc power stayon false; keep_log
}

encodes() { phone_log | grep -oE 'encoder: [0-9]+ kbit/s' | tail -1 | grep -oE '[0-9]+'; }   # what the encoder was told last
quality() { echo "$(encodes) kbit/s, $(enc_config)"; }

synth_narrow() { # the same rules through `narrow_link` (Mac app started with LTM_QUIC_OFFER_PORT=53126): 1 Mbit/s for 30 s, then open again. No capture.
  local link=/tmp/ltm-narrow.$$ CORE t low; CORE="${QUIC_CORE:-$(cd "$(dirname "$0")/../native-src/quic-core" && pwd)}"
  mkfifo "$link"; "$CORE/target/debug/examples/narrow_link" 0.0.0.0:53126 127.0.0.1:53125 <"$link" >/dev/null 2>&1 & exec 9>"$link"; rm -f "$link"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; exec 9>&-; return; }
  stream_log; debug_broadcast expo.modules.selfadb.VIDEO_SYNTH --ei seconds 110; phone_says 'synth: 12000' 20 || bad "it never began"
  sleep 10; echo "kbps 1000" >&9; sleep 30; low="$(phone_log | grep -o 'synth: [0-9]* kbit/s at .*' | tail -1)"; echo "   on 1 Mbit/s: $low"; echo "kbps 0" >&9; t="$(date +%s)"
  while [[ $(( $(date +%s) - t )) -lt 70 ]] && ! phone_log | grep -o 'synth: [0-9]* kbit/s at .*' | tail -1 | grep -q 'at 60 fps, 1080'; do sleep 0.5; done; t=$(( $(date +%s) - t ))
  [[ "$low" == *"30 fps, 720"* ]] && ok "the smallest picture on 1 Mbit/s" || bad "on 1 Mbit/s it was '$low'"
  [[ $t -le 60 ]] && ok "the full picture is back after $t s (limit 60)" || bad "after $t s it is not back"
  phone_says 'synth: DONE' 90; exec 9>&-; keep_log
}

few_missing() { # per cent: of what is in $st
  num "$(val "$st" missing) <= $1 / 100 * ($(val "$st" shown) + $(val "$st" missing))" && ok "$(val "$st" missing) missing beside $(val "$st" shown) shown (limit $1 in a hundred)" || bad "$(val "$st" missing) missing beside $(val "$st" shown) shown (limit $1 in a hundred)"
}

scenario_videosynth() {
  need_debug_mac
  if [[ "${SYNTH_NARROW:-}" == 1 ]]; then synth_narrow; return; fi
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  stream_log; debug_broadcast expo.modules.selfadb.VIDEO_SYNTH --ei seconds "${SYNTH_SECONDS:-60}"
  phone_says 'synth: DONE' $((${SYNTH_SECONDS:-60} + 30)) || bad "it never ended"
  phone_log | grep -oE '[0-9:.]+ +[0-9]+ +[0-9]+ I LinkToMac: (synth|video):.*' | sed -E 's/ +[0-9]+ +[0-9]+ I LinkToMac://; s/^/   /'
  echo "   the link fell behind $(phone_log | grep -c 'video: the link fell behind') times"; keep_log
}

scenario_castadapt() {
  need_debug_mac
  local link=/tmp/ltm-narrow.$$ st i n ms t CORE; CORE="$(cd "$(dirname "$0")/../native-src/quic-core" 2>/dev/null && pwd)"; CORE="${QUIC_CORE:-$CORE}"
  [[ -x "$CORE/target/debug/examples/narrow_link" ]] || { bad "build it first: cargo build --example narrow_link"; return; }
  mkfifo "$link"; "$CORE/target/debug/examples/narrow_link" 0.0.0.0:53126 127.0.0.1:53125 <"$link" >/dev/null 2>&1 & NARROW_PID=$!; exec 9>"$link"; rm -f "$link"
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; exec 9>&-; return; }
  "${ADB[@]}" shell svc power stayon usb
  stream_log; motion --es mode page --es turn portrait --ei hz 0; sleep 1
  cast_yes "Tek onay: Şimdi başlat'a dokun, sonra telefona dokunma" || { exec 9>&-; return; }
  video_more 'VIDEO now' 0 10 >/dev/null && ok "the picture is at the Mac, through the relay" || bad "no picture"

  echo "-- the network as it is, 30 s"; sleep 4; mac_url cast-mark; sleep 30; st="$(video_stats)"; echo "   $st"; echo "   quality at the end: $(quality)"
  few_missing 1; [[ "$(enc_config)" == *" 1080x2340 at 60 fps" ]] && num "$(encodes) >= 8000" && ok "the full picture stayed: $(quality)" || bad "a network that carries the full picture shows $(quality)"
  num "$(val "$st" stop) <= 500" && ok "the longest stop: $(val "$st" stop) ms (limit 500)" || bad "it stood still for $(val "$st" stop) ms"

  echo "-- a busy 2.4 GHz Wi-Fi, 45 s"; echo "busy 90" >&9; sleep 3; mac_url cast-mark; for i in 1 2 3 4 5; do sleep 9; echo "pause $((90 + i * 20))" >&9; done; st="$(video_stats)"; echo "   $st"; echo "   quality at the end: $(quality)"; echo "busy 0" >&9
  few_missing 1; [[ "$(enc_config)" == *" 1080x2340 at 60 fps" ]] && num "$(encodes) >= 8000" && ok "the full picture stayed: $(quality)" || bad "it went down to $(quality)"
  num "$(val "$st" stop) <= 500" && ok "the longest stop: $(val "$st" stop) ms (limit 500)" || bad "it stood still for $(val "$st" stop) ms"

  echo "-- 3 Mbit/s"; sleep 3; echo "kbps 3000" >&9; sleep 8; mac_url cast-mark; sleep 20; st="$(video_stats)"; echo "   $st"; echo "   quality: $(quality)"
  num "$(encodes) <= 3000" && ok "the phone went down to $(encodes) kbit/s" || bad "the phone still makes $(encodes) kbit/s"
  few_missing 5; num "$(val "$st" stop) <= 1000" && ok "the longest stop: $(val "$st" stop) ms (limit 1000)" || bad "it stood still for $(val "$st" stop) ms"
  echo "-- 1 Mbit/s"; echo "kbps 1000" >&9; sleep 10; mac_url cast-mark; sleep 20; st="$(video_stats)"; echo "   $st"; echo "   quality: $(quality)"
  [[ "$(enc_config)" == *" 720x1560 at 30 fps" ]] && num "$(encodes) <= 1000" && ok "the smallest picture, $(encodes) kbit/s" || bad "the phone makes $(quality)"
  few_missing 10; num "$(val "$st" stop) <= 1500" && ok "the longest stop: $(val "$st" stop) ms (limit 1500)" || bad "it stood still for $(val "$st" stop) ms"
  echo "-- everything again"; echo "kbps 0" >&9; t="$(date +%s)"; while [[ $(( $(date +%s) - t )) -lt 65 && "$(enc_config)" != *" 1080x2340 at 60 fps" ]]; do sleep 0.5; done; t=$(( $(date +%s) - t ))
  [[ $t -le 60 ]] && ok "the full picture is back after $t s (limit 60)" || bad "after $t s it is $(quality)"

  echo "-- 720p at 30, chosen on the Mac"; n="$(video_said 'VIDEO now' | grep -c .)"; t="$(python3 -c 'import time; print(time.time())')"; mac_url "cast-wish?max_res=720&fps=30"
  st="$(video_more 'VIDEO now' "$n" 5)"; ms="$(python3 -c "import time; print(int((time.time()-$t)*1000))")"; [[ "$st" == *720x1560* ]] && num "$ms <= 1000" && ok "the Mac sees it after $ms ms (limit 1000)" || bad "after $ms ms: '$st'"
  mac_url "cast-wish?max_res=1080&fps=60"; sleep 3

  mac_url cast-stop; within 5 capture_up >/dev/null && ok "stopped on the Mac" || bad "the capture goes on"
  "${ADB[@]}" shell input keyevent HOME; "${ADB[@]}" shell svc power stayon false; exec 9>&-; kill "$NARROW_PID" 2>/dev/null; keep_log
}

decode_stats() { local n; n="$(video_said DECODE | grep -c .)"; mac_url cast-decode-stats; video_more DECODE "$n" 5; }

scenario_castwindow() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" shell svc power stayon usb
  local st n got turn want t pid cpu avc hevc
  stream_log; motion --es mode page --es turn portrait --ei hz 0; sleep 1
  cast_yes "1/2: Telefonda Şimdi başlat'a dokun, sonra 2 dakika telefona ve pencereye dokunma" || return
  got="$(video_more WINDOW 0 10)" && ok "the window is open: $got" || bad "no window"

  echo "-- H.264, 20 s"; mac_url "cast-wish?codecs=h264"; sleep 2; mac_url "cast-decode?seconds=1"; mac_url cast-key; mac_url cast-mark; sleep 20; st="$(video_stats)"; avc="$(decode_stats)"; echo "   $st"; echo "   $avc"
  num "$(val "$st" fps) >= 59" && ok "$(val "$st" fps) frames a second" || bad "only $(val "$st" fps) frames a second"
  echo "-- HEVC, 20 s"; n="$(video_said 'VIDEO now' | grep -c .)"; mac_url "cast-wish?codecs=hevc,h264"; video_more 'VIDEO now hevc' 0 5 >/dev/null && ok "the phone makes HEVC now" || bad "no HEVC: '$(video_said 'VIDEO now' | tail -1)'"
  sleep 2; mac_url "cast-decode?seconds=1"; mac_url cast-key; mac_url cast-mark; sleep 20; st="$(video_stats)"; hevc="$(decode_stats)"; echo "   $st"; echo "   $hevc"; mac_url "cast-decode?seconds=0"
  [[ "$(val "$avc" errors)" == 0 && "$(val "$hevc" errors)" == 0 ]] && ok "no decoding error" || bad "errors: H.264 $(val "$avc" errors), HEVC $(val "$hevc" errors)"
  num "$(val "$hevc" median) <= $(val "$avc" median) + 3" && ok "HEVC may be the default: $(val "$hevc" median) ms, H.264 $(val "$avc" median) ms" || ok "HEVC is slower here ($(val "$hevc" median) ms, H.264 $(val "$avc" median) ms): H.264 stays"

  echo "-- the app's CPU, 10 s"; pid="$(mac_debug_pid)"; cpu="$(top -l 6 -s 2 -pid "$pid" -stats cpu 2>/dev/null | grep -E '^ *[0-9.]+ *$' | tail -5 | awk '{s+=$1} END{printf "%.0f", s/NR}')"
  num "$cpu <= 25" && ok "$cpu % of one core (limit 25; this is a Debug build)" || bad "$cpu % of one core (limit 25; this is a Debug build)"

  echo "-- turning the phone"
  for turn in landscape portrait; do n="$(video_said WINDOW | grep -c .)"; t="$(python3 -c 'import time; print(time.time())')"; motion --es turn "$turn"; got="$(video_more WINDOW "$n" 5)"; t="$(python3 -c "import time; print(int((time.time()-$t)*1000))")"
    want="$(sed -E 's/WINDOW ([0-9]+)x([0-9]+)/\1 \2/' <<<"$got")"; if [[ "$turn" == landscape ]]; then num "${want% *} > ${want#* }"; else num "${want% *} < ${want#* }"; fi && num "$t <= 1500" && ok "$turn: $got, $t ms after the phone was told to turn" || bad "$turn: '$got' after $t ms"; sleep 3; done

  echo "-- a decoder that loses its state"; n="$(video_said 'PICTURE back' | grep -c .)"; mac_url cast-break; got="$(video_more 'PICTURE back' "$n" 12)"; t="$(grep -oE '[0-9]+' <<<"$got")"; num "${t:-9999} <= 1000" && ok "the picture is $got (limit 1000)" || bad "'$got'"
  n="$(video_said 'PICTURE shown' | grep -c .)"; mac_url cast-decode-stats; echo "   $(video_more 'PICTURE shown' "$n" 5)"

  "${ADB[@]}" shell input keyevent HOME; "${ADB[@]}" shell svc power stayon false
  tell "2/2: Şimdi pencereyi sen dene. Bitince pencereyi kapat."
  for _ in $(seq 1 600); do [[ "$(cast_line)" == Connected* ]] || break; sleep 1; done
  within 5 capture_up >/dev/null && ok "closing the window ended the sharing: the Mac says '$(cast_line)'" || bad "the capture goes on"; phone_says 'encoder: stopped' 5 && ok "the encoder is gone" || bad "the encoder still runs"; keep_log
}

pace_stats() { local n; n="$(video_said 'PACE on' | grep -c .)"; mac_url cast-pace-stats; video_more 'PACE on' "$n" 5; }

scenario_castpace() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" shell svc power stayon usb
  local st pace
  stream_log; motion --es mode page --es turn portrait --ei hz 0; sleep 1
  cast_yes "1/4: Telefonda Şimdi başlat'a dokun, sonra Mac'teki pencereye bak" || return
  sleep 4; mac_url cast-mark; mac_url "cast-pace?seconds=1"; sleep 20; st="$(video_stats)"; pace="$(pace_stats)"; echo "   $st"; echo "   $pace"
  num "$(val "$st" fps) >= 59" && ok "$(val "$st" fps) frames a second" || bad "only $(val "$st" fps) frames a second"
  num "$(val "$pace" unseen) <= 3 and $(val "$pace" unseen) < $(val "$pace" unseen_direct)" && ok "$(val "$pace" unseen) frames a second are never seen; shown as they come it would be $(val "$pace" unseen_direct)" || bad "$(val "$pace" unseen) frames a second are never seen (limit 3; as they come $(val "$pace" unseen_direct))"
  num "$(val "$pace" added) <= 40" && ok "$(val "$pace" added) ms later than at once (limit 40)" || bad "$(val "$pace" added) ms later than at once (limit 40)"
  tell "2/4: Önceki hâli, 12 saniye"; mac_url "cast-pace?seconds=0"; sleep 12
  tell "3/4: Yeni hâli, 12 saniye"; mac_url "cast-pace?seconds=1"; sleep 12
  "${ADB[@]}" shell input keyevent HOME; "${ADB[@]}" shell svc power stayon false
  tell "4/4: Şimdi telefonu kullan ve pencereye bak. Bitince pencereyi kapat."
  for _ in $(seq 1 300); do [[ "$(cast_line)" == Connected* ]] || break; sleep 1; done
  within 5 capture_up >/dev/null && ok "closing the window ended the sharing: the Mac says '$(cast_line)'" || bad "the capture goes on"; keep_log
}

ms_since() { python3 -c "import time; print(int((time.time()-$1)*1000))"; }
clock() { python3 -c 'import time; print(time.time())'; }
turns_within() { # what to turn to, limit in ms: the Mac's window follows
  local n got t w h; n="$(video_said WINDOW | grep -c .)"; t="$(clock)"; motion --es turn "$1"; got="$(video_more WINDOW "$n" 5)"; t="$(ms_since "$t")"
  read -r w h < <(sed -E 's/WINDOW ([0-9]+)x([0-9]+)/\1 \2/' <<<"$got")
  if [[ "$1" == landscape ]]; then num "${w:-0} > ${h:-0}"; else num "${w:-9} < ${h:-0}"; fi && num "$t <= $2" && ok "$1: $got after $t ms (limit $2)" || bad "$1: '$got' after $t ms (limit $2)"
}
seen_within() { # text of the Mac's log, seconds, what it means
  local n t; n="$(video_said "$1" | grep -c .)"; t="$(clock)"; "${@:4}"; video_more "$1" "$n" "$2" >/dev/null && ok "$3 after $(ms_since "$t") ms (limit $2 s)" || bad "$3: not within $2 s"
}
go_home() { "${ADB[@]}" shell input keyevent HOME; }

# What Android's consent window offers, and which of it is picked already. Reads only that window's own words, and answers nothing.
offered_first() {
  sleep 3; "${ADB[@]}" shell 'uiautomator dump /data/local/tmp/ltm-consent.xml >/dev/null 2>&1; cat /data/local/tmp/ltm-consent.xml; rm -f /data/local/tmp/ltm-consent.xml' | python3 -I -c '
import re, sys
for node in re.findall(r"<node[^>]*package=\"com.android.systemui\"[^>]*>", sys.stdin.read()):
    a = dict(re.findall(r"([\w-]+)=\"([^\"]*)\"", node)); kind = a.get("class", "").split(".")[-1]
    on = [k for k in ("checked", "selected", "focused") if a.get(k) == "true"]
    if a.get("text") or on: print("   NOTE the consent window:", kind, a.get("text") or a.get("content-desc") or "-", *on)'
}
# A debug app that was just built has to ask for the Keychain while the phone waits (5 s): once more then.
cast_yes_twice() { cast_yes "$1" && return 0; [[ "$(cast_line)" == *"could not start"* ]] || return 1; sleep 2; cast_yes "Mac'teki Anahtar Zinciri penceresi araya girdi. $1"; }

castapp_single() {
  motion --es mode page --es turn portrait --es secure off --ei hz 0; sleep 1
  cast_yes_twice "1/4: Telefondaki pencerede Tek uygulama'yı, sonra LinkToMac (Dev)'i seç. Ardından telefona dokunma" || return
  sleep 2; motion --es mode page; sleep 2; echo "   the encoder: $(enc_config)"
  mac_url cast-mark; sleep 3; local st; st="$(video_stats)"; echo "   $st"; num "$(val "$st" shown) >= 60" && ok "the app's picture arrives" || bad "hardly any picture: $st"
  turns_within landscape 1500; sleep 2; turns_within portrait 1500; sleep 2
  tell "2/4: Telefonda bildirim paneli açık. Mac'teki pencerede görünmemeli"; "${ADB[@]}" shell cmd statusbar expand-notifications; sleep 6; "${ADB[@]}" shell cmd statusbar collapse; sleep 1
  echo "-- leaving the app and coming back"; seen_within 'APP away' 3 "the Mac says that the app is not on the screen" go_home; sleep 3
  [[ "$(cast_line)" == Connected* ]] && ok "the sharing goes on" || bad "the sharing ended: $(cast_line)"
  seen_within 'APP on the screen' 3 "the app is back" motion --es mode page; mac_url cast-mark; sleep 2; st="$(video_stats)"; num "$(val "$st" shown) >= 30" && ok "and so is its picture ($(val "$st" shown) frames in 2 s)" || bad "no picture after coming back: $st"
  echo "-- the app is closed"; motion --es close yes; sleep 5; echo "   NOTE the Mac says '$(cast_line)', away: $(video_said APP | tail -1), capture $(capture_up && echo runs || echo ended)"
  if [[ "$(cast_line)" == Connected* ]]; then mac_url cast-stop; fi
  within 5 capture_up >/dev/null && ok "both ends are done" || bad "the capture goes on"; phone_says 'encoder: stopped' 5 && ok "the encoder is gone" || bad "the encoder still runs"; keep_log
}

castapp_lose_encoder() {
  echo "-- the encoder is taken away"; local st; mac_url cast-mark; sleep 1; enc LOSE; phone_says 'once more in' 3 && ok "the phone sets up another one" || bad "the phone did not notice"; sleep 4; st="$(video_stats)"; echo "   $st"
  num "$(val "$st" stop) <= 2000 and $(val "$st" shown) >= 120" && [[ "$(cast_line)" == Connected* ]] && ok "the picture stood still for $(val "$st" stop) ms (limit 2000), and nobody was asked again" || bad "stood still for $(val "$st" stop) ms, $(val "$st" shown) frames, the Mac says '$(cast_line)'"
}

castapp_screen() {
  motion --es mode page --es turn portrait --es secure off --ei hz 0; sleep 1
  offered_first & cast_yes_twice "3/4: Bir kez daha: bu kez Tüm ekran'ı seç ve başlat. Ardından telefona dokunma" || return
  sleep 3; motion --es mode page; sleep 1; echo "   the encoder: $(enc_config)"
  echo "-- a page that hides itself"; seen_within 'HINT on' 5 "the hint is there" motion --es secure on; sleep 3
  seen_within 'HINT off' 4 "the page is back and the hint gone" motion --es secure off; sleep 1
  castapp_lose_encoder
  echo "-- the screen goes off"; cast_from; "${ADB[@]}" shell input keyevent KEYCODE_SLEEP; cast_says "Your phone's screen went off." 5 && ok "the Mac says why it ended" || bad "the Mac says '$(cast_line)'"
  within 5 capture_up >/dev/null && ok "the capture is over" || bad "the capture goes on"; keep_log
}

# The two things the first round left open, within ONE yes, about 40 seconds.
castapp_rest() {
  motion --es mode page --es turn portrait --es secure off --ei hz 0; sleep 1
  cast_yes_twice "1/2: Telefonda Tek uygulama'yı, sonra LinkToMac (Dev)'i seç. Sonra Mac'teki pencereye bak" || return
  sleep 2; motion --es mode page; sleep 2
  tell "2/2: Telefonda bildirim paneli açık. Mac'teki pencerede görünüyor mu, bak"; "${ADB[@]}" shell cmd statusbar expand-notifications; sleep 8; "${ADB[@]}" shell cmd statusbar collapse; sleep 2
  castapp_lose_encoder
  mac_url cast-stop; within 5 capture_up >/dev/null && ok "both ends are done" || bad "the capture goes on"; keep_log
}

scenario_castapp() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" shell svc power stayon usb; stream_log
  if [[ "${CAST_PART:-}" == rest ]]; then castapp_rest; "${ADB[@]}" shell svc power stayon false; return; fi
  [[ "${CAST_PART:-}" == screen ]] || castapp_single
  sleep 2
  [[ "${CAST_PART:-}" == app ]] || castapp_screen
  "${ADB[@]}" shell svc power stayon false
  if [[ "${CAST_PART:-}" != app ]]; then tell "4/4: Telefonun kilidini aç, bitti"; for _ in $(seq 1 60); do "${ADB[@]}" shell dumpsys window | grep -q 'mDreamingLockscreen=false' && break; sleep 1; done; fi
}

exempt() { "${ADB[@]}" shell dumpsys deviceidle whitelist | grep -qE "^user,$PKG,"; }
set_exempt() { "${ADB[@]}" shell dumpsys deviceidle whitelist "$1$PKG" >/dev/null 2>&1; } # + or -
remember_exempt() { PUT_BACK_SLEEP=1; if exempt; then PUT_BACK_EXEMPT=yes; else PUT_BACK_EXEMPT=no; fi; echo "   the debug app was exempt from battery optimisation: $PUT_BACK_EXEMPT"; }
idle_state() { echo "light $("${ADB[@]}" shell dumpsys deviceidle get light | tr -d '\r'), deep $("${ADB[@]}" shell dumpsys deviceidle get deep | tr -d '\r'), screen $("${ADB[@]}" shell dumpsys deviceidle get screen | tr -d '\r'), charging $("${ADB[@]}" shell dumpsys deviceidle get charging | tr -d '\r')"; }

asleep_ask() { # name, limit in seconds or "note": the Mac asks, the phone is not touched, the Mac takes it back
  local t ms="" up=""; echo "-- $1: $(idle_state)"
  forget_log; cast_from; t="$(clock)"; mac_url cast
  for _ in $(seq 1 150); do phone_log | grep -qF 'quic: asking the user' && { ms="$(ms_since "$t")"; break; }; [[ "$(cast_line)" == Needs* ]] && break; sleep 0.1; done
  [[ -n "$ms" ]] && for _ in 1 2 3 4 5 6 7 8; do notif_up 1007 && { up=yes; break; }; sleep 0.25; done
  if [[ -n "$ms" && -n "$up" ]]; then
    if [[ "$2" == note ]]; then echo "   NOTE the notification was there after $ms ms"; else num "$ms <= $2 * 1000" && ok "the notification was there after $ms ms (limit $2 s)" || bad "the notification came after $ms ms (limit $2 s)"; fi
  elif [[ "$2" == note ]]; then echo "   NOTE no notification within 15 s; the Mac says '$(cast_line)'"
  else bad "no notification within 15 s; the Mac says '$(cast_line)'"; fi
  echo "   the phone's screen: $("${ADB[@]}" shell dumpsys power | grep -m1 -oE 'mWakefulness=[A-Za-z]+')"
  mac_url cast-stop; for _ in $(seq 1 20); do notif_up 1007 || break; sleep 0.5; done; sleep 2
}

scenario_castsleep() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  stream_log; remember_exempt; set_exempt +
  "${ADB[@]}" shell input keyevent KEYCODE_SLEEP; sleep 5
  asleep_ask "the screen is off" 5
  "${ADB[@]}" shell dumpsys battery unplug >/dev/null
  "${ADB[@]}" shell dumpsys deviceidle force-idle light >/dev/null; sleep 20; asleep_ask "light sleep" 5
  # Two minutes: long enough for a link that no longer answers its ping (every 60 s) to be given up.
  "${ADB[@]}" shell dumpsys deviceidle force-idle deep >/dev/null; sleep 20; asleep_ask "deep sleep" 5
  "${ADB[@]}" shell dumpsys deviceidle force-idle deep >/dev/null; sleep 130; asleep_ask "deep sleep for two minutes" 5
  set_exempt -; "${ADB[@]}" shell dumpsys deviceidle force-idle deep >/dev/null; sleep 130; asleep_ask "deep sleep for two minutes, not exempt" note
  restore_sleep; exempt && echo "   exempt again: yes" || echo "   exempt again: no"; keep_log
}

# The phone's clock minus the Mac's in ms (one decimal), from the quickest of two hundred questions over one open shell: about half a millisecond off at most.
# Starting a command for every question was 24 ms off, because the phone needs longer to start it than to answer.
clock_offset() {
  python3 -I - "${ADB[@]}" <<'P'
import subprocess, sys, time
shell = subprocess.Popen(sys.argv[1:] + ["shell", "-T"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
def ask(words):
    a = time.time(); shell.stdin.write(words + "\n"); shell.stdin.flush(); answer = shell.stdout.readline(); b = time.time()
    return b - a, answer.strip(), (a + b) / 2
ask("echo ready"); best = None
for _ in range(200):
    took, phone, middle = ask("echo $EPOCHREALTIME")
    if best is None or took < best[0]: best = (took, float(phone) - middle)
shell.stdin.close(); shell.wait(); print(round(best[1] * 1000, 1))
P
}
plugged() { "${ADB[@]}" get-state >/dev/null 2>&1; }

# requests ("minute time …"), dumpsys deviceidle: Android's own list of when it slept, and what the phone was doing at each request. Fails if it was awake.
slept_at() {
  python3 -I - "$1" "$2" <<'P'
import re, sys, time
now = time.time(); states = []; clock = lambda t: time.strftime("%H:%M:%S", time.localtime(t))
for line in open(sys.argv[2], encoding="utf-8", errors="replace"):
    m = re.match(r"\s*([a-z]+(?:-[a-z]+)?):\s*-(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m(?!s))?(?:(\d+)s)?(?:(\d+)ms)?(.*)", line)
    if m:
        d, h, mi, s, ms = (int(x or 0) for x in m.groups()[1:6])
        states.append((now - (d * 86400 + h * 3600 + mi * 60 + s + ms / 1000), m[1], m[7].strip()))
states.sort(); awake = False
for line in open(sys.argv[1], encoding="utf-8"):
    minute, asked = line.split(" ")[:2]; before = [x for x in states if x[0] <= float(asked)]
    state = before[-1] if before else (0, "unknown", ""); asleep = "idle" in state[1]; awake |= not asleep
    print(("ok   " if asleep else "FAIL ") + f"minute {minute} ({clock(float(asked))}): {state[1]} since {clock(state[0])} {state[2]}")
sys.exit(awake)
P
}

scenario_castnight() {
  need_debug_mac
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  local offset start at asked said results file=/data/local/tmp/ltm-night.log; results="$(mktemp)"
  remember_exempt; set_exempt +; offset="$(clock_offset)"; echo "   the phone's clock is $offset ms ahead of the Mac's"
  "${ADB[@]}" shell "rm -f $file; setsid logcat -s LinkToMac:I -v epoch -f $file >/dev/null 2>&1 </dev/null &"; "${ADB[@]}" shell input keyevent KEYCODE_SLEEP
  tell "Telefonu sök, aynı ağda bırak ve dokunma. Ekranı kapalı kalsın"
  for _ in $(seq 1 600); do plugged || break; sleep 1; done; plugged && { bad "the phone was never unplugged"; return; }
  caffeinate -i & AWAKE_PID=$!; start="$(date +%s)"; echo "   unplugged at $(date +%T)"
  for at in ${NIGHT_AT:-10 20 35}; do
    while [[ $(($(date +%s) - start)) -lt $((at * 60)) ]]; do sleep 2; done
    plugged && echo "   note: the phone was plugged in again before minute $at"
    cast_from; asked="$(clock)"; mac_url cast; sleep 20; said="$(tail -n +"$CAST_FROM" "$MAC_LOG" | grep -o '\[CastTest\] .*' | head -1 | cut -c12-)"; mac_url cast-stop; sleep 3
    echo "$at $asked $said" >>"$results"; echo "   minute $at ($(date +%T)): the Mac said '$said'"
  done
  tell "Ölçüm bitti. Telefonu yeniden tak"
  for _ in $(seq 1 3600); do plugged && break; sleep 1; done; plugged || { bad "the phone did not come back"; return; }
  sleep 3; "${ADB[@]}" shell cat "$file" >"$LOG.night" 2>/dev/null; "${ADB[@]}" logcat -d -s LinkToMac:I -v epoch >>"$LOG.night"; "${ADB[@]}" shell "pkill -f ltm-night.log; rm -f $file"
  python3 -I - "$results" "$LOG.night" "$offset" <<'P' || fail=1
import re, sys
offset = float(sys.argv[3]) / 1000; came = []
for line in open(sys.argv[2], encoding="utf-8", errors="replace"):
    m = re.match(r"\s*(\d+\.\d+)\s", line)
    if m and "quic: asking the user" in line: came.append(float(m[1]) - offset)
failed = False
for line in open(sys.argv[1], encoding="utf-8"):
    minute, asked, said = line.rstrip("\n").split(" ", 2); asked = float(asked)
    hit = min((c - asked for c in came if -1 < c - asked < 25), default=None)
    good = hit is not None and hit <= 5; failed |= not good
    print(("ok   " if good else "FAIL ") + f"minute {minute}: " + (f"the phone asked its user after {max(hit, 0) * 1000:.0f} ms (limit 5 s)" if hit is not None else f"the request never arrived; the Mac said '{said}'"))
sys.exit(failed)
P
  echo "-- how the phone slept (a request that found it awake says nothing about sleep)"; "${ADB[@]}" shell dumpsys deviceidle >"$LOG.idle"; slept_at "$results" "$LOG.idle" || fail=1; rm -f "$LOG.idle"
  restore_sleep; rm -f "$results"; cat "$LOG.night" >>"$LOG"; rm -f "$LOG.night"
}

latency() { # the frames of the last twenty seconds, from the phone's drawing to the Mac's refresh; prints the Mac's line
  local n clock_us ahead; n="$(phone_log | grep -c 'encoder: CLOCK')"; enc CLOCK
  for _ in $(seq 1 20); do [[ "$(phone_log | grep -c 'encoder: CLOCK')" -gt "$n" ]] && break; sleep 0.1; done
  clock_us="$(phone_log | grep -o 'encoder: CLOCK [0-9]*' | tail -1 | grep -o '[0-9]*$')"; ahead="$(clock_offset)"; [[ -n "$clock_us" && -n "$ahead" ]] || return 1
  n="$(video_said LATENCY | grep -c .)"; mac_url "cast-latency?seconds=$(python3 -c "print($clock_us / 1e6 - $ahead / 1e3)")"; video_more LATENCY "$n" 5
}
open_link() { # narrow_link in front of the Mac's listener, wide open
  local link=/tmp/ltm-narrow.$$ CORE; CORE="${QUIC_CORE:-$(cd "$(dirname "$0")/../native-src/quic-core" 2>/dev/null && pwd)}"
  [[ -x "$CORE/target/debug/examples/narrow_link" ]] || { bad "build it first: cargo build --example narrow_link"; return 1; }
  mkfifo "$link"; "$CORE/target/debug/examples/narrow_link" 0.0.0.0:53126 127.0.0.1:53125 <"$link" >/dev/null 2>&1 & NARROW_PID=$!; exec 9>"$link"; rm -f "$link"
}
still_within() { num "$(val "$st" stop) <= $1" && ok "the longest stop: $(val "$st" stop) ms (limit $1)" || bad "it stood still for $(val "$st" stop) ms (limit $1)"; }

scenario_castfinal() {
  need_debug_mac
  local st l i n ms good turn want got name size=300000000 long="${FINAL_SECONDS:-180}"
  open_link || return; wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; exec 9>&-; return; }
  "${ADB[@]}" shell svc power stayon usb; stream_log; motion --es mode page --es turn portrait --es secure off --ei hz 0; sleep 1
  cast_yes_twice "1/3: Telefonda Tek uygulama'yı, sonra LinkToMac (Dev)'i seç. Sonra Mac'teki pencereye bak" || { exec 9>&-; return; }
  sleep 2; motion --es mode page; sleep 3
  tell "2/3: Telefonda bildirim paneli açık. Mac'teki pencerede görünüyor mu, bak"; "${ADB[@]}" shell cmd statusbar expand-notifications; sleep 8; "${ADB[@]}" shell cmd statusbar collapse; sleep 2
  tell "3/3: Teşekkürler, gerisi otomatik. Telefona 7 dakika dokunma"
  castapp_lose_encoder; sleep 5

  echo "-- a page that scrolls, $long s"; mac_url cast-mark; sleep "$long"; st="$(video_stats)"; l="$(latency)"; echo "   $st"; echo "   ${l:-no latency}"; echo "   $(pace_stats)"; echo "   quality at the end: $(quality)"
  num "$(val "$st" shown) >= 59 * $long" && ok "$(val "$st" shown) frames, $(val "$st" fps) a second" || bad "only '$(val "$st" shown)' frames"
  few_missing 1; still_within 500
  num "0 < $(val "$l" min) and $(val "$l" median) <= 120" && ok "from the phone's screen to the Mac's: $(val "$l" median) ms, 95 in 100 within $(val "$l" p95) (limit 120)" || bad "latency: '$l'"

  echo "-- key frames on a still screen"; motion --es mode still; sleep 4; good=0
  for i in $(seq 1 10); do n="$(video_said 'KEY after' | grep -c .)"; mac_url cast-key; ms="$(video_more 'KEY after' "$n" 3 | grep -oE '[0-9]+')"; got="${got:-} ${ms:-none}"; [[ "${ms:-9999}" -le 500 ]] && good=$((good + 1)); sleep $((1 + i % 3)); done
  [[ "$good" == 10 ]] && ok "ten of ten within 500 ms:$got" || bad "$good of ten within 500 ms:$got"

  echo "-- turning"; motion --es mode page; sleep 2
  for turn in landscape portrait reverse portrait; do n="$(video_said 'VIDEO now' | grep -c .)"; motion --es turn "$turn"; got="$(video_more 'VIDEO now' "$n" 5)"
    [[ "$turn" == portrait ]] && want=1080x2340 || want=2340x1080; ms="$(grep -oE ', [0-9]+' <<<"$got" | grep -oE '[0-9]+')"
    [[ "$got" == *" $want,"* && "${ms:-9999}" -le 1000 ]] && ok "$turn: $want, $ms ms after the last frame" || bad "$turn: '$got'"; sleep 3; done

  echo "-- 300 MB from the phone beside the picture"; name="ltm-final-${RUN}.bin"; stage_phone_file "$name" "$size"; mac_url cast-mark; phone_send_staged "$name"; wait_send_line 300 >/dev/null; st="$(video_stats)"; echo "   $st"
  check_mac_named "$name" "$size" "the file beside the picture"; rm -f "$(mac_save)/$name"; "${ADB[@]}" shell "run-as $PKG rm -f cache/outbox/$name" 2>/dev/null
  num "$(val "$st" fps) >= 30" && ok "the picture went on: $(val "$st" fps) frames a second, $(val "$st" missing) missing" || bad "the picture stood: '$st'"

  echo "-- two packets in a hundred lost, 30 s"; sleep 5; echo "loss 2" >&9; sleep 3; mac_url cast-mark; sleep 30; st="$(video_stats)"; echo "loss 0" >&9; echo "   $st"; echo "   quality: $(quality)"
  still_within 1000

  [[ "$(cast_line)" == Connected* ]] && ok "the same session all the time" || bad "the Mac says '$(cast_line)'"
  mac_url cast-stop; within 5 capture_up >/dev/null && ok "both ends are done" || bad "the capture goes on"
  "${ADB[@]}" shell input keyevent HOME; "${ADB[@]}" shell svc power stayon false; exec 9>&-; kill "$NARROW_PID" 2>/dev/null; keep_log
}

scenario_castreal() {
  need_debug_mac
  local st l; wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  echo "   the Mac's band: $(system_profiler SPAirPortDataType 2>/dev/null | grep -m1 -oE 'Channel: .*')"
  "${ADB[@]}" shell svc power stayon usb; stream_log; motion --es mode page --es turn portrait --es secure off --ei hz 0; sleep 1
  cast_yes_twice "1/2: Telefonda onay ver (tüm ekran ya da LinkToMac (Dev)), sonra Mac'teki pencereye bak" || return
  sleep 2; motion --es mode page; sleep 6; mac_url cast-mark; sleep 60; st="$(video_stats)"; l="$(latency)"; echo "   $st"; echo "   ${l:-no latency}"; echo "   quality at the end: $(quality)"
  echo "   quality on the way: $(phone_log | grep -oE 'encoder: [0-9]+ kbit/s' | grep -oE '[0-9]+' | paste -sd' ' -)"
  few_missing 5; still_within 1000
  [[ "$(cast_line)" == Connected* ]] && ok "the session held" || bad "the Mac says '$(cast_line)'"
  tell "2/2: Bitti, teşekkürler"; mac_url cast-stop; within 5 capture_up >/dev/null && ok "both ends are done" || bad "the capture goes on"
  "${ADB[@]}" shell input keyevent HOME; "${ADB[@]}" shell svc power stayon false; keep_log
}

scenario_castold() {
  need_debug_mac
  local old="${PKG_OLD:-com.grkndev.linktomac}"; "${ADB[@]}" shell am force-stop "$PKG"; "${ADB[@]}" shell am start -n "$old/.MainActivity" >/dev/null 2>&1; sleep 12
  cast_from; mac_url cast
  cast_says 'Update Link to Mac on your phone to see its screen here.' 10 && ok "the released app ($("${ADB[@]}" shell dumpsys package "$old" | grep -m1 -o 'versionName=.*' | tr -d '\r')) is told to update" || bad "the Mac says '$(cast_line)'"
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

# --- stage 2.11: the relay keeps its rules, and the other features still work ---
scenario_relaylimit() {
  need_debug_mac
  local small=$((20 * 1000 * 1000)) big=$((1100 * 1000 * 1000)) a="ltm-rl-${RUN}a.bin" b="ltm-rl-${RUN}b.bin" c="ltm-rl-${RUN}c.bin" d="ltm-rl-${RUN}d.bin" from v
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  stage_phone_file "$a" "$small" || return
  stage_phone_file "$b" "$big" || return
  wifi disable; relay_settle; lan_is_up && { bad "the phone still says it is on the LAN"; return; }
  "${ADB[@]}" logcat -c
  phone_send_staged "$a"
  wait_mac_complete "$a" "$small" 120; phone_log | grep -q 'files: transport choice ws' && ok "relay, phone -> Mac: 20 MB took the WebSocket path" || bad "20 MB did not take the WebSocket path"
  check_mac_named "$a" "$small" "20 MB over the relay"
  from=$(( $(MAC_LOG_LINES) + 1 )); mac_send_test "$c" "$small"; v="$(wait_mac_done "$from" 120)"
  [[ "$v" == *"done: 1 sent, 0 failed, 0 not sent" ]] && ok "relay, Mac -> phone: 20 MB sent" || bad "the Mac said '${v:-nothing}'"
  phone_log | grep -q 'quic file: accepted' && bad "a QUIC file arrived although the phone is on the relay" || ok "and nothing came over QUIC"
  check_phone_named "$c" "$small" "20 MB over the relay"
  phone_send_staged "$b"
  wait_log 'files: a file is waiting for the LAN' 60 && ok "relay, phone -> Mac: 1100 MB waits from the start" || bad "the phone never said the big file is waiting"
  from=$(( $(MAC_LOG_LINES) + 1 )); mac_send_test "$d" "$big"
  v=""; for _ in $(seq 1 120); do v="$(tail -n +"$from" "$MAC_LOG" | grep -o '\[QuicSendTest\] waiting: .*' | tail -1)"; [[ -n "$v" ]] && break; sleep 0.5; done
  [[ "$v" == *"waiting: 1" ]] && ok "relay, Mac -> phone: 1100 MB waits from the start" || bad "the Mac said '${v:-nothing}' instead of waiting"
  sleep 5
  [[ "$(qparts)" == "0" && -z "$(mac_ws_partial_size)" && -z "$(phone_pending_size "$d")" ]] && ok "no byte of either big file went over the relay" || bad "part of a big file arrived over the relay"
  keep_log; "${ADB[@]}" logcat -c
  from=$(( $(MAC_LOG_LINES) + 1 )); wifi enable
  wait_mac_complete "$b" "$big" "$(deliver_timeout $((2 * big)))"; v="$(wait_mac_done "$from" "$(deliver_timeout "$big")")"; keep_log
  [[ "$v" == *"done: 1 sent, 0 failed, 0 not sent" ]] && ok "back on the LAN: the Mac's file went by itself" || bad "the Mac said '${v:-nothing}'"
  sleep 3; check_mac_named "$b" "$big" "1100 MB after the wait"
  check_phone_named "$d" "$big" "1100 MB after the wait"
  rm -f "$(mac_save)/$a" "$(mac_save)/$b"
  "${ADB[@]}" shell "rm -f '$DOWNLOADS/$c' '$DOWNLOADS/$d'; run-as $PKG rm -f cache/outbox/$a cache/outbox/$b" >/dev/null 2>&1
}

# Clipboard text both ways, a clipboard image, a mirrored notification and the phone's battery. OVERWRITES both clipboards: the Mac's is put back
# by the caller if it matters (this only knows text).
scenario_regress() {
  need_debug_mac
  local t="ltm-regress-${RUN}" st before after png
  wait_for_lan_up 60 || { bad "the LAN link is not up to begin with"; return; }
  "${ADB[@]}" logcat -c
  printf '%s' "$t-down" | pbcopy
  wait_log "clip -> clipboard .*(${#t}\|$((${#t} + 5)))" 15 && ok "clipboard text: Mac -> phone" || bad "the Mac's text never reached the phone's clipboard"
  "${ADB[@]}" shell am start -a android.intent.action.PROCESS_TEXT -t text/plain -n "$PKG/expo.modules.selfadb.ProcessTextActivity" --es android.intent.extra.PROCESS_TEXT "$t-up" >/dev/null 2>&1
  for _ in $(seq 1 20); do [[ "$(pbpaste)" == "$t-up" ]] && break; sleep 0.5; done
  [[ "$(pbpaste)" == "$t-up" ]] && ok "clipboard text: phone -> Mac" || bad "the phone's text never reached the Mac's clipboard"
  png="$(cd "$(dirname "$0")/.." && pwd)/assets/images/icon.png"; [[ -f "$png" ]] || png="$(find "$(dirname "$0")/../assets" -name '*.png' -size +2k | head -1)"
  osascript -e "set the clipboard to (read (POSIX file \"$png\") as «class PNGf»)" >/dev/null
  wait_log 'file -> clipboard image' 20 && ok "clipboard image: Mac -> phone" || bad "the Mac's image never reached the phone"
  before="$(mac_state | grep -o 'notes=[0-9]*' | cut -d= -f2)"
  "${ADB[@]}" shell "cmd notification post -t 'Link test' ltm-$RUN 'mirrored'" >/dev/null 2>&1; sleep 4
  st="$(mac_state)"; after="$(echo "$st" | grep -o 'notes=[0-9]*' | cut -d= -f2)"
  [[ "${after:-0}" -gt "${before:-0}" ]] && ok "a phone notification is mirrored to the Mac" || bad "notes on the Mac: ${before:-?} -> ${after:-?}"
  [[ "$(echo "$st" | grep -o 'battery=-*[0-9]*' | cut -d= -f2)" -ge 0 ]] && ok "the Mac knows the phone's battery" || bad "no battery on the Mac ($st)"
  keep_log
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
  macfile) scenario_macfile ;;
  macfilebig) scenario_macfilebig ;;
  macfileext) scenario_macfileext ;;
  macfileresume) scenario_macfileresume ;;
  send2mac) scenario_send2mac ;;
  send2phone) scenario_send2phone ;;
  send2macresume) scenario_send2macresume ;;
  send2phoneresume) scenario_send2phoneresume ;;
  cross2phone) scenario_cross2phone ;;
  cross2mac) scenario_cross2mac ;;
  crossback2phone) scenario_crossback2phone ;;
  crossback2mac) scenario_crossback2mac ;;
  wait2mac) scenario_wait2mac ;;
  wait2phone) scenario_wait2phone ;;
  freeze2mac) scenario_freeze2mac ;;
  freeze2phone) scenario_freeze2phone ;;
  sleepstage) scenario_sleepstage ;;
  sleep2mac) scenario_sleep2mac ;;
  cancel2mac) scenario_cancel2mac ;;
  cancel2phone) scenario_cancel2phone ;;
  reject2mac) scenario_reject2mac ;;
  reject2phone) scenario_reject2phone ;;
  folder2mac) scenario_folder2mac ;;
  folder2phone) scenario_folder2phone ;;
  relaylimit) scenario_relaylimit ;;
  regress) scenario_regress ;;
  cast) scenario_cast ;;
  castenc) scenario_castenc ;;
  castenc2) scenario_castenc2 ;;
  castvideo) scenario_castvideo ;;
  castadapt) scenario_castadapt ;;
  videosynth) scenario_videosynth ;;
  castwindow) scenario_castwindow ;;
  castpace) scenario_castpace ;;
  castapp) scenario_castapp ;;
  castsleep) scenario_castsleep ;;
  castnight) scenario_castnight ;;
  castfinal) scenario_castfinal ;;
  castreal) scenario_castreal ;;
  castold) scenario_castold ;;
  oldmac) scenario_oldmac ;;
  all) scenario_basic; scenario_macasked; scenario_link; scenario_relay ;;
  *) echo "unknown scenario '$SCENARIO'"; exit 2 ;;
esac

privacy_scan
echo "log kept at $LOG"
[[ $fail -eq 0 ]]
