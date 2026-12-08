# aosp-phone

Android's telephony stack traced end to end on Cuttlefish, with the tools and fixes that came out of it. This is groundwork for a DIY daily-driver phone.

**The goal** is a phone owned down to the firmware: a Radxa ROCK 5B (RK3588) with a Quectel EC25-AF LTE modem, running mainline-kernel AOSP 15 (the [RadicalES](https://github.com/RadicalES) port), with the parts modern phones dropped (headphone jack, swappable battery, microSD, physical SIM) and real VoLTE calls on a US carrier. The board is out of stock for now, so this phase runs board-free on [Cuttlefish](https://source.android.com/docs/devices/cuttlefish), Google's virtual Android device. It builds AOSP, boots it, and follows calls and texts from the framework down to the simulated modem's AT commands. Most of that software path carries over to the real build.

## What came out of it

Two Cuttlefish phones on one host can't call or text each other, and haven't been able to since 2021. A small bridge fixes that without patching anything. Tracing calls and texts through it turned up four upstream bugs:

| | Where | Bug | Effect | Fix |
|---|---|---|---|---|
| **A** | `modem_simulator` ([google/android-cuttlefish](https://github.com/google/android-cuttlefish)) | A 2021 change gave each simulator a new socket id, but the dial code still connects to `@modem_simulator<dialed number>` | Phones can't call or text each other: `+CME ERROR: 30` | One mapping. Workaround: [`scripts/cf-remote-call-bridge.py`](scripts/cf-remote-call-bridge.py) |
| **B** | `modem_simulator` | `+CLCC` `<mode>` is written from an internal bool, inverted | Every outgoing voice call is reported as data (`nonvoc`) | Convert at the AT boundary (3 places) |
| **C** | Cuttlefish guest RIL (`device/google/cuttlefish`, `reference-ril.c`) | `requestSetMute` / `requestGetMute` test `p_response->success` the wrong way round | `SET_MUTE` fails on `OK`; `GET_MUTE` after an `ERROR` dereferences null | A `!` in each |
| **D** | AOSP Messaging (`packages/apps/Messaging`) | The manifest lacks `RECEIVE_WAP_PUSH` and `READ_CELL_BROADCASTS` | Messaging is told it isn't the default SMS app, so texts arrive silently with no notification | Two lines: [`patches/messaging-0001-…`](patches/messaging-0001-request-RECEIVE_WAP_PUSH-READ_CELL_BROADCASTS.patch) |

The traces, the source references and eight smaller simulator and RIL quirks are in **[FINDINGS.md](FINDINGS.md)**. It also covers porting reference-ril to a real AT modem and the ports a running Cuttlefish host leaves open to the LAN.

## What's here

| Path | What |
|---|---|
| [`FINDINGS.md`](FINDINGS.md) | The write-up: the stack, call and SMS traces, twelve quirks, the Messaging bug, porting notes, LAN exposure |
| [`scripts/cf-remote-call-bridge.py`](scripts/cf-remote-call-bridge.py) | Lets two (up to eight) Cuttlefish phones on one host call and text each other. Python 3, no dependencies |
| [`scripts/cf-two-phone-capture.sh`](scripts/cf-two-phone-capture.sh) | A one-terminal test that starts the bridge, records both radio logs and the bridge traffic, and drives calls and texts from the keyboard over adb |
| [`patches/`](patches/) | Diffs against the AOSP tree (Messaging's two permissions) |
| [`evidence/`](evidence/) | The raw captures behind every table in FINDINGS.md: one outgoing call (12-04), a call between two phones (12-07), texts both ways and the notification hunt (12-08) |

## Try it

You need an AOSP 15 Cuttlefish build (`aosp_cf_x86_64_phone-…-userdebug`, tested on `android-15.0.0_r32`), the Cuttlefish host packages (`cuttlefish-base`, `cuttlefish-user`) and Python 3.7+ on a Linux host.

**Two phones calling each other:**

    launch_cvd --num_instances=2              # from the AOSP tree after lunch; wait for two VIRTUAL_DEVICE_BOOT_COMPLETED
    python3 scripts/cf-remote-call-bridge.py  # second terminal; Ctrl-C stops it

Then phone 1 dials or texts **6521**, and phone 2 dials or texts **6520**. Both screens are at `https://localhost:8443` (**Show All**).

**The recorded test:** run `scripts/cf-two-phone-capture.sh` instead of the bridge. It starts the bridge itself, then: `d` phone 1 dials, `a` phone 2 answers, `h` phone 2 hangs up, `t` / `r` text each way, `i` lists both phones' stored texts, `q` stops. Captures go to `evidence/` (or `$CF_EVIDENCE_DIR`). adb comes from `PATH`, else from `$ANDROID_BUILD_TOP/out/host/linux-x86/bin`.

**Texts that notify:** stock Messaging stores incoming texts but never notifies (bug D). Patch it and install it as an update:

    cd "$ANDROID_BUILD_TOP/packages/apps/Messaging" && git apply /path/to/aosp-phone/patches/messaging-0001-*.patch
    cd "$ANDROID_BUILD_TOP" && m messaging
    for p in 6520 6521; do adb -s 0.0.0.0:$p install -r out/target/product/vsoc_x86_64/product/app/messaging/messaging.apk; done

A phone wipe brings stock Messaging back until the images are rebuilt.

> **Heads-up:** while a phone runs, adb (a root shell on userdebug) and the web UI listen on every interface. [FINDINGS.md §8](FINDINGS.md#8-a-running-cuttlefish-host-is-open-to-the-lan) has the fix.

## Status

- [x] AOSP 15 r32 for Cuttlefish built and booted (2026-12-04)
- [x] An outgoing call traced from framework to AT commands (2026-12-04)
- [x] Two virtual phones calling each other, through the bridge (2026-12-07)
- [x] Texts both ways, and notifications, with the Messaging patch (2026-12-08)
- [ ] Upstream patches A–D
- [ ] Build manifest: a settings page listing every component with its version and hash
- [ ] Real hardware: ROCK 5B + EC25-AF and a reference-ril fork for the module (waiting on the board)

## License

Code and patches: [Apache License 2.0](LICENSE), the same as AOSP and Cuttlefish. Documentation and the evidence logs: [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

Android is a trademark of Google LLC. This project isn't affiliated with Google, Radxa, Quectel or RadicalES.
