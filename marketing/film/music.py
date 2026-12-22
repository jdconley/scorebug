# uv run --with numpy marketing/film/music.py <out.wav>
# The film's soundtrack, synthesised from scratch (nothing sampled or licensed): a 120 BPM drumline
# groove in E minor, with the gym's own sounds on the cuts. Times match film.js.
import sys
import wave

import numpy as np

SR, DURATION, BEAT = 48000, 37.0, 0.5
N = int(SR * DURATION)
rng = np.random.default_rng(25)
drums, bass, synth, fx = (np.zeros((N, 2)) for _ in range(4))


def span(seconds):
    return np.arange(int(SR * seconds)) / SR


def put(bus, at, sound, gain=1.0, pan=0.0):
    if sound.ndim == 1:
        angle = (pan + 1) * np.pi / 4
        sound = np.stack([sound * np.cos(angle), sound * np.sin(angle)], 1) * 1.414
    i = int(round(at * SR))
    if i < 0 or i >= N:
        return
    sound = sound[: N - i]
    bus[i : i + len(sound)] += sound * gain


def band(x, low, high):
    """A soft FFT band-pass."""
    f = np.fft.rfftfreq(len(x), 1 / SR)
    shape = 1 / (1 + (f / high) ** 6) * (1 - 1 / (1 + (f / max(low, 1)) ** 6))
    return np.fft.irfft(np.fft.rfft(x, axis=0) * (shape if x.ndim == 1 else shape[:, None]), len(x), axis=0)


def noise(seconds, low, high):
    x = band(rng.standard_normal(int(SR * seconds)), low, high)
    return x / (np.abs(x).max() + 1e-9)


def env(x, attack, decay):
    t = np.arange(len(x)) / SR
    return x * np.minimum(1, t / attack) * np.exp(-t / decay)


def kick(deep=1.0):
    t = span(0.5)
    phase = 2 * np.pi * np.cumsum(46 + 130 * np.exp(-t / 0.028)) / SR
    body = np.tanh(2.2 * np.sin(phase)) * np.exp(-t / (0.16 * deep))
    return body + env(noise(0.5, 1500, 7000), 0.0005, 0.005) * 0.35


def clap():
    x = np.zeros(int(SR * 0.4))
    for d in (0, 0.011, 0.023):
        b = env(noise(0.35, 900, 5200), 0.0005, 0.012 if d < 0.02 else 0.09)
        x[int(d * SR) : int(d * SR) + len(b)] += b
    return x


def snare(open_=0.09):
    t = span(0.3)
    return env(noise(0.3, 1200, 9500), 0.0005, open_) * 0.8 + np.sin(2 * np.pi * 205 * t) * np.exp(-t / 0.05) * 0.5


def hat(decay=0.022):
    return env(noise(0.18, 7500, 16000), 0.0004, decay)


def saw(f, seconds, detune=0.006, partials=30):
    t = span(seconds)
    out = np.zeros_like(t)
    for d in (-detune, 0, detune):
        for k in range(1, partials):
            if f * k > 9000:
                break
            out += np.sin(2 * np.pi * f * (1 + d) * k * t + k * d * 900) / k
    return out / 4


def note(name):
    names = {"C": 0, "D": 2, "E": 4, "F#": 6, "G": 7, "A": 9, "B": 11}
    return 440 * 2 ** ((names[name[:-1]] + 12 * (int(name[-1]) + 1) - 69) / 12)


def smack(size=1.0):
    """A palm on leather: click, slap and the hollow pop of the ball."""
    t = span(0.35)
    pop = np.sin(2 * np.pi * np.cumsum(150 + 190 * np.exp(-t / 0.02)) / SR) * np.exp(-t / (0.055 * size))
    return pop + env(noise(0.35, 700, 4800), 0.0004, 0.018) * 0.9


def boom():
    t = span(2.2)
    low = np.sin(2 * np.pi * np.cumsum(33 + 70 * np.exp(-t / 0.09)) / SR) * np.exp(-t / 0.65)
    return np.tanh(1.8 * low) + env(noise(2.2, 60, 2600), 0.001, 0.22) * 0.55


def whistle(seconds):
    """A referee's pea whistle: two close tones and a fast warble."""
    t = span(seconds)
    warble = 1 + 0.35 * np.sign(np.sin(2 * np.pi * 38 * t))
    tone = np.sin(2 * np.pi * 2850 * t + 2.5 * np.sin(2 * np.pi * 38 * t)) + 0.7 * np.sin(2 * np.pi * 3020 * t)
    edge = np.minimum(1, np.minimum(t / 0.012, (seconds - t) / 0.03))
    return band((tone * warble + noise(seconds, 2300, 4200) * 0.5) * edge, 1800, 8000) * 0.5


