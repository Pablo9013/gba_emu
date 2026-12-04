# Rollback study — how to capture the data (v2.1 feasibility, step a/d)

This is the device-gated part of the v2.1 rollback feasibility study
(`docs/link-protocol.md` §12). Rollback netcode would make the **Wi-Fi** link feel
full-speed by predicting the partner's input and only re-simulating when the
prediction was wrong. Whether that's worth building depends on two things we can
only measure on your real phones with your real games:

- **(a)** what the link traffic actually looks like during a trade/battle — how
  many transfers, how bursty, how predictable the words are.
- **(d)** how expensive a snapshot + re-simulation is on the phone's CPU (a
  Cortex-A35-class core is the slow case we care about).

No commercial ROM is committed to this repo, so **you run the capture on your own
games and send me the files.** Nothing here changes the game or your saves — the
trace is read-only logging, and the timing probe snapshots then restores.

## What you need

- Two phones on the same Wi-Fi, each with the current `feature/link-v2` build.
- A game that actually links (e.g. a Pokémon pair). Get them to the in-game link
  room / Cable Club so you can start a trade or battle on cue.
- Start the **Wi-Fi link** from the in-game menu (⚙ → *Link over Wi-Fi ·
  Experimental*) and connect the two phones as usual.

## 1. Record link traces (step a)

Do this on the **host** phone (player 0 — it owns the clock and sees every
transfer). Once the link shows *Connected*:

1. ⚙ menu → **Record link trace** → toggle **on**. A red dot shows it's
   recording and the subtitle counts transfers live.
2. Perform the scenario (see the three below).
3. ⚙ menu → **Record link trace** → toggle **off**. The OS **share sheet** opens
   with the `.csv` — send it to me (email/Drive/whatever's easy).

Record these **three separate traces** (toggle off/on between them so each is its
own file):

- **Idle in the link room** — both players just standing in the Cable Club / link
  room, no trade started. ~20–30 seconds. (Baseline: how much the link chats when
  "nothing" is happening.)
- **A full trade** — start a Pokémon trade and carry it all the way through to the
  confirmation/animation. One complete trade is enough.
- **A link battle** — start a battle and play a few turns (switches + attacks).
  ~30–60 seconds is plenty.

Each row of the CSV is one transfer: `cycle,mode,word0,word1` — the emulated cycle
the host sampled SIO at, the SIO mode, and the two 16-bit words exchanged. The
filename is `<gameId>-<timestamp>.csv`.

> Traces are written under the app's documents dir
> (`<app>/gba/link_traces/`); the share sheet is the intended way to get them off
> the device, but they're also there if you need to grab them over `adb`.

## 2. Run the timing probe (step d)

This measures snapshot/resim cost **on the phone**. It doesn't need a link — but
run it on the **same phone and the same game** so the numbers match the traces,
ideally while in the link room (representative memory/IO state).

1. ⚙ menu → **Rollback timing probe**. It measures for a moment, then shows:
   - snapshot size (bytes / KB) and time (ms),
   - re-simulation cost (ms per frame),
   - estimated cost per mispredict at rollback depth 1–4 frames.
2. Tap **Share** and send me the summary.

Run it **once per phone** (the two phones may have very different CPUs — the slower
one is the gate).

## 3. What I do with it

- Replay the traces through an offline predictor (step b) to see how often a
  "repeat last input" prediction would have been right — i.e. how rarely we'd
  actually pay the rollback cost.
- Combine that hit-rate with the phone's per-mispredict cost (step d) to decide
  **go / no-go** on building rollback for v2.1. No rollback code gets written
  until that overall go.

## Checklist to send me

- [ ] `*-idle.csv` (link room, no trade)
- [ ] `*-trade.csv` (one full trade)
- [ ] `*-battle.csv` (a few battle turns)
- [ ] timing-probe summary from **phone A**
- [ ] timing-probe summary from **phone B**
- [ ] which game + which phones (model/chipset if you know it)
