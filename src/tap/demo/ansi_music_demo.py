#!/usr/bin/env python3
"""Play ANSI music in Ghostty TAP, the way BBS terminals did.

    ansi_music_demo.py            play a short tune, then a DECPS scale
    ansi_music_demo.py 'T150 L8 O4 CDEFGAB>C'

A music string is sent as SyncTERM ANSI music: `ESC [ |`, the string in
the language of BASIC's PLAY statement, then `^N` (0x0E). The scale is
sent as DECPS (`ESC [ vol ; dur ; note , ~`), one note per sequence.

A terminal without ANSI music shows the music string as text. Ghostty TAP
plays it unless its config sets `ansi-music = false`.
"""

import sys
import time

# "Ode to Joy", which is in the public domain.
TUNE = (
    "T140 MN L4 O4 "
    "EEFG GFED CCDE E.D8D2 "
    "EEFG GFED CCDE D.C8C2"
)


def music(text: str) -> None:
    sys.stdout.write(f"\x1b[|{text}\x0e")
    sys.stdout.flush()


def decps(volume: int, duration: int, note: int) -> None:
    sys.stdout.write(f"\x1b[{volume};{duration};{note},~")
    sys.stdout.flush()


def main() -> None:
    if len(sys.argv) > 1:
        music(" ".join(sys.argv[1:]))
        return

    print("SyncTERM ANSI music: Ode to Joy")
    music(TUNE)
    time.sleep(14)

    print("DECPS: a C major scale, C5 to C6")
    for note in (1, 3, 5, 6, 8, 10, 12, 13):
        decps(7, 8, note)  # 8/32 of a second each
    time.sleep(2.5)


if __name__ == "__main__":
    main()
