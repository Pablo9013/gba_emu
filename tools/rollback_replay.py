#!/usr/bin/env python3
"""v2.1 rollback feasibility study, step (b): offline predictor replay.

Reads one or more link-trace CSVs captured on-device (⚙ → "Record link trace",
see docs/rollback-study-howto.md) and reports, per trace, how often a rollback
netcode would have to snapshot+resimulate (i.e. how often a prediction is wrong).

CSV columns (written by the host / player 0 in native/gba_bridge.c):
    cycle,mode,word0,word1
      cycle  - emulated SIO-sample cycle (mTimingCurrentTime: wrapping 32-bit)
      mode   - SIO wire mode (1 = multiplayer, 0 = normal)
      word0  - the HOST's own (local) 16-bit word this transfer
      word1  - the GUEST's (remote) 16-bit word this transfer

Rollback must predict the REMOTE word (word1 from the host's view) before it
arrives; a wrong prediction costs one snapshot + resim. We compare predictors:
  (A) repeat-last : remote[n] = remote[n-1]
  (B) mirror-local: remote[n] = local[n]   (our own word is known at predict time)
  (C) best-of-both: right if either (A) or (B) is right

No commercial ROM or trace data lives in the repo; pass the files you captured:
    python tools/rollback_replay.py trade.csv idle.csv battle.csv
"""
import sys, csv, statistics
from collections import Counter

CLK = 16777216.0      # GBA core clock (Hz)
FRAME = 280896.0      # cycles per frame (~59.73 fps)
WRAP = 1 << 32        # mTimingCurrentTime wraps at 32 bits


def load(path):
    rows = []
    with open(path, newline='') as f:
        for row in csv.DictReader(f):
            rows.append((int(row['cycle']), int(row['mode']),
                         int(row['word0']), int(row['word1'])))
    return rows


def runs(words):
    rs, cur = [], 1
    for i in range(1, len(words)):
        if words[i] == words[i - 1]:
            cur += 1
        else:
            rs.append(cur); cur = 1
    rs.append(cur)
    return rs


def analyze(path, label):
    rows = load(path)
    n = len(rows)
    if n < 2:
        print(f"\n{label}: {n} rows — too short to analyze"); return
    cycles = [r[0] for r in rows]
    modes = [r[1] for r in rows]
    w0 = [r[2] for r in rows]   # host / local
    w1 = [r[3] for r in rows]   # guest / remote

    print(f"\n{'=' * 70}\n{label}\n{'=' * 70}")
    # wrap-aware elapsed time
    wgaps = [((cycles[i] - cycles[i - 1]) % WRAP) for i in range(1, n)]
    span = sum(wgaps)
    secs = span / CLK
    nframes_f = span / FRAME
    print(f"transfers: {n}  |  span ~{secs:.1f}s  ~{nframes_f:.0f} frames  "
          f"({n / secs:.0f}/s, {n / nframes_f:.1f}/frame)")
    print(f"modes: {dict(Counter(modes))}  (1=multiplayer, 0=normal)")
    gs = sorted(wgaps)
    print(f"inter-transfer gap (cycles): min={gs[0]} median={gs[len(gs)//2]} "
          f"p95={gs[int(len(gs)*0.95)]} max={gs[-1]}")
    same = sum(1 for a, b in zip(w0, w1) if a == b)
    print(f"word0==word1 (local==remote): {same}/{n} ({100*same/n:.1f}%)   "
          f"unique remote values: {len(set(w1))}")

    # map each transfer to an emulated frame index
    cum, frame_of = 0, [0]
    for g in wgaps:
        cum += g
        frame_of.append(int(cum // FRAME))
    nframes = frame_of[-1] + 1

    def per_frame(wrong_idx):
        return len({frame_of[i] for i in wrong_idx})

    wrongA = [i for i in range(1, n) if w1[i] != w1[i - 1]]
    wrongB = [i for i in range(n) if w1[i] != w0[i]]
    wrongC = [i for i in range(1, n) if w1[i] != w1[i - 1] and w1[i] != w0[i]]
    print("\n  REMOTE-word predictor (mispredict = one rollback):")
    for name, wrong in (("(A) repeat-last ", wrongA),
                        ("(B) mirror-local", wrongB),
                        ("(C) best-of-both", wrongC)):
        fr = per_frame(wrong)
        print(f"    {name}: {len(wrong):6d}/{n} = {100*len(wrong)/n:6.3f}%  "
              f"per-frame {100*fr/nframes:5.1f}%")

    rs = runs(w1)
    print(f"\n  remote run-lengths: mean={statistics.mean(rs):.1f} "
          f"median={statistics.median(rs)} max={max(rs)}")
    top = Counter(w1).most_common(5)
    print(f"  top remote values: {[(hex(v), c) for v, c in top]}")


if __name__ == '__main__':
    if len(sys.argv) < 2:
        sys.exit("usage: python tools/rollback_replay.py <trace.csv> [more.csv ...]")
    for p in sys.argv[1:]:
        analyze(p, p)
