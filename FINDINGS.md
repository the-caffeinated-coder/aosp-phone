# Cuttlefish telephony, traced: calls and texts between two virtual phones

*AOSP `android-15.0.0_r32`, `aosp_cf_x86_64_phone-bp1a-userdebug` (build `BP1A.250505.005`), host packages `cuttlefish-base` 1.57.15 from Google's apt repo. Traced 2026-12-04 → 2026-12-08. Upstream `google/android-cuttlefish` read at `50180358d` and `45a33431d`; AOSP `device/google/cuttlefish` and `packages/apps/Messaging` read at main on android.googlesource.com, 2026-12-07/08. The raw captures behind every table are in [`evidence/`](evidence/).*

Calls and texts were followed from the Android framework through the AIDL radio HAL and Cuttlefish's reference RIL to the simulated modem's AT commands, and read against the source on both sides of the socket. The short version: the voice and SMS paths are plain 3GPP 27.007/27.005 AT commands, two Cuttlefish phones on one host can't reach each other (broken since 2021), and there are four upstream bugs along the way (items 1, 3 and 4 below, and AOSP Messaging).

---

## 1. The stack

**Radio HAL instances** (`adb shell dumpsys -l`): `android.hardware.radio.config.IRadioConfig/default` · `…data.IRadioData/slot1` · `…ims.IRadioIms/slot1` · `…ims.media.IImsMedia/default` · `…messaging.IRadioMessaging/slot1` · `…modem.IRadioModem/slot1` · `…network.IRadioNetwork/slot1` · `…sap.ISap/slot1` · `…sim.IRadioSim/slot1` · `…voice.IRadioVoice/slot1`, plus the framework's `telephony_ims`.