def riser(seconds):
    t = span(seconds)
    p = t / seconds
    x = noise(seconds, 500, 9000) * p**2.6
    return x + np.sin(2 * np.pi * np.cumsum(180 * 2 ** (3 * p)) / SR) * p**3 * 0.25


def crowd(seconds, attack, decay):
    """A gym erupting: wide, vowel-shaped noise with many uneven swells."""
    t = span(seconds)
    sides = []
    for _ in range(2):
        x = noise(seconds, 350, 1100) + 0.8 * noise(seconds, 1000, 2900)
        swell = sum(np.sin(2 * np.pi * f * t + rng.uniform(0, 7)) for f in rng.uniform(1.5, 9, 9)) / 9
        voices = sum(
            np.sin(2 * np.pi * np.cumsum(f * (1 + 0.05 * np.sin(2 * np.pi * rng.uniform(3, 6) * t + f))) / SR)
            for f in rng.uniform(420, 1250, 16)
        ) / 16
        sides.append((x * (1 + 0.6 * swell) + voices * 0.9) * np.minimum(1, t / attack) * np.exp(-np.maximum(0, t - attack) / decay))
    return np.stack(sides, 1)


def chord(names, seconds, decay, cutoff):
    x = sum(saw(note(n), seconds) for n in names) / len(names)
    return env(band(x, 120, cutoff), 0.004, decay)


beat = lambda b: b * BEAT

# 0-4 s: sparse. A stomp lands with each line.
for at in (0.0, 0.5, 1.0, 2.0, 2.5, 3.0):
    put(drums, at, kick(1.5), 0.95)
    put(drums, at, clap(), 0.45)
put(synth, 0, env(band(saw(note("E2"), 4.0), 40, 420), 0.4, 6), 0.5)
put(fx, 2.95, smack(0.7), 0.35, 0.4)
put(fx, 3.25, whistle(0.42), 0.3, 0.15)
put(fx, 2.4, riser(1.6), 0.5)
put(fx, 3.7, smack(1.3), 1.0)

# The groove: 4-28 s, with a breath before each section. It drops out between matches (12-16 s),
# where the screensaver has the room to itself.
progression = [("E1", ("E3", "G3", "B3")), ("C2", ("E3", "G3", "C4")), ("G1", ("D3", "G3", "B3")), ("D2", ("D3", "F#3", "A3"))]
for bar in (2, 3, 4, 5, 8, 9, 10, 11, 12, 13):
    t0 = bar * 2.0
    root, voicing = progression[(bar - 2) % 4]
    last = bar in (3, 5, 9, 11, 13)
    for b in (0, 0.75, 1.5, 2, 2.75, 3.5):
        if last and b > 3:
            continue
        put(drums, t0 + beat(b), kick(), 0.95 if b in (0, 2) else 0.62)
    for b in (1, 3):
        put(drums, t0 + beat(b), clap(), 0.62)
        put(drums, t0 + beat(b), snare(), 0.5)
    for s in range(16):  # drumline sixteenths
        accent = s % 4 == 2
        put(drums, t0 + s * BEAT / 4, hat(0.05 if accent else 0.018), 0.26 if accent else 0.12, 0.35 * (-1) ** s)
        if s in (3, 6, 7, 11, 14, 15) or (last and s > 11):
            put(drums, t0 + s * BEAT / 4, snare(0.03), 0.17 + 0.02 * s / 2, -0.25)
    for s in range(8):  # bass, eighths with an octave skip
        f = note(root) * (2 if s in (3, 6) else 1)
        put(bass, t0 + s * BEAT / 2, env(np.tanh(1.6 * band(saw(f, 0.24), 30, 620)), 0.003, 0.16), 0.8)
    for b in (0, 0.75, 1.5, 2.5, 3.25):
        stab = chord(voicing, 0.5, 0.15, 1500 + 250 * (bar - 2))
        put(synth, t0 + beat(b), stab, 0.6, -0.3)
        put(synth, t0 + beat(b) + 0.013, stab, 0.6, 0.3)
    if bar >= 8:  # a lead hook once the show's over
        hook = {0: "B4", 1: "E5", 1.5: "D5", 2: "B4", 2.75: "G4", 3: "A4", 3.5: "B4"}
        for b, n in hook.items():
            put(synth, t0 + beat(b), env(band(saw(note(n), 0.35), 300, 4200), 0.004, 0.13), 0.34, 0.1)

# Between matches: a ticking hat and a little arcade tune, then the volleyball finds the corner.
for i in range(16):
    put(drums, 12 + i * 0.25, hat(0.03 if i % 4 == 2 else 0.012), 0.16, 0.4 * (-1) ** i)
