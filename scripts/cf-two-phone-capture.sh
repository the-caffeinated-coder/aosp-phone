#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# cf-two-phone-capture.sh -- one-terminal call and text test between two Cuttlefish phones.
#
# Starts cf-remote-call-bridge.py, records both phones' full radio logs, the
# bridge's traffic and your key presses into evidence/ (two-phone-*-<time>.txt),
# and drives calls and texts from the keyboard over adb -- no swiping on the 8443 page.
# The terminal shows only the bridge's few lines. q or Ctrl-C stops everything.
#
# Texts go in through the framework's own SMS service (ISms.sendTextForSubscriber,
# the call SmsManager makes for an app), as the shell user, so the radio log shows
# the real path: RILJ SEND_SMS -> AT+CMGS on the sender, +CMT -> NEW_SMS -> AT+CNMA
# on the receiver. Transaction numbers are the method order in r32's ISms.aidl.
#
# Usage (on the Cuttlefish host, once two phones are up: launch_cvd --num_instances=2):
#   scripts/cf-two-phone-capture.sh
# adb comes from PATH, else from $ANDROID_BUILD_TOP/out/host/linux-x86/bin. Captures go to
# evidence/ beside this script, or to $CF_EVIDENCE_DIR if set.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
EV=${CF_EVIDENCE_DIR:-$HERE/../evidence}
mkdir -p "$EV" && EV=$(cd "$EV" && pwd) || { echo "Can't write captures to $EV."; exit 1; }
T=$(date +%Y%m%d-%H%M%S)
ADB=$(command -v adb || echo "${ANDROID_BUILD_TOP:-$HOME/aosp/cuttlefish}/out/host/linux-x86/bin/adb")
[ -x "$ADB" ] || { echo "adb not found (PATH, \$ANDROID_BUILD_TOP/out/host/linux-x86/bin)."; exit 1; }
P1=0.0.0.0:6520
P2=0.0.0.0:6521
pids=()