**Radio properties:** `gsm.version.ril-impl` = `android reference-ril 1.0`; SIM `LOADED` (`TelAlaska Cellular`, 311740, the simulator's default); network `LTE` on `Android Virtual Operator` (311740), not roaming; phone type 1 (GSM).

**The layers:** `RILJ` (the framework, in the phone process) → the AIDL radio HAL (`IRadioVoice.dial()` and friends; a binder hop the radio log doesn't show) → Cuttlefish's reference RIL (`D/AT` lines in the radio log) → a socket → `modem_simulator` on the host, which plays the modem by answering AT commands.

**Watch it live** (if `adb devices` is empty, `adb connect 0.0.0.0:6520` first):

    adb -s 0.0.0.0:6520 logcat -b radio -v time -T 1 | grep --line-buffered -E 'RILJ|AT[<>] '

For two phones, [`scripts/cf-two-phone-capture.sh`](scripts/cf-two-phone-capture.sh) does all of it from one terminal (see the README). A phone's full logcat, beyond the radio buffer, is in `~/cuttlefish/instances/cvd-N/logs/logcat` on the host.

## 2. One outgoing call

Dial, then hang up. Raw: [`evidence/radio-trace-20261204-142548.txt`](evidence/radio-trace-20261204-142548.txt). The bracketed number pairs a request with its response; responses can arrive out of order, because the framework doesn't wait on the modem.

| # | Framework (`RILJ`) | Modem (`AT`) | Result |
|---|---|---|---|
| 0255 | `SET_MUTE false` | `AT+CMUT=0` → `OK` | **error 2** (GENERIC_FAILURE), although the modem said OK (item 3) |
| 0256 | `DIAL` | `ATD5555550123;` → `OK` | success; the `;` marks a voice call (the dialed number is replaced with a fictional one in the published trace) |
| 0257 | `GET_CURRENT_CALLS` | `AT+CLCC` → (2 s later) `+CLCC: 1,0,0,1,0,…` | `ACTIVE`, but marked **`nonvoc`** (item 1) |
| 0258 | `IS_VONR_ENABLED` | (no AT command) | error 6, REQUEST_NOT_SUPPORTED: 5G voice, turned down inside the HAL; expected |
| 0259 | `HANGUP` | `AT+CPIN?`, then `AT+CHLD=11` (release call 1) → `OK` | success |
| 0260 | `GET_CURRENT_CALLS` | `AT+CLCC` → no calls | `{}` |

- **No `UNSOL_…CALL_STATE_CHANGED`** appeared: the framework learned the call state only by polling `AT+CLCC` after its own actions. A real modem pushes events (`RING`, `NO CARRIER`); what the simulator pushes instead is item 5.
- **Every 10 s an unsolicited `+CSQ`** (no `AT>` before it): Cuttlefish's own 22-field signal report, which its source flags as non-standard (b/206814247). Only field 9 is live: LTE RSRP stored ×−1, so 54 → 102 means −54 → −102 dBm. The simulator drops signal 5 % every 10 s and resets to 100 % at 10 % (`KeepSignalStrengthChangingLoop`), so the bars cycle about every three minutes.

## 3. A call between two phones

Raw: `evidence/two-phone-{radio-6520,radio-6521,bridge,actions}-20261207-232517.txt`. Phone 1 (cvd-1, adb 6520) dialed 6521; phone 2 (cvd-2, 6521) answered and hung up, driven by key events over adb (`KEYCODE_CALL`, `KEYCODE_ENDCALL`). This only works through [`scripts/cf-remote-call-bridge.py`](scripts/cf-remote-call-bridge.py) (item 4). Times are 23:25:xx and 23:26:xx.

| Time | Phone 2, receiving | Phone 1, calling |
|---|---|---|
| :50.82 | `AT< RING` → `UNSOL_RESPONSE_CALL_STATE_CHANGED` → `GET_CURRENT_CALLS` → `+CLCC: 1,1,4,0,0,6520,129`: `INCOMING`, `mt`, `voc`, caller 6520 | `SET_MUTE` (error 2) · `DIAL` → `ATD6521;` → `OK` · the first `AT+CLCC` answered 2 s later: `+CLCC: 1,0,2,1,0,6521,129`: `DIALING`, `mo`, **`nonvoc`** |
| :50.8–:55.3 | the RIL re-reads `AT+CLCC` every 500 ms on its own (item 6) | the same |
| :55.78 | `SET_MUTE` → error 2 · `ANSWER` → `ATA` → `OK`, then `AT+CPIN?` · `+CLCC: 1,1,0,…` → `ACTIVE` | 5 ms later `AT< RING` → `+CLCC: 1,0,0,…` → `ACTIVE` |
| :06.02 | `HANGUP gsmIndex = 1` → `AT+CPIN?`, `AT+CHLD=11` → `OK` → no calls | `AT< RING` → no calls → `LAST_CALL_FAIL_CAUSE` → error 6, "Request not supported" (item 7) |

Between the modems the bridge logged three messages: `AT+REMOTECALL=4,0,0,"6520",129` (an incoming call from 6520) to phone 2, then `AT+REMOTECALL=0,0,0,"6521",0` (answered) and `=6,0,0,"6521",0` (hung up) back to phone 1.

## 4. Texts between two phones

Raw: `evidence/two-phone-*-20261208-002105.txt`. The capture script sends through the framework's own SMS service, `ISms.sendTextForSubscriber` (the call an app's `SmsManager` makes), as the shell user, so the trace is the real path. Phone 1 texted 6521 and phone 2 replied; both phones then held both texts, each filed under the other's number.

| Step | Sender | Receiver |
|---|---|---|
| route | `SmsController` → `ImsSmsDispatcher` unavailable (no IMS registration) → `GsmSMSDispatcher`; `GET_SMSC_ADDRESS` first | |
| send | `SEND_SMS` → `AT+CMGS=34`, then the PDU behind a `00` SMSC byte and Ctrl-Z → `+CMGS: 2` → success; the framework files the text as sent | |
| between the modems | the simulator connects to `@modem_simulator6521` (the bridge) and writes `REM0` + `AT+REMOTESMS=<PDU>`; the bridge logs `SMS sender 1001 -> 6520` (item 8) | |
| receive | | `AT< +CMT: 0`, then the PDU → `UNSOL_RESPONSE_NEW_SMS` → `GsmInboundSmsHandler` files it in the raw table → `SMS_ACKNOWLEDGE` → `AT+CNMA=1` |
| deliver | | `SMS_DELIVER` to the default SMS app (`com.android.messaging/.receiver.SmsDeliverReceiver`, 11 ms), then `SMS_RECEIVED` to everyone else; Messaging writes the inbox row itself, the framework doesn't |

Phone 1's PDU, `01 00 04 81 5612 00 00 1C …`: an SMS-SUBMIT with no validity period, to the four digits `6521` (type 81), GSM 7-bit, 28 characters. What phone 2 received, `00 24 04 81 5602 00 00 6221800012252b 1C …`: an SMS-DELIVER from `6520`, stamped 26-12-08 00:21:52 −08:00.

**The guest RIL's text path** is plain 27.005: `requestSendSMS` sends `AT+CMGS=<TPDU length>`, then the SMSC (`00` when none) and the PDU after the `> ` prompt, and reads the message reference from `+CMGS` (its ack PDU is a FIXME); `+CMT` and `+CDS` arrive as `UNSOL_RESPONSE_NEW_SMS` and `…_STATUS_REPORT`; the ack is `AT+CNMA=1`, or `=2` on failure.

## 5. Twelve quirks

Seven in the call path, five in the text path. The simulator was read in upstream `android-cuttlefish` main (`base/cvd/cuttlefish/host/commands/modem_simulator/`); the copy that ran is r32's in `device/google/cuttlefish`, and it matches the traces line for line. The guest RIL is `reference-ril.c` in the r32 tree.

1. **A voice call reported as data (`nonvoc`): a bug in `modem_simulator`, still in upstream main.** `CallService::HandleCurrentCalls` (`call_service.cpp`, ~line 354) writes the internal bool `is_voice_mode` (true = 1) into `+CLCC`'s `<mode>`, where 27.007 says 0 = voice and 1 = data; reference-ril reads 0 as voice. The same bool/mode conflation runs through the remote-call messages: `SendCallStatusToRemote` (~line 256) sends the bool as the mode, and the `AT+REMOTECALL` handler (~line 704) stores the mode as the bool. There two inversions cancel, which is likely why nobody noticed. The two-phone trace shows both halves: the caller's call is `nonvoc`, the receiver's `voc`, because the receiver stores the remote mode back into the bool. **Fix:** convert at the AT boundary in those three places. The unit test (`unittest/service_test.cpp`, `testCurrentCalls`) only checks that a `+CLCC` line exists.
2. **No ringing stage, and a 2-second stall.** `HandleDial` posts "answer pending calls" after 1 s, replies `OK`, then sleeps 2 s on its thread. An `AT+CLCC` sent during that sleep waits it out, by which time the call is already active. The caller goes `DIALING` → `ACTIVE` with no alerting state between, so it never hears ringback. A simulator shortcut, not a framework problem.
3. **`SET_MUTE` fails although the modem said `OK`: a bug in Cuttlefish's guest RIL, still in AOSP main.** `requestSetMute` and `requestGetMute` (`reference-ril.c`) both test `if (err < 0 || p_response->success)`, which is inverted, since `success` is 1 on `OK`. So `SET_MUTE` reports failure on `OK` and success on `ERROR`; `GET_MUTE` always reports unmuted after `OK`, and after an `ERROR` it reads an intermediate line that doesn't exist, a null dereference that would crash the RIL (the simulator always answers `OK`, so it never fires here). The stock `hardware/ril` reference-ril has no mute handler at all; Cuttlefish added this one. **Fix:** a `!` in each. Also seen: `ANSWER` sends `ATA`, ignores its reply and reports success or failure from the SIM state alone (`getSIMStatus()`, the `AT+CPIN?`); `HANGUP` checks the SIM is present before `AT+CHLD`. Wasteful, not wrong.
4. **Two phones can't reach each other: broken since 2021, still in main.** AOSP change 1741501 ("Split host_port into adb_host_port and modem_simulator_host_id", merged 2021-06-22) gave each modem simulator its own id, `1000 + instance` (`assemble_cvd/flags.cc`), and named its listening socket after it: `@modem_simulator1001`, `@modem_simulator1002` (`main.cpp`). The dial code was left alone: `HandleDial` (`call_service.cpp`) still treats only 6520–6527 (`kRemotePortRange`, `modem_service.h`) as another phone and connects to `@modem_simulator<dialed number>` (`ConnectToRemoteCvd`, `modem_service.cpp`), where nothing listens. So `ATD6521;` gets `+CME ERROR: 30` (no network service), and the launcher log says `Failed to connect to remote cuttlefish: 6521` (the errno text after it is stale). Past the socket, each phone names itself by its new id in `AT+REMOTECALL`, while the caller files its call under the number it dialed, so it could never match the other side's answer or hang-up and would give up after a minute. Texts take the same lookup (`HandleSendSMSPDU`, `SendSmsToRemote` in `sms_service.cpp`) and are dropped without an error (a TODO where the result should be checked). **Workaround:** [`scripts/cf-remote-call-bridge.py`](scripts/cf-remote-call-bridge.py). For each running phone it listens on `@modem_simulator6520`, `…6521`, …, relays to `@modem_simulator1001`, `…1002`, …, and rewrites the quoted ids in the traffic (`"1001"` ↔ `"6520"`), the same length, so framing is untouched. **Fix:** one mapping in one place (dialed 6520+k ↔ id 1001+k, when connecting and in the id sent).
5. **`RING` means "something changed".** `CallStateUpdate` sends `RING` for every call-state change (`call_service.cpp`), so the caller gets `RING` when the far end answers and again when it hangs up. The simulator never sends `NO CARRIER`, `BUSY` or an alerting state. A real modem does, and that is the part of the event path Cuttlefish doesn't exercise.
6. **The guest RIL polls every 500 ms while a call is dialing or ringing: stock reference-ril.** `UNSOL_…CALL_STATE_CHANGED` with no `AT<` line before it, then `AT+CLCC`, until the call is active or gone: `requestGetCurrentCalls` sets `needRepoll` for any call not `ACTIVE` or `HOLDING` and schedules `sendCallStateChanged` after `TIMEVAL_CALLSTATEPOLL` (500 ms). The two variants that change this (`POLL_CALL_STATE`, `WORKAROUND_ERRONEOUS_ANSWER`) aren't defined in this build (`Android.bp`). A useful backstop, and the reason a call left ringing (say, the bridge stopped mid-call) floods the radio log until the phones restart.
7. **Every failed call looks like a normal hang-up.** `requestDial` sends `ATD` with no response buffer, throwing the reply away on purpose (its comment: the framework polls `GET_CURRENT_CALLS` instead), so `DIAL` comes back successful even when the modem answered `+CME ERROR: 30`. `LAST_CALL_FAIL_CAUSE` has no case in the request switch and falls to the default, "Request not supported. Tech: 32" (error 6), after every call. The framework (`GsmCdmaCallTracker`) maps that error to `NORMAL_CLEARING`, so a refused or failed call is shown as an ordinary hang-up.

In the text path (`sms_service.cpp`, `pdu_parser.cpp`):

8. **The sender's id rides inside the PDU.** `CreateRemotePDU` swaps the dialed number's last four digits for the sender's own id (`1001`), in BCD, not quoted, so a quoted-id rewrite misses it: phone 2 would show the text from 1001, and a reply would go nowhere (the same 2021 root as item 4). The bridge decodes that address field and maps 100N back to 6519+N. The digit count is the same, so the PDU's length doesn't change; `--raw-sms` turns it off.
9. **`+CMT: 0`.** The length field is always 0 where 27.005 wants the TPDU's length. reference-ril ignores it; a real modem sends the real one.
10. **Sending always succeeds.** `HandleSendSMSPDU` answers `+CMGS: <ref>` and `OK` whether or not the remote send reached anyone, and when a status report is asked for it fakes one (`00`, delivered) a second later.
11. **No validity period.** `DecodePDU` skips TP-VPF, so a SUBMIT carrying a validity period is rejected as an invalid PDU. Android sets none by default.
12. **Texting your own number is broken too.** The self-check compares the sender's id (`1001`) with the dialed `6520`, never equal since 2021, so the text goes out the remote path instead (untested).

## 6. AOSP Messaging receives texts but never notifies

Raw: runs `…-002659`, `…-003222` and `…-003750` in `evidence/`, plus the phones' full logcat. Phone 2 received, stored and acknowledged every text but showed nothing: Messaging never asked for a notification at all (no `notification_enqueue`). The chain, in the r32 source:

- Messaging's `BugleNotifications.shouldNotify()` first asks `PhoneUtils.isDefaultSmsApp()`, which goes to `Telephony.Sms.getDefaultSmsPackage()` and then `SmsApplication.getDefaultSmsApplication(ctx, false)`.
- When the app asking *is* the SMS app, `SmsApplication.getApplication()` checks its six exclusive app-ops (`READ_SMS`, `WRITE_SMS`, `RECEIVE_SMS`, `RECEIVE_WAP_PUSH`, `SEND_SMS`, `READ_CELL_BROADCASTS`) and returns nobody if any isn't allowed. So Messaging is told it isn't the default app, and stays silent. Its own process logs it on every text: `com.android.messaging lost android:receive_wap_push: (no permission to fix)`.
- Messaging's manifest (targetSdk 24) requests neither `RECEIVE_WAP_PUSH` nor `READ_CELL_BROADCASTS`, in r32 and in AOSP main, so their uid modes stay `ignore`. The phone process logs `(fixing)` and sets the uid mode on every text; it never sticks.
- Ruled out on the way: the runtime and notification permissions, all granted by default (`POST_NOTIFICATIONS` is `SYSTEM_FIXED`; run `…-002659`), and a package-level `appops set … allow`, which shows `allow` but doesn't override the uid-level `ignore` (run `…-003222`).
- **Fix:** request both permissions in `packages/apps/Messaging/AndroidManifest.xml`, two lines; the SMS role grants both to its holder (`roles.xml`, permission-set `sms`). The diff is [`patches/messaging-0001-request-RECEIVE_WAP_PUSH-READ_CELL_BROADCASTS.patch`](patches/messaging-0001-request-RECEIVE_WAP_PUSH-READ_CELL_BROADCASTS.patch). `m messaging`, then `adb install -r` puts it on each phone as an update of the platform-signed system app, and the role grants both on install. In run `…-003750` Messaging notified with sound 6 ms after storing the text (`notification_enqueue … sound=content://settings/system/notification_sound`).
- Installed this way, the patched app lives in each phone's data partition, not the image: a wipe brings stock Messaging back until the images are rebuilt.

## 7. Porting reference-ril to a real AT modem

The whole voice call above is four standard 27.007 commands (`ATD<n>;`, `AT+CLCC`, `AT+CHLD=1x`, `AT+CMUT`), answering adds `ATA`, and texts are `AT+CMGS`, `+CMT` and `AT+CNMA` (27.005). So the RIL Cuttlefish runs is a reasonable starting point for a real LTE module such as a Quectel EC25. Where to start, and what has to change:

- **Start from Cuttlefish's copy** in `device/google/cuttlefish/guest/hals/ril/`: `reference-libril` (`libril-modem-lib`, which serves the AIDL `IRadio*/slot1` instances through the radio compat layer) plus `reference-ril` (`libcuttlefish-ril-2`: `reference-ril.c`, about 6,500 lines, `atchannel.c`, `at_tok.c`), shipped as the `com.google.cf.rild` APEX. Not `hardware/ril`, whose `libril` speaks only the HIDL radio 1.x. Keep the AT channel, the call-list parsing, and the call and SMS handlers.
- **The transport.** It reaches the simulator over vsock; a USB modem is a tty such as `/dev/ttyUSB2`. The open path makes the line raw (`c_lflag = 0`) only for `/dev/ttyS*`, so a ttyUSB would stay canonical with echo, and `AT+CMGS`'s `> ` prompt has no line end, so sending a text would hang. Extend the raw-mode branch to ttyUSB.
- **Events.** reference-ril already turns `RING`, `+CRING`, `NO CARRIER` and `+CCWA` into `UNSOL_…CALL_STATE_CHANGED`. `BUSY` and a late `NO ANSWER` fall through to "Unexpected unsolicited", and only the 500 ms poll (item 6) catches them. On an EC25 the unsolicited events must be switched on and routed to the AT port (`AT+QURCCFG="urcport","usbat"`, `AT+QINDCFG="all",1`, `AT+CLIP=1`); keep the poll.
- **The failure path.** `DIAL` should pass on the modem's error, and `LAST_CALL_FAIL_CAUSE` should read `AT+CEER` (item 7). On a module whose IMS stack runs in its own firmware, that is where an unregistered VoLTE shows up; without it, a failed call just ends, with no reason on screen or in the log.
- **The mute fix** (item 3): on real hardware an `AT+CMUT?` error would crash the RIL.
- **Data.** The Cuttlefish-only blocks (the `buried_eth0` interface, `set_Ip_Addr`) give way to the module's USB network interface; data doesn't go over AT.
- **The SMS app** needs the Messaging patch (section 6) in the image.

## 8. A running Cuttlefish host is open to the LAN

With a phone running, `ss -ltn` showed these listening on every interface: **6520** (adb, which is a root shell on a userdebug build; 6521… for more phones) and **8443** (`launch_cvd`'s web UI), plus **1080** and **1443** (`cuttlefish-operator`, an enabled service, so presumably always). On a host without a firewall, anyone on the network can reach them. Two fixes:

- `operator_listen_address=127.0.0.1` in `/etc/default/cuttlefish-operator` (the package ships `0.0.0.0`), then `sudo systemctl restart cuttlefish-operator`: closes 1080/1443 for good.
- For the current boot, drop all of them from outside (loopback keeps working; skips itself if already in place):

      sudo nft list table inet cf_lan_guard >/dev/null 2>&1 || sudo nft -f - <<'EOF'
      table inet cf_lan_guard {
        chain input {
          type filter hook input priority 0; policy accept;
          iifname "lo" accept
          tcp dport { 1080, 1443, 6520-6527, 8443 } drop
        }
      }
      EOF

Also from the package defaults: guests resolve DNS through Google's 8.8.8.8 unless `dns_servers` is set in `/etc/default/cuttlefish-host-resources`.

## 9. Upstream

None of these has been sent upstream yet.

| Fix | Where it goes | Size |
|---|---|---|
| The two-phone id mapping (item 4) | GitHub pull request to `google/android-cuttlefish` (after the Google CLA) | one mapping in one place |
| `+CLCC` `<mode>` (item 1) | the same | three conversions |
| The inverted mute test (item 3) | AOSP `device/google/cuttlefish` (Gerrit) | two characters |
| Messaging's two permissions (section 6) | AOSP `packages/apps/Messaging` (Gerrit) | two lines |
