#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""cf-remote-call-bridge -- let two Cuttlefish phones call each other (workaround).

Why: since AOSP change 1741501 (2021, "Split host_port into adb_host_port and
modem_simulator_host_id") each modem_simulator listens on the abstract socket
@modem_simulator<1000+N> (1001, 1002, ...), but its dial code still treats only
6520-6527 as another phone and connects to @modem_simulator<dialed number>
(call_service.cpp HandleDial, modem_service.cpp ConnectToRemoteCvd). Nothing
listens there, so dialing 6521 fails with +CME ERROR: 30. The phones also name
themselves 1001/1002 in AT+REMOTECALL, so the caller could never match the
callee's answer or hang-up to its call ("6521").

What: for every running phone N, listen on @modem_simulator<6519+N> and relay
to @modem_simulator<1000+N>, rewriting the quoted ids in the traffic
("1001" -> "6520", "1002" -> "6521", ...) both ways. Same length, so framing is
untouched. Nothing on disk changes; the bridge exists only while it runs.

Texts: the sender's id travels inside the PDU of AT+REMOTESMS, not quoted --
CreateRemotePDU (pdu_parser.cpp) writes it as BCD digits into the address field
-- so the receiver would show the sender as 1001 and a reply would go nowhere.
The bridge decodes that address and maps a trailing 100N back to 6519+N (same
digit count, so the PDU length is unchanged). --raw-sms turns this off.

Usage (on the Cuttlefish host, once two phones are up: `launch_cvd --num_instances=2`):
    python3 scripts/cf-remote-call-bridge.py [--raw-sms]
Then phone 1 dials or texts 6521 (or phone 2 dials or texts 6520). Ctrl-C stops it.
"""
import asyncio
import re
import sys
import time

ID_BASE, PORT_BASE, MAX_PHONES = 1000, 6519, 8
ID_RE = re.compile(rb'"100([1-8])"')
SMS_RE = re.compile(rb'(AT\+REMOTESMS=)([0-9A-Fa-f]+)')
FIX_SMS = "--raw-sms" not in sys.argv[1:]


def log(msg):
    print(time.strftime("%H:%M:%S"), msg, flush=True)


def running_ids():
    """Modem simulator ids (1001...) with a listening abstract socket."""
    found = set()
    try:
        with open("/proc/net/unix") as f:
            for line in f:
                m = re.search(r"@modem_simulator(\d{4})\s*$", line)
                if m:
                    found.add(int(m.group(1)))
    except OSError:
        pass
    return sorted(i for i in found if ID_BASE < i <= ID_BASE + MAX_PHONES)


def fix_sms_sender(pdu):
    """Return (pdu, old, new): the AT+REMOTESMS PDU with a sender id 100N in
    its address field replaced by 6519+N. Layout (what CreateRemotePDU writes):
    SCA-len [SCA] | PDU-type | MR | addr-len (digits) | TOA | BCD digits | ..."""
    try:
        p = 2 + int(pdu[0:2], 16) * 2 + 2 + 2      # skip SCA, PDU type, MR
        ndig = int(pdu[p:p + 2], 16)
        start = p + 4                              # past the length and TOA
        end = start + (ndig + 1) // 2 * 2
        bcd = pdu[start:end]
        if len(bcd) != end - start:
            return pdu, None, None
        digits = "".join(bcd[i + 1] + bcd[i] for i in range(0, len(bcd), 2))[:ndig]
    except ValueError:
        return pdu, None, None
    m = re.fullmatch(r"(\d*)100([1-8])", digits)
    if not m:
        return pdu, digits, None
    new = m.group(1) + str(PORT_BASE + int(m.group(2)))
    padded = new + ("F" if len(new) % 2 else "")
    new_bcd = "".join(padded[i + 1] + padded[i] for i in range(0, len(padded), 2))
    return pdu[:start] + new_bcd + pdu[end:], digits, new


def _sms_sub(m):
    pdu, old, new = fix_sms_sender(m.group(2).decode())
    if new:
        log(f"SMS sender {old} -> {new} (PDU address rewritten)")
    elif old:
        log(f"SMS sender {old} left as is")
    return m.group(1) + pdu.encode()


def rewrite(chunk):
    chunk = ID_RE.sub(lambda m: b'"%d"' % (PORT_BASE + int(m.group(1))), chunk)
    if FIX_SMS:
        chunk = SMS_RE.sub(_sms_sub, chunk)
    return chunk


async def pump(reader, writer, tag):
    buf = b""
    try:
        while True:
            data = await reader.read(4096)
            if not data:
                break
            buf += data
            cut = buf.rfind(b"\r") + 1  # forward whole commands only
            if cut:
                out, buf = rewrite(buf[:cut]), buf[cut:]
                for line in out.split(b"\r"):
                    if line:
                        log(f"{tag} {line.decode(errors='replace')}")
                writer.write(out)
                await writer.drain()
        if buf:
            writer.write(rewrite(buf))
            await writer.drain()
    except (ConnectionError, OSError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


def make_handler(n):
    port, mid = PORT_BASE + n, ID_BASE + n

    async def handle(caller_r, caller_w):
        try:
            callee_r, callee_w = await asyncio.open_unix_connection(
                "\0modem_simulator%d" % mid)
        except OSError as e:
            log(f"phone {n} ({port}): @modem_simulator{mid} unreachable: {e}")
            caller_w.close()
            return
        log(f"connection into phone {n} ({port}) -> @modem_simulator{mid}")
        await asyncio.gather(pump(caller_r, callee_w, f"  to {port}:"),
                             pump(callee_r, caller_w, f"from {port}:"))
        log(f"connection into phone {n} ({port}) closed")

    return handle


async def main():
    ids = running_ids()
    if len(ids) < 2:
        print(f"Found modem simulators: {ids or 'none'}. Start two phones first "
              "(launch_cvd --num_instances=2).")
        return 1
    servers = []
    for mid in ids:
        n = mid - ID_BASE
        try:
            servers.append(await asyncio.start_unix_server(
                make_handler(n), path="\0modem_simulator%d" % (PORT_BASE + n)))
        except OSError as e:
            print(f"Can't listen on @modem_simulator{PORT_BASE + n}: {e} "
                  "(a bridge already running?)")
            return 1
        log(f"phone {n}: dial {PORT_BASE + n} -> @modem_simulator{mid}")
    log("SMS sender rewrite " + ("on" if FIX_SMS else "off (--raw-sms)") + ".")
    log("Bridge up. Ctrl-C to stop.")
    await asyncio.gather(*(s.serve_forever() for s in servers))


if __name__ == "__main__":
    try:
        sys.exit(asyncio.run(main()))
    except KeyboardInterrupt:
        log("Bridge stopped.")