for i, n in enumerate(("E5", "B5", "G5", "B5", "E5", "C6", "A5", "F#5") + ("G5", "B5", "E6", "B5", "G5", "D6", "B5", "E5")):
    t = span(0.22)
    put(synth, 12 + i * 0.25, env(np.tanh(3 * np.sin(2 * np.pi * note(n) * t)), 0.002, 0.07), 0.2, 0.35 * (-1) ** i)
for i in range(8):
    put(bass, 12 + i * BEAT, env(np.tanh(1.6 * band(saw(note("E1" if i < 4 else "C2"), 0.3), 30, 620)), 0.003, 0.14), 0.7)
put(fx, 13.5, riser(0.5), 0.4)
put(fx, 14.0, smack(1.2), 1.0, -0.5)
put(fx, 14.0, boom(), 0.7)
put(fx, 14.0, crowd(2.0, 0.08, 0.7), 0.4)
for i, n in enumerate(("E5", "G5", "B5", "E6")):
    t = span(0.5)
    put(fx, 14.0 + i * 0.0833, np.tanh(2 * np.sin(2 * np.pi * note(n) * t)) * np.exp(-t / 0.12), 0.3, -0.4 + i * 0.25)

# On the cuts.
put(fx, 4.0, boom(), 1.0)
put(fx, 4.0, crowd(3.0, 0.12, 1.0), 0.28)
put(fx, 5.0, smack(0.8), 0.5, 0.1)
put(fx, 5.5, smack(1.3), 1.0, -0.2)
put(fx, 5.7, smack(1.6), 0.8, -0.35)
put(fx, 5.8, crowd(2.2, 0.15, 0.7), 0.3)
put(fx, 8.0, smack(0.8), 0.6, 0.3)
put(fx, 10.0, smack(0.6), 0.5, -0.5)  # the score still moves
put(fx, 10.5, riser(0.5), 0.45)
put(fx, 11.0, boom(), 0.9)
put(fx, 11.0, smack(1.3), 1.0, -0.2)
put(fx, 11.4, smack(1.6), 0.8, -0.35)
put(fx, 11.4, crowd(1.2, 0.1, 0.4), 0.3)
for at in (16.0, 20.0, 24.0):
    put(fx, at, boom(), 0.55)
    put(fx, at - 0.5, riser(0.5), 0.3)
for i, at in enumerate((17.0, 17.5, 18.0)):  # each recording lands
    put(fx, at, smack(0.7), 0.65, (i - 1) * 0.4)
put(fx, 21.0, smack(0.9), 0.75, -0.4)
put(fx, 22.5, smack(0.9), 0.75, 0.4)
put(fx, 22.85, env(noise(0.3, 900, 6000), 0.12, 0.08), 0.3, 0.3)  # the watch swipes
for i in range(26):  # typing the request
    put(fx, 24.6 + i / 26, env(noise(0.05, 1800, 6000), 0.0005, 0.006), 0.3, rng.uniform(-0.2, 0.2))
for i, at in enumerate((26.0, 26.5, 27.0)):  # each match lands on the schedule
    t = span(0.5)
    f = note(("E5", "G5", "B5")[i])
    put(fx, at, (np.sin(2 * np.pi * f * t) + 0.4 * np.sin(4 * np.pi * f * t)) * np.exp(-t / 0.12), 0.35, (i - 1) * 0.5)

# 28-30 s: set point. Everything stops but a heartbeat.
for at in (28.0, 29.0):
    put(drums, at, kick(1.6), 0.95)
    put(drums, at + 0.22, kick(1.2), 0.55)
put(fx, 28.0, crowd(1.8, 1.4, 0.4), 0.1)
put(fx, 28.0, env(noise(2.0, 200, 900), 0.3, 3.0), 0.03)
put(fx, 28.6, riser(1.4), 0.65)
put(fx, 29.7, smack(1.5), 1.1)

# 30 s: the point, the gym, Grandma.
put(fx, 30.0, boom(), 1.15)
put(fx, 30.0, crowd(5.0, 0.1, 1.5), 0.62)
put(fx, 30.15, whistle(0.55), 0.22, 0.2)
for at, f in ((31.0, "B5"), (31.75, "E5")):
    t = span(0.4)
    blip = np.sin(2 * np.pi * note(f) * t) * np.exp(-t / 0.07)
    put(fx, at, blip, 0.5)
    put(fx, at + 0.08, np.sin(2 * np.pi * note(f) * 1.335 * t) * np.exp(-t / 0.09), 0.5)
