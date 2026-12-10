#!/usr/bin/env python3
"""Build the corpus the diarization benchmark reads (DiarizationEvalTests).

    scripts/diarization_corpus.py <directory>

Downloads three AMI test meetings (four speakers each, CC BY 4.0) with the
reference labels pyannote publishes its scores against, and derives a
one-speaker track from each: the same timeline with everything silenced except
one person's solo speech, standing in for the far side of a 1:1 call. The audio
stays out of the repository.
"""

import array
import pathlib
import sys
import urllib.request
import wave
from collections import Counter

MEETINGS = ("EN2002a", "IS1009a", "TS3003a")
AUDIO = "https://groups.inf.ed.ac.uk/ami/AMICorpusMirror//amicorpus/{0}/audio/{0}.Mix-Headset.wav"
LABELS = (
    "https://raw.githubusercontent.com/pyannote/AMI-diarization-setup/main/"
    "only_words/rttms/test/{0}.rttm"
)
FRAME = 160  # 10 ms at 16 kHz


def fetch(url, path):
    if not path.exists():
        partial = path.with_suffix(path.suffix + ".part")
        urllib.request.urlretrieve(url, partial)
        partial.rename(path)


def solo(directory, name):
    with wave.open(str(directory / f"{name}.wav")) as source:
        audio = array.array("h", source.readframes(source.getnframes()))
    frames = len(audio) // FRAME
    active = [set() for _ in range(frames)]
    for line in (directory / f"{name}.rttm").read_text().splitlines():
        fields = line.split()
        start, length, speaker = float(fields[3]), float(fields[4]), fields[7]
        for i in range(int(start * 100), min(frames, int((start + length) * 100))):
            active[i].add(speaker)
    top = Counter(next(iter(s)) for s in active if len(s) == 1).most_common(1)[0][0]

    output = array.array("h", bytes(2 * frames * FRAME))
    runs, opened = [], None
    for i in range(frames + 1):
        if i < frames and active[i] == {top}:
            output[i * FRAME : (i + 1) * FRAME] = audio[i * FRAME : (i + 1) * FRAME]
            opened = i if opened is None else opened
        elif opened is not None:
            runs.append((opened / 100, (i - opened) / 100))
            opened = None
    with wave.open(str(directory / f"solo-{name}.wav"), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(16000)
        out.writeframes(output.tobytes())
    (directory / f"solo-{name}.rttm").write_text(
        "".join(f"SPEAKER {name} 1 {s:.2f} {d:.2f} <NA> <NA> {top} <NA> <NA>\n" for s, d in runs)
    )


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    directory = pathlib.Path(sys.argv[1])
    directory.mkdir(parents=True, exist_ok=True)
    for name in MEETINGS:
        fetch(AUDIO.format(name), directory / f"{name}.wav")
        fetch(LABELS.format(name), directory / f"{name}.rttm")
        solo(directory, name)
        print(name)


if __name__ == "__main__":
    main()
