#!/usr/bin/env python3
"""Try Ghostty's Terminal Audio Protocol support from a shell.

    tap_demo.py probe
    tap_demo.py play MUSIC.ogg [CUE.ogg]

`probe` sends `a=q` followed by a DA1 request, the draft's sentinel probe,
and prints the capability reply if the terminal answers before DA1.

`play` uploads MUSIC.ogg to the rg-mix-1 music bus and loops it with a
fade-in, fires CUE.ogg on the effects bus a few times (the music keeps
playing), then fades the music out. Files must be Ogg Opus at 48 kHz, for
example `ffmpeg -i in.wav -c:a libopus -b:a 64k out.ogg`.

Ghostty TAP has the protocol on unless its config sets `audio-protocol = false`.
Set TAP_DEMO_LOG to a file path to also record results there.
"""

import base64
import os
import select
import sys
import termios
import time
import tty

CHUNK = 3072  # raw bytes per APC, a multiple of 3 as the draft requires


def log(*args) -> None:
    print(*args)
    path = os.environ.get("TAP_DEMO_LOG")
    if path:
        with open(path, "a") as f:
            print(*args, file=f)


def ask(query: str) -> bytes:
    """Send a query plus DA1 and return everything up to the DA1 reply."""
    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    tty.setraw(fd)
    try:
        sys.stdout.write(query + "\x1b[c")
        sys.stdout.flush()
        reply = b""
        deadline = time.time() + 2
        while time.time() < deadline:
            ready, _, _ = select.select([fd], [], [], 0.1)
            if ready:
                reply += os.read(fd, 1024)
                if reply.rstrip().endswith(b"c"):
                    break
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
    return reply


def tap_reply(reply: bytes) -> str | None:
    start = reply.find(b"\x1b_A")
    if start < 0:
        return None
    end = reply.find(b"\x1b\\", start)
    return reply[start + 3 : end].decode(errors="replace")


def apc(body: str) -> None:
    sys.stdout.write("\x1b_A" + body + "\x1b\\")
    sys.stdout.flush()


def upload(stream_id: int, data: bytes, music: bool) -> None:
    for offset in range(0, len(data), CHUNK):
        chunk = base64.b64encode(data[offset : offset + CHUNK]).decode()
        more = 1 if offset + CHUNK < len(data) else 0
        if offset == 0:
            bus = ",b=1" if music else ""
            head = f"a=t,t=d,i={stream_id},s=ogg/opus,r=48000,c=2,P=0{bus},m={more},q=2"
        else:
            head = f"a=t,i={stream_id},m={more},q=2"
        apc(head + ";" + chunk)


def probe() -> int:
    reply = ask("\x1b_Aa=q\x1b\\")
    text = tap_reply(reply)
    if text is None:
        log("No TAP reply: the terminal does not support it (or it is disabled).")
        log("Raw reply:", reply)
        return 1
    log("TAP reply:", text)
    return 0


def state(stream_id: int) -> str:
    return tap_reply(ask(f"\x1b_Aa=q,i={stream_id}\x1b\\")) or "no reply"


def play(music_path: str, cue_path: str | None) -> int:
    music_id, cue_id = 0x5EED0001, 0x5EED0002
    with open(music_path, "rb") as f:
        upload(music_id, f.read(), music=True)
    if cue_path:
        with open(cue_path, "rb") as f:
            upload(cue_id, f.read(), music=False)

    log("Music fading in...")
    apc(f"a=p,i={music_id},p=1,k=0,v=60,L=4294967295,F=1500,q=2")
    time.sleep(3)
    log("music:", state(music_id))
    if cue_path:
        for n in range(4):
            apc(f"a=p,i={cue_id},p=1,k=0,q=2")
            time.sleep(0.5)
            log(f"cue {n + 1}:", state(cue_id), "| music:", state(music_id))
            time.sleep(0.5)
    time.sleep(2)
    log("Music fading out...")
    apc(f"a=p,i={music_id},p=3,F=2000,q=2")
    time.sleep(2.5)
    log("music after stop:", state(music_id))
    apc(f"a=d,i={music_id},q=2")
    if cue_path:
        apc(f"a=d,i={cue_id},q=2")
    log("Done.")
    return 0


def main() -> int:
    if len(sys.argv) >= 2 and sys.argv[1] == "probe":
        return probe()
    if len(sys.argv) >= 3 and sys.argv[1] == "play":
        return play(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else None)
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
