#!/usr/bin/env python3
"""Regenerate the M9-T2 audio fixtures in test/fixtures/audio/.

The fixtures are COMMITTED (deterministic goldens — CI never runs this);
this script documents exactly how they were made and regenerates them
byte-identically. miniaudio (the engine's decode layer, M9-T2) reads them
back; test/native/test_audio_decode.c pins their decoded hashes.

Contents (48 kHz throughout — R-AUDIO-16's budget rate):

  clip.wav / clip.flac   2.0 s STEREO short clip / music bed: a 440 Hz +
                         660 Hz pair with a 2 Hz exponential decay, the two
                         channels phase-offset so a bus/master gain or a
                         swap is observable. The WAV is written from exact
                         int16 samples; the FLAC is encoded from those SAME
                         int16 samples, so the two are a bit-perfect lossless
                         pair — the decode test asserts their decoded f32 is
                         identical (FLAC losslessness, R-AUDIO-9's
                         streamable-long-form path).
  click.wav / click.flac 0.25 s MONO one-shot: a 1 kHz burst with a short
                         attack/decay envelope — the short-clip / one-shot
                         shape (R-AUDIO-9's short-clip path) and the natural
                         loop-point fixture for the mixer/stream tests.

Determinism: the sample math is pure numpy (no RNG); the int16 conversion is
a fixed round-half-away-from-zero with clamp; soundfile writes PCM_16 losslessly
for both containers (verified: int16 round-trips exactly, WAV == FLAC). So a
re-run is byte-identical and the committed decoded hashes stay valid.

Regeneration needs libsndfile via the `soundfile` package (the WAV half is
plain RIFF/PCM, but one tool for both keeps them provably in sync):

    python3 -m venv /tmp/afix && /tmp/afix/bin/pip install soundfile
    /tmp/afix/bin/python tools/gen_audio_fixtures.py
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, os.pardir, "test", "fixtures", "audio")

SAMPLE_RATE = 48000


def _to_s16(f32):
    """Float [-1, 1] -> int16, round-half-away-from-zero, clamped."""
    import numpy as np
    return np.clip(np.rint(np.asarray(f32, dtype=np.float64) * 32767.0),
                   -32768, 32767).astype(np.int16)


def make_clip():
    """2.0 s stereo: 440 Hz + 660 Hz, exp decay, channels phase-offset."""
    import numpy as np
    n = int(SAMPLE_RATE * 2.0)
    t = np.arange(n, dtype=np.float64) / SAMPLE_RATE
    env = np.exp(-2.0 * t)
    left = 0.4 * np.sin(2 * np.pi * 440.0 * t) * env
    right = 0.4 * np.sin(2 * np.pi * 660.0 * t + np.pi / 3) * env
    return np.stack([_to_s16(left), _to_s16(right)], axis=1)  # (n, 2) int16


def make_click():
    """0.25 s mono: 1 kHz burst with a short attack/decay envelope."""
    import numpy as np
    n = int(SAMPLE_RATE * 0.25)
    t = np.arange(n, dtype=np.float64) / SAMPLE_RATE
    # 5 ms attack, 50 ms release, flat between — a bounded one-shot envelope.
    env = np.minimum(np.minimum(t / 0.005, 1.0),
                     np.minimum((0.25 - t) / 0.05, 1.0))
    env = np.clip(env, 0.0, 1.0)
    mono = 0.5 * np.sin(2 * np.pi * 1000.0 * t) * env
    return _to_s16(mono)  # (n,) int16


def main() -> int:
    try:
        import soundfile as sf  # noqa: F401
    except ImportError:
        sys.stderr.write(
            "soundfile is required to regenerate the audio fixtures "
            "(libsndfile). See the module docstring for the venv recipe.\n")
        return 1

    os.makedirs(FIXTURES, exist_ok=True)
    written = []
    for name, data in (("clip", make_clip()), ("click", make_click())):
        for ext in ("wav", "flac"):
            path = os.path.join(FIXTURES, f"{name}.{ext}")
            sf.write(path, data, SAMPLE_RATE, subtype="PCM_16")
            written.append((os.path.relpath(path, HERE), len(data)))
    for rel, n in written:
        print(f"wrote {rel}  ({n} samples @ {SAMPLE_RATE} Hz)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