for bar, k in ((15, 2), (16, 1)):
    t0 = bar * 2.0
    root, voicing = progression[k]
    for b in range(4 if bar == 15 else 2):
        put(drums, t0 + beat(b), kick(), 0.95)
        put(drums, t0 + beat(b + 0.5), hat(0.06), 0.28)
        if b % 2:
            put(drums, t0 + beat(b), clap(), 0.7)
    for s in range(8 if bar == 15 else 4):
        put(bass, t0 + s * BEAT / 2, env(np.tanh(1.6 * band(saw(note(root), 0.24), 30, 620)), 0.003, 0.16), 0.8)
    bright = [n[:-1] + str(int(n[-1]) + 1) for n in voicing]
    put(synth, t0, chord(list(voicing) + bright, 2.0 if bar == 15 else 1.0, 1.2, 3600), 1.0)
for i in range(8):
    put(drums, 32.5 + i * 0.0625, snare(0.04), 0.2 + i * 0.05, -0.2)

# 33 s: the name. One hit for the icon, one for each line, and it rings out.
put(fx, 33.0, boom(), 1.0)
put(drums, 33.0, kick(1.5), 0.9)
put(synth, 33.0, chord(["E2", "B2", "E3", "G3", "B3", "E4"], 4.0, 2.2, 3400), 1.25)
put(bass, 33.0, env(band(saw(note("E1"), 4.0), 30, 300), 0.004, 1.3), 0.9)
for at in (33.5, 34.0, 34.5):
    put(drums, at, kick(1.2), 0.8)
    put(drums, at, clap(), 0.6)
for i, n in enumerate(("E5", "G5", "B5", "E6")):
    t = span(1.6)
    put(synth, 34.5 + i * 0.125, np.sin(2 * np.pi * note(n) * t) * np.exp(-t / 0.4), 0.22, (i - 1.5) * 0.3)

# The kick ducks the bass and synths.
duck = np.ones(N)
for at in [2.0 * bar + beat(b) for bar in (2, 3, 4, 5, 8, 9, 10, 11, 12, 13) for b in (0, 0.75, 1.5, 2, 2.75)] + [30 + b / 2 for b in range(6)]:
    i = int(at * SR)
    d = 1 - 0.6 * np.exp(-span(0.3) / 0.09)
    duck[i : i + len(d)] = np.minimum(duck[i : i + len(d)], d[: N - i])
bass *= duck[:, None]
synth *= (0.35 + 0.65 * duck)[:, None]


# The signal drops at 9 s: the band goes behind a wall, keeps time, and comes back at 11.
gone = np.clip(np.minimum((np.arange(N) / SR - 9) / 0.03, (11 - np.arange(N) / SR) / 0.03), 0, 1)[:, None]
for bus in (drums, bass, synth):
    bus += gone * (band(bus, 20, 380) * 0.8 - bus)


def room(x, seconds, gain):
    """A gym: a short, dark, stereo tail."""
    t = span(seconds)
    size = 2 ** int(np.ceil(np.log2(N + len(t))))
    out = np.empty_like(x)
    for c in (0, 1):
        tail = band(rng.standard_normal(len(t)), 250, 4200) * np.exp(-t / (seconds / 5))
        tail /= np.sqrt((tail**2).sum())
        out[:, c] = np.fft.irfft(np.fft.rfft(x[:, c], size) * np.fft.rfft(tail, size), size)[:N]
    return x + out * gain


def tilt(x, points):
    """Gentle EQ through (hertz, decibels) points."""
    f = np.fft.rfftfreq(N, 1 / SR)
    hertz, db = zip(*points)
    gain = 10 ** (np.interp(np.log2(np.maximum(f, 20)), np.log2(hertz), db) / 20)
    return np.fft.irfft(np.fft.rfft(x, axis=0) * gain[:, None], N, axis=0)


# Balanced for phone speakers first: the claps, stabs and gym sounds carry it, not the sub.
drums = tilt(drums, [(20, -12), (45, -6), (110, -5), (250, 1), (900, 6), (3000, 8), (9000, 11)])
bass = tilt(bass, [(20, -14), (45, -5), (90, -2), (250, 4), (700, 7)])
synth = tilt(synth, [(20, -12), (150, 0), (500, 4), (1500, 8), (5000, 11)])
fx = tilt(fx, [(20, -12), (60, -7), (120, -5), (300, 1), (1000, 4), (5000, 5)])
mix = drums * 0.62 + bass * 0.42 + room(synth, 1.2, 0.25) * 0.62 + room(fx, 1.8, 0.5) * 0.62 + room(drums, 1.4, 1.0) * 0.1
mix = np.tanh(band(mix, 34, 17500) * 0.95)
mix *= np.minimum(1, (DURATION - np.arange(N) / SR) / 0.8)[:, None]
mix *= 0.89 / np.abs(mix).max()
with wave.open(sys.argv[1], "wb") as f:
    f.setnchannels(2), f.setsampwidth(2), f.setframerate(SR)
    f.writeframes((mix * 32767).astype("<i2").tobytes())