cleanup() {
  trap - INT TERM EXIT
  [ ${#pids[@]} -gt 0 ] && kill "${pids[@]}" 2>/dev/null
  wait 2>/dev/null
  echo
  echo "Stopped. Recorded in $EV:"
  for f in "$EV"/*-"$T".txt; do [ -e "$f" ] && echo "  ${f##*/}"; done
}
trap 'cleanup; exit 0' INT TERM
trap cleanup EXIT

act() { echo "$(date +%H:%M:%S.%3N) >> $*" | tee -a "$EV/two-phone-actions-$T.txt"; }
note() { sed 's/\r$//; s/^/     /' | tee -a "$EV/two-phone-actions-$T.txt"; }

ISMS_SEND_TEXT=5    # ISms.sendTextForSubscriber (5th method, r32)
ISMS_PREF_SUB=20    # ISms.getPreferredSmsSubscription (20th method, r32)
n_text=0

# Run a command on a phone as the shell user (adbd may already be root on userdebug,
# and the SMS service checks the caller's package). One string, parsed by the phone's shell.
as_shell() { "$ADB" -s "$1" shell "if [ \"\$(id -u)\" = 0 ]; then su shell $2; else $2; fi" </dev/null; }

text() {  # text <serial> <to> <message>  (message: plain GSM characters, no quotes)
  local sub
  sub=$(as_shell "$1" "service call isms $ISMS_PREF_SUB" | tr -d '\r' \
        | sed -n 's/.*Parcel(0\{8\} \([0-9a-f]\{8\}\).*/\1/p')
  case $sub in ''|ffffffff) sub=1 ;; *) sub=$((16#$sub)) ;; esac
  # subId, callingPkg (null: resolved from the uid), attributionTag, destAddr, scAddr (null),
  # text, sentIntent, deliveryIntent (null), persist to the sender's Messaging, messageId
  as_shell "$1" "service call isms $ISMS_SEND_TEXT i32 $sub i32 -1 i32 -1 s16 $2 i32 -1 s16 '$3' i32 0 i32 0 i32 1 i64 0" \
    | { echo "subId $sub:"; cat; } | note
}

texts() {  # both phones' stored texts (type 1 = received, 2 = sent)
  local s
  for s in $P1 $P2; do
    echo "phone ${s##*:}:"
    as_shell "$s" "content query --uri content://sms --projection type:address:body"
  done | note
}

for s in $P1 $P2; do
  "$ADB" connect "$s" >/dev/null 2>&1
  "$ADB" -s "$s" get-state </dev/null >/dev/null 2>&1 || { echo "Phone $s not answering adb -- are both phones running?"; exit 1; }
  # awake and unlocked, so an incoming call shows Answer/Decline buttons rather than the swipe screen
  "$ADB" -s "$s" shell 'svc power stayon true; input keyevent KEYCODE_WAKEUP; wm dismiss-keyguard' </dev/null >/dev/null 2>&1
  # AOSP Messaging receives and stores texts but never notifies (12-08): its shouldNotify() asks
  # isDefaultSmsApp(), and SmsApplication answers "no" to the app itself unless all six exclusive
  # SMS app-ops are allowed for it -- stock Messaging doesn't request RECEIVE_WAP_PUSH or
  # READ_CELL_BROADCASTS, so their uid modes stay "ignore" (a package-mode "allow" doesn't
  # override that). The fix is patches/messaging-0001-*.patch, rebuilt and installed; the grant
  # below makes sure the patched app holds both. Record the app-ops before and after.
  appops_note() {
    echo "phone ${s##*:} Messaging app-ops $1:"
    "$ADB" -s "$s" shell 'cmd appops get com.android.messaging' </dev/null 2>&1 \
      | grep -E 'Uid mode|(READ|WRITE|RECEIVE|SEND)_SMS|RECEIVE_WAP_PUSH|READ_CELL_BROADCASTS' \
      | sed 's/^ */     /'
  }
  appops_note before >> "$EV/two-phone-actions-$T.txt"
  "$ADB" -s "$s" shell 'for p in RECEIVE_WAP_PUSH READ_CELL_BROADCASTS; do
      pm grant com.android.messaging android.permission.$p; done' </dev/null >/dev/null 2>&1
  appops_note after >> "$EV/two-phone-actions-$T.txt"
  "$ADB" -s "$s" logcat -b radio -v time -T 1 </dev/null > "$EV/two-phone-radio-${s##*:}-$T.txt" 2>&1 &
  pids+=($!)
done

python3 -u "$HERE/cf-remote-call-bridge.py" > "$EV/two-phone-bridge-$T.txt" 2>&1 &
pids+=($!)
sleep 1
if ! kill -0 "${pids[-1]}" 2>/dev/null; then
  echo "The bridge didn't start:"; cat "$EV/two-phone-bridge-$T.txt"; exit 1
fi
tail -n +1 -F "$EV/two-phone-bridge-$T.txt" 2>/dev/null &
pids+=($!)
sleep 0.3

cat <<KEYS

Recording to $EV (two-phone-*-$T.txt). Keys:
  d  phone 1 dials 6521      a  phone 2 answers      h  phone 2 hangs up
  t  phone 1 texts 6521      r  phone 2 texts 6520   i  both phones' texts      q  stop
KEYS
while read -rsn1 k; do
  case $k in
    d) act "phone 1 dials 6521"; "$ADB" -s $P1 shell am start -a android.intent.action.CALL -d tel:6521 </dev/null ;;
    a) act "phone 2 answers";    "$ADB" -s $P2 shell input keyevent KEYCODE_CALL </dev/null ;;
    h) act "phone 2 hangs up";   "$ADB" -s $P2 shell input keyevent KEYCODE_ENDCALL </dev/null ;;
    t) n_text=$((n_text + 1)); m="Test $n_text from 6520 at $(date +%H:%M:%S)"
       act "phone 1 texts 6521: $m"; text $P1 6521 "$m" ;;
    r) n_text=$((n_text + 1)); m="Reply $n_text from 6521 at $(date +%H:%M:%S)"
       act "phone 2 texts 6520: $m"; text $P2 6520 "$m" ;;
    i) act "texts stored on both phones"; texts ;;
    q) break ;;
  esac
done
