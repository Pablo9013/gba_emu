# Network link protocol (v2.0 M2)

How two copies of the emulator, in **different processes on different phones**,
keep their GBA cores in sync over a link cable emulated across a network.

This is the design that M2's code implements. M1 linked two cores **in one
process** using mGBA's `GBASIOLockstepCoordinator` (shared memory + a mutex +
sleep/wake). That coordinator cannot span processes — it synchronises on a shared
cycle clock through shared memory — so M2 does **not** use it. Instead the bridge
provides its own `GBASIODriver` (a "net driver") that implements the SIO transfer
handshake over a socket.

Scope: **2 players**, link-**cable** features only (trading, Cable-Club battles).
No Wireless Adapter, no 3–4 players (M1's constraints still hold). M3 adds the
discovery + host/join UI on top of this driver; M2 is the driver + transport + a
desktop test with injected latency/jitter.

---

## 1. Roles

Exactly two peers, fixed for the session:

| Role | SIO role | Link player id | Transport |
|------|----------|----------------|-----------|
| **Host** | parent / clock owner | 0 | `listen()` + `accept()` |
| **Guest** | child / slave | 1 | `connect()` |

The host is the SIO **clock owner** — only it starts transfers, exactly as
player 0 does in mGBA's lockstep (`GBASIOLockstepDriverStart` only runs for
`playerId == 0`; a child that writes the start bit is a no-op). This matches M1,
where game A (player 0) was the parent. Roles are assigned when the connection is
established (the listener is the host) and never change during a session.

Dart decides who hosts/joins (M3's UI) and hands the bridge an already-chosen
**role + host\:port**; the native code opens the socket. The player id each game
reads from SIOCNT therefore agrees with M1.

---

## 2. Transport

- **TCP**, with **`TCP_NODELAY`** (Nagle off — every SIO message is tiny and
  latency-critical; we must not coalesce). TCP gives us the two properties the
  protocol relies on: **reliable, in-order** delivery. That lets transfers carry
  a monotonic sequence number and be matched 1:1 without our own retransmit/ACK
  reliability layer.
- UDP was considered and **rejected** for M2: GBA link transfers are a strict
  request/response exchange where a single dropped or reordered packet desyncs
  the games, so we would have to rebuild TCP's ordering + reliability anyway. The
  per-message latency win of UDP doesn't help the dominant cost (one RTT per
  transfer); TCP_NODELAY removes Nagle, which is the part that mattered.
- The native code owns the socket on a **dedicated network thread**. Dart passes
  `role`, `host`, `port` through a non-blocking FFI call and never touches the
  socket. **The emulation thread never does socket I/O and never blocks on Dart**
  — see §7.

---

## 3. Message framing

Every message is length-free and fixed-layout (all integers **little-endian**),
preceded by a 1-byte type. TCP is a stream, so the reader loops on the known size
of each type.

```
type (u8) | payload…
```

| type | name          | payload | direction |
|------|---------------|---------|-----------|
| 0x01 | HELLO         | protocolVersion(u16), appVersion(u32), playerId(u8), nameLen(u8), name[nameLen] (device+game, UTF-8) | both, first |
| 0x02 | HELLO_OK      | — | both, after a valid HELLO |
| 0x03 | HELLO_REJECT  | reason(u8) | either |
| 0x10 | TRANSFER      | seq(u32), mode(u8), data(u32), frame(u32), cycle(u32) | host → guest |
| 0x11 | TRANSFER_ACK  | seq(u32), data(u32), frame(u32) | guest → host |
| 0x20 | KEEPALIVE     | frame(u32), cycle(u32) | both |
| 0x2F | BYE           | reason(u8) | either |

- `mode` ∈ {MULTI=1, NORMAL8=2, NORMAL32=3} (mirrors `enum GBASIOMode`). It tells
  the receiver how many bytes of `data` are meaningful (2 / 1 / 4) so Multiplayer
  and Normal sessions use the same wire format.
- `data` is the sender's outgoing shift-register value for that transfer
  (`SIOMLT_SEND` for MULTI, `SIODATA8/32` for NORMAL), right-aligned in the u32.
- `frame` is the sender's current video frame counter, piggybacked for the
  drift bound (§5a). KEEPALIVE carries it too so the bound still holds while idle.
- `cycle` is the sender's emulated-cycle stamp (`mTimingCurrentTime`, a free-running
  **wrapping 32-bit** counter — always compared via `(int32_t)(a − b)` deltas, never
  as an absolute magnitude). On a TRANSFER it is the exact cycle the host sampled its
  send register; the guest samples its own register at the mapped cycle (§5). On a
  KEEPALIVE it is a "you may advance to here" grant for idle gaps. (Protocol v2.)

### Protocol version

`protocolVersion` is bumped on any wire-format change; `appVersion` is the app's
build. On connect each side sends `HELLO` and validates the peer's:

- `protocolVersion` must be **equal** → otherwise `HELLO_REJECT(VERSION)`.
- `appVersion`: a mismatch is allowed only if `protocolVersion` matches; the UI
  (M3) still surfaces "your friend has a different app version" as a soft warning.

A session only begins after both sides have exchanged `HELLO` and `HELLO_OK`. The
`name` lets M3 show the partner's device + game name; the bridge stores it and
exposes it to Dart.

---

## 4. Exchanging a transfer

The GBA link is inherently a synchronous exchange: the parent drives a clock and,
within that one transfer, every unit's shift register is swapped. We map one GBA
transfer to one `TRANSFER`/`TRANSFER_ACK` round-trip.

The net driver implements the same `GBASIODriver` hooks the lockstep driver does
(`setMode`, `writeSIOCNT`, `start`, `finishMultiplayer` / `finishNormal8/32`,
`connectedDevices`, `deviceId`, …). `deviceId` returns the fixed role id (0/1) so
each game reads the right player id / parent-vs-child from SIOCNT.

### Multiplayer mode (16-bit, the common case)

Host (parent, player 0) — its game writes the SIOCNT **start** bit:
1. `start()` captures the host's `SIOMLT_SEND`, assigns the next `seq`, and asks
   the network thread to send `TRANSFER{seq, MULTI, send}`. It returns **false**
   so mGBA leaves transfer completion to the driver, and the SIOCNT **busy** bit
   stays set (the game polls it).
2. The host keeps emulating (the game spins on busy). When the network thread
   delivers `TRANSFER_ACK{seq, guestSend}`, it posts the pair to the emulation
   thread, which fills `SIOMULTI0 = hostSend`, `SIOMULTI1 = guestSend`, clears
   busy, and raises the SIO IRQ via `GBASIOMultiplayerFinishTransfer`.

Guest (child, player 1):
1. On `TRANSFER{seq, MULTI, hostSend, cycle}` the network thread posts it to the
   emulation thread, which records `{hostSend, seq}`, sets the busy bit, and
   schedules the SIO completion at the **mapped cycle** `cycle + offset` (§5) —
   it does *not* sample its send register yet.
2. When that scheduled completion fires — at exactly the mapped cycle — the guest
   samples `SIOMLT_SEND` *then*, sends `TRANSFER_ACK{seq, guestSend}`, and finishes:
   `SIOMULTI0 = hostSend`, `SIOMULTI1 = guestSend`, clear busy, raise IRQ.
3. The guest never calls `start()` (a child's start bit is ignored, as in M1).

Sampling at the mapped cycle (rather than whenever the packet arrives) is the
fix for the "communication error" a real Pokémon trade hit: see §5. Both ends
therefore end the transfer holding the **same** `{hostSend, guestSend}` in
`SIOMULTI0/1`. 4-player slots (`SIOMULTI2/3`) stay `0xFFFF` (2 players only).

### Normal mode (8/32-bit, master/slave)

Same round-trip; `data` is `SIODATA8` or the 32-bit `SIODATA32`:
- Host = master (internal clock). `start()` sends `TRANSFER{seq, NORMAL*, send}`,
  returns false; on ACK, writes the guest's word into its `SIODATA` and finishes.
- Guest = slave. On `TRANSFER`, replies with its `SIODATA`, then writes the host's
  word into its own `SIODATA` and finishes.

(Note: unlike M1 — where mGBA's in-process Normal lockstep only delivered data
master→child — the network path carries **both** directions, since each side puts
its own `SIODATA` in its message. That's strictly better than M1's Normal path.)

---

## 5. Cycle-exact lockstep (same-cycle sampling)

The two cores run on independent clocks; we never share a cycle counter. But a GBA
multiplayer transfer latches **every** unit's `SIOMLT_SEND` at one instant, so the
word each unit contributes is "whatever it last wrote by that cycle." Correctness
therefore depends on sampling both ends' send registers at the **same logical
emulated cycle** — not merely on exchanging *some* word per `seq`.

**Why this matters (the bug this replaced).** The first M2 driver had the guest
sample `SIOMLT_SEND` whenever the `TRANSFER` packet happened to arrive, at the
guest's own free-running cycle (±~1 frame from the host). At ~9 transfers/frame a
real game occasionally samples the register a slot early/late — one stale/repeated
word — and the exchange slips by one. A forgiving test never noticed; a real
Pokémon trade (which checks every word is exactly the expected next value) failed
with "Communication error" after ~12 000 transfers. The strict desktop ROM (§9)
reproduces it: red within a handful of transfers.

**The invariant.** For transfer _N_ the host stamps its exact sample cycle
`T_N = mTimingCurrentTime` onto the `TRANSFER`. The guest maps host cycles to its
own by a fixed offset anchored on the first transfer (`offset = guestCycle − T_0`)
and samples its register at exactly `M_N = T_N + offset`. Both ends thus capture
their word at the same logical cycle, every transfer. Mechanism:

- **Host** samples `SIOMLT_SEND` in `start()`, stamps `T_N`, blocks on the ACK.
- **Guest** schedules its SIO completion at mTiming-absolute `M_N` and samples
  `SIOMLT_SEND` *in that completion callback* (`finishMultiplayer`), not when the
  packet arrived — so the register holds exactly the word the ROM meant for _N_.
- **Grants + clamp keep `M_N` reachable, never in the past.** The host advertises
  its current cycle as a *grant* on every `TRANSFER` and `KEEPALIVE`; the guest must
  never run its core past `peerGrant + offset`. It stops the slice exactly at that
  boundary with a no-op timing event (`netGrantEvent`, ≤ one instruction of
  overrun, like mGBA's own lockstep granularity) and, with nothing to service,
  parks on a condvar until the host grants more. Because grants are monotone host
  cycles and `T_N` is always a fresh host cycle beyond the last grant, `M_N` is
  always now-or-future when the guest services it. The guest therefore trails the
  host by a bounded lag (≈ RTT + keep-alive gap) but is cycle-exact, exactly like
  mGBA's in-process coordinator granting cycles to its children.
- Cycles are a **wrapping 32-bit** counter (`mTimingCurrentTime`; mGBA's 64-bit
  `globalCycles` is debugger-only and reads 0 in our build). All comparisons use
  `(int32_t)(a − b)` deltas; every relevant span (inter-transfer, grant boundary)
  is far under 2³¹, so wrap is a non-issue.

**Data-exchange invariant (unchanged):** for every `seq`, both ends apply the
identical `{hostSend, guestSend}` to the identical registers, in `seq` order. TCP
gives in-order, lossless delivery; `seq` matches an ACK to its transfer and asserts
monotonicity (a gap ⇒ protocol error ⇒ disconnect), and guards against a stale ACK
after a mode change / reset (the driver drops any ACK whose `seq` it isn't awaiting).
The strict desktop ROM asserts the *same-cycle* invariant on top of this, over many
thousands of transfers under injected delay + jitter.

### 5a. Frame-drift bound — **removed** (superseded by §5)

An earlier M2 revision added a second, frame-based throttle on top of §5: before
starting a video frame, a core parked while `myFrame − peerFrame > AHEAD_LIMIT`,
to stop the host running arbitrarily far ahead during idle gaps or a CPU/speed
mismatch.

**It was removed** because it compared **absolute** video-frame counters — which
are completely unrelated between two phones that ran independently before linking.
A host that had been on longer (frame ~55 000) read a freshly-joined guest
(frame ~35 000) as *20 000 frames behind*, so it parked itself and the whole link
froze for minutes. (The desktop test never caught it: both cores start at frame 0
together. The `frame-count skew` case now does — it runs the host solo first to
build the skew, then links.)

§5 already does the job correctly and *relatively*: the guest is clamped to the
host's cycle grants through the **offset anchored at the first transfer**, so the
absolute difference is absorbed; the host is paced by blocking on each transfer's
ACK (§4); and during idle the guest follows the host's keep-alive grants within
~`KEEPALIVE_MS`. Neither side can outrun the other. The slowed-peer desktop run
confirms it — with one core at 0.5×, `|frameA − frameB|` stayed **≤ 3** (tighter
than the old bound's ≤ 7). The `frame` field still rides on every message (now
sent **relative to link attach**), reserved for diagnostics / future UI.

---

## 6. Keep-alives & detecting a broken connection

- When no transfer has been sent for **`KEEPALIVE_MS` (50 ms)**, each side sends
  `KEEPALIVE`. It keeps the stream warm, gives the peer a liveness signal when the
  games aren't trading, and — carrying `frame` — doubles as the idle frame-sync the
  drift bound (§5a) needs, so the cadence is frequent rather than just warmth.
- Each side tracks the time of the last **any** message received. If nothing
  arrives for **2 s**, the connection is declared **lost** (covers a yanked Wi-Fi /
  killed peer that never sends a TCP FIN). A failed `send()`/`recv()` (TCP error or
  FIN) declares it lost immediately.
- On loss the network thread sets a `linkError` flag and wakes the emulation
  thread if it is parked waiting for an ACK (so a transfer can never hang forever).
  Dart polls this flag (a new bridge query) and M4 drives the "Connection lost" UI;
  M2 just surfaces it and the desktop test asserts **both** sides report loss
  within 2 s of a killed connection.
- `BYE` is the graceful close (leaving the session); the peer then also reports a
  (clean) disconnect.

---

## 7. Bridge threading

Three threads per emulator, no new blocking on Dart:

1. **Emulation thread** (existing) — runs the core, owns the SIO net driver. On a
   host `start()` it enqueues an outgoing `TRANSFER` and parks on a condition
   variable until the matching ACK (or `linkError`) is signalled. It never touches
   the socket.
2. **Network thread** (new) — owns the socket. Reads messages and posts them to the
   emulation thread (a small lock-protected inbox + the condition variable);
   drains an outbox the emulation thread fills (`TRANSFER`/`TRANSFER_ACK`/
   `KEEPALIVE`). All `send()`/`recv()` live here.
3. **Dart/UI isolate** (existing) — calls `gba_link_net_create(role, host, port)`
   (non-blocking: it just starts the network thread + connect/listen) and polls
   status (`players`, `linkError`, partner name) with cheap atomic reads, exactly
   like M1's link queries.

The emulation thread parking on the ACK is the "temporary slowdown during a
transfer" the perf goals allow; between transfers it runs at full speed with no
network interaction.

New bridge C API (sketch, finalised in code):

```c
typedef struct GbaNetLink GbaNetLink;
GbaNetLink* gba_link_net_create(GbaEmu* emu, int is_host,
                                const char* host, int port);   // non-blocking
void gba_link_net_destroy(GbaNetLink* link);                   // sends BYE, joins
int  gba_link_net_state(GbaNetLink* link);   // connecting/ready/rejected/lost
int  gba_link_net_rtt_ms(GbaNetLink* link);  // smoothed round-trip for the overlay
const char* gba_link_net_partner(GbaNetLink* link); // device+game name, or ""
```

---

## 8. Measurement & performance

One synchronous round-trip per transfer means effective speed during a
transferring phase is bounded by how often the game transfers:

```
fps ≈ min(59.7, 1000 / (16.7 + transfers_per_frame × RTT_ms))
```

(16.7 ms = one 59.7 Hz frame; each transfer adds ~one RTT of stall, amortised
over the frame.) So the whole question is **transfers_per_frame (tpf)** for real
games, which we measure rather than guess.

### 8a. The instrument

The M1 local-link path counts completed SIO transfers by mode (it wraps the
lockstep driver's `finish*` pointers — no mGBA edit) and logs transfers-per-frame
roughly once a second under logcat tag **`gba.link`**. To read real rates:

```
adb logcat -s gba.link
```

then start a local link session and watch the number while **idle in a link
room**, **during a trade**, and **during a link battle**.

**Mechanism check:** the synthetic Multiplayer test ROM (which just spins on the
busy bit) logs **≈ 0.37 transfers/frame** — a sanity check that the counter works,
*not* a real-game rate. Real games are measured on-device (below).

### 8b. Projected fps by transfer rate (fps = min(59.7, 1000/(16.7 + tpf·RTT)))

| tpf | 2 ms | 5 ms | 10 ms | 20 ms |
|-----|------|------|-------|-------|
| 0.5 | 56.5 | 52.1 | 46.1 | 37.5 |
| 1.0 | 53.5 | 46.1 | 37.5 | 27.2 |
| 2.0 | 48.3 | 37.5 | 27.2 | 17.6 |
| 3.0 | 44.1 | 31.5 | 21.4 | 13.0 |
| **9.0** (measured) | **28.8** | **16.2** | **9.4** | **5.1** |

**Measured real-game rates (Pokémon FireRed × LeafGreen, Cable Club → Trade
Center, on-device A35, 2026-11-29):**

| scenario              | tpf (measured) | mode  |
|-----------------------|----------------|-------|
| handshake / standby   | **9.00**       | multi |
| idle in trade room    | **9.00**       | multi |
| during a trade        | **9.00**       | multi |
| during a battle       | not measured (expected ~9; same cadence) | multi |

The rate was a **constant 9.00 tpf** across every connected phase — handshake,
idle, and the completed trade were indistinguishable. Verified from the raw
cumulative counts: core 0 went `245 695 → 261 355` multi transfers over 29.15 s =
537 transfers/s ÷ 59.7 fps = **9.0 tpf**. `normal`-mode transfers were flat
(boot-time noise only); a connected Cable-Club session is **100% Multiplayer
mode**. The synthetic test ROM's 0.37 tpf was nowhere near representative.

**Measured on-device RTT (2026-11-30, §11 Link-test screen, A35 host, Wi-Fi
low-latency lock held):**

| path | median | p95 | max | round-trips | fps @ 9 tpf (median) |
|------|--------|-----|-----|-------------|----------------------|
| both phones on the same Wi-Fi **router** | **5 ms** | 9 ms | 62 ms | 22.6k | **16.2** (~27% speed) |
| one phone as a **hotspot** for the other | **4 ms** | 8 ms | 101 ms | 3.9k | **19.0** (~32% speed) |

So real Wi-Fi link play with the synchronous driver runs the whole game at ~16–19 fps
(~27–32% speed), p95 ~10 fps, with 60–100 ms jitter spikes — the basis for the §8c
rollback decision. The hotspot path is marginally lower median/p95 but a worse
jitter tail; neither is close to playable, confirming latency-hiding is required.

**Decision rule (from the plan):** if the link room measures **≤ ~1 tpf**, the
synchronous design holds ~46 fps at 5 ms — acceptable, implement as designed. If a
common phase measures **≥ 2 tpf** and drops below ~45 fps at the target RTT, the
plain per-transfer stall is **not** acceptable as "temporary" and we take an
option from §8c first.

**Outcome: 9 tpf — far above the 2 tpf threshold.** A naïve one-round-trip-per-
transfer driver would deliver ~29 fps even on a 2 ms LAN and ~16 fps at 5 ms —
unplayable on real Wi-Fi (typ. 2–10 ms, with jitter). Pokémon holds the link open
and polls it continuously, so the "slowdown only *while* transferring" assumption
does **not** save us: the game is effectively always transferring. The synchronous
design therefore needs a latency-hiding measure (§8c) before it is shippable on a
network; this is a gating input to the driver, exactly as the plan required.

### 8c. Latency-hiding options (deferred — decided with real RTT numbers)

**Locked direction:** ship the **synchronous** driver first — one round-trip per
transfer, fully correct at any RTT, slow only in proportion to RTT·tpf. At 9 tpf
that is unplayable above ~1–2 ms RTT, so a latency-hiding measure *will* be needed
for real Wi-Fi. We implement **neither** option below yet: first get real RTT
distributions from the on-device Link-test screen (§11), then pick with evidence.

**Transport-level latency cuts (do regardless — zero correctness risk):**
- **`TCP_NODELAY`** (§2): Nagle off; every SIO message ships immediately.
- **Wi-Fi low-latency lock:** hold a `WifiManager.WifiLock` in
  `WIFI_MODE_FULL_LOW_LATENCY` (API 29+, falling back to `WIFI_MODE_FULL_HIGH_PERF`)
  for the duration of a link session, released on teardown. Keeps the radio out of
  power-save, which otherwise adds 10–200 ms bursts to Wi-Fi RTT. Pure RTT
  reduction; it changes *when* bytes arrive, never *what* a transfer resolves to.

**Option A — generic partner-send push-ahead (with the drift bound).** The guest
continuously streams its current `SIOMLT_SEND` (versioned) to the host; the host
completes a transfer with the latest value it already holds instead of stalling for
a fresh ACK. Near full speed.
*Correctness:* safe **only** when the partner's send value is *settled before* the
transfer it is used for (the common "write SEND, then wait to be clocked" pattern).
If a game computes its send value *in reaction to* the very transfer being clocked,
the host used a stale value → the two sides apply different data → **desync**. The
version number lets both sides *detect* a mismatch and the frame-drift bound (§5a)
keeps the stale window to ≤ AHEAD_LIMIT frames — but **without rollback a detected
mismatch can only be reported, not repaired** (the only safe reaction is to
disconnect). So push-ahead is a heuristic: correct for stable-value protocols,
unsafe in general. It stays an explicit **per-game opt-in**, never the default.

**Option B — GGPO-style rollback.** Predict the partner's next word (repeat-last),
run the local core forward without stalling, snapshot every frame, and when the
real word arrives and differs from the prediction, roll back to the snapshot and
re-simulate the intervening frames with the correct value. Full speed with **no
correctness loss** — mispredictions are repaired, not tolerated.
*Feasibility here:* mGBA is deterministic; a GBA snapshot is small and fast.
Measured compute is **~4.8 ms/frame on the A35**, leaving ~11.9 ms of the 16.7 ms
budget — room to resimulate ~2 rollback frames within budget, which covers
single-digit-ms RTT. Needs: a fast in-memory snapshot ring (not the file
save-state path), and the SIO transfer expressed as a per-frame input so it can be
replayed. It *wraps* the synchronous driver's resolved data with speculative
execution — it never changes what a transfer resolves to, only when the local core
runs relative to the network — so it keeps the "no silent desync" guarantee. Most
code of the three, but the only full-speed option that stays correctness-first.

**Not an option — batching/coalescing.** GBA link is strictly serial: the game
reads `SIOMULTI` and *then* decides the next `SIOMLT_SEND`, so transfer N+1 depends
on N's result and cannot be sent early.

**Decision procedure:** implement neither until §11's Link-test screen reports
median / p95 / max RTT. If p95 keeps the synchronous driver ≥ ~45 fps (≈ sub-0.5 ms
— unlikely on Wi-Fi), ship synchronous alone. Otherwise prefer **rollback**
(Option B — no correctness compromise) if the resimulation budget holds at the
measured p95 RTT; fall back to **push-ahead** (Option A) only as a per-game opt-in.

**Measured (2026-11-30, two phones on Wi-Fi, A35 host, Wi-Fi low-latency lock
held, 22.6k round-trips):** median RTT **5 ms**, p95 **9 ms**, max **62 ms**.
At 9 tpf that projects to **~16 fps** (median) / ~10 fps (p95) — well under the
~30 fps line, with 62 ms jitter spikes on top. **Conclusion: the synchronous
driver alone is not fast enough for real Wi-Fi link play; a latency-hiding measure
is required.** No realistic Wi-Fi RTT rescues it (even a 2 ms median is ~29 fps at
9 tpf). Direction: **rollback** (Option B) — full speed, absorbs the jitter, and
keeps the no-silent-desync guarantee; push-ahead stays a per-game fallback.

### 8d. Targets to report (desktop delay/jitter test)

- **≤ 10 ms RTT:** full speed (59.7 fps) during normal play (between transfers
  there is zero network interaction).
- **Up to 50 ms RTT:** transfers still complete correctly; a temporary slowdown
  while transferring is accepted — desync is not.
- Report the test ROM's fps at **0 / 5 / 10 / 20 / 50 ms RTT**, plus the projected
  fps for the measured real-game tpf from §8b.

---

## 9. Desktop test (what M2 must prove) — **PASSING**

Implemented as `native/test/net_link_test.c`: two bridge cores (host + guest) in
one process, each with the real net driver, connected over **localhost** through a
latency **proxy** that injects configurable one-way **delay + jitter**.

- Multiplayer link ROM across **0 / 4 / 10 / 20 / 50 ms RTT**: both screens go green
  (data exchanged both ways) and stay green with **zero desync** over a sustained
  run; fps printed per RTT (full speed to ~10 ms, then RTT-paced as projected).
- **Strict cycle-exactness oracle (§5):** a counter-verify ROM (`--link-strict`)
  where each side sends an incrementing counter and checks every received word is
  exactly the partner's previous + 1 — latching red on a single slipped / stale /
  repeated word, the same check a real Pokémon trade makes. Run at **0 / 10 / 20 /
  50 ms RTT with jitter** it stays green; an opt-in unthrottled soak
  (`GBA_STRICT_SOAK`) holds phase over **160k+ transfers** (and a long run past 1M).
  This is the regression guard for same-cycle sampling: on the old free-running
  guest it reddens within a handful of transfers; on the cycle-exact driver it does
  not. fps is unchanged by the fix (still one round-trip per transfer — 60 fps to
  ~10 ms RTT, ~34 fps at 50 ms in-process; real Wi-Fi is RTT-bound to ~16 fps, §8c).
- **Drift bound (§5a):** guest forced to 0.5×; `|frameA − frameB|` stayed **≤ 7**
  and the slowed core kept progressing (no timeout).
- **Disconnect (§6):** connection severed mid-session → **both** sides reported loss
  in **~10 ms** (well within 2 s) and neither core hung.
- **ASan clean** (no leaks / corruption) and **TSan clean** (no data races) over the
  whole suite including the strict oracle; stable across repeated full runs.

Four real bugs the test caught and fixed, for the record: the host's sticky SIOCNT
**Slave bit** (sio.c re-ORs bits 2–7, so the clock owner must clear it on connect,
like mGBA's lockstep); a **blocking wake-pipe** that froze the net thread on the
first queued transfer (set `O_NONBLOCK`); the §5a **servicing-vs-throttle deadlock**
above; and the **same-cycle sampling slip** (§5) — the guest sampling its send
register at packet-arrival time instead of the host's mapped cycle, which only the
strict oracle exposed and which the cycle-exact lockstep fixed.

> Normal-8/32 mode shares the same round-trip and driver hooks; a Normal-mode ROM
> case is a straightforward add on top of this harness (left for when a Normal-mode
> game is on the test matrix — Multiplayer is what every real link game uses).

---

## 10. Out of scope for M2 (deferred)

- Discovery + host/join UI, 4-digit code, mDNS/NSD → **M3**. The net-play session
  screen shows a live **link-speed** readout derived from the current RTT
  (`fps/59.7` as a %, e.g. "Link speed: ~50%") so players understand the Wi-Fi
  slowdown rather than thinking the emulator is broken.
- Pause propagation, reconnect-within-30 s, restore-from-backup UI, cheats-desync
  warning → **M4**.
- Internet play via a relay, >2 players → out of scope for all of v2.0.
- Latency-hiding (push-ahead / rollback) → **v2.1** (§12), not within v2.0. §11
  measured ~16 fps on Wi-Fi, so it *is* needed for comfortable play — but all of
  v2.0 (M2–M4) ships the synchronous driver (correct, slower, with the link-speed
  indicator above); full-speed rollback is a v2.1 feasibility study then build.

---

## 11. On-device Link-test screen (RTT measurement) — **IMPLEMENTED**

`lib/ui/link_test_screen.dart`, reached from **Settings › Link test** (debug, not
user-facing). Connects two phones with the **real** net driver + transport and
reports live network quality — the tool that drives the §8c decision.

- Connects host/guest exactly like a real session (same transport, `TCP_NODELAY`,
  Wi-Fi low-latency lock) over an idle generated ROM, then runs a **synthetic ping
  load**: the host streams a round-trip, the guest echoes it, **one in flight** —
  the same serial pattern the synchronous link produces (9 of these per frame in a
  real game), so the measured RTT is exactly the per-transfer stall the game sees.
- Reports **median / p95 / max RTT** and the **resulting fps @ 9 tpf**
  (`1000/(16.7 + 9·RTT)`).

**Results (2026-11-30, A35 host):**

| path | median | p95 | max | fps @ 9 tpf |
|------|--------|-----|-----|-------------|
| **(a)** both phones on the same Wi-Fi **router** | **5 ms** | 9 ms | 62 ms | **16.2** |
| **(b)** one phone as a **hotspot** for the other | **4 ms** | 8 ms | 101 ms | **19.0** |

Both paths land at ~16–19 fps — the synchronous driver ships correct-but-slow, and
full-speed rollback is deferred to **v2.1** (§12). (A startup race that stalled the
ping loop at zero round-trips on path (b) was fixed: the host now re-sends a ping
unanswered for >300 ms, so a lost first ping restarts the one-in-flight loop.)

---

## 12. v2.1 — full-speed rollback netcode (feasibility study first)

§11 measured the synchronous driver at ~16 fps for real Wi-Fi link play. v2.0 ships
that (correct, slower, with the §10 link-speed indicator); **v2.1** restores full
speed with GGPO-style rollback (§8c Option B): predict the partner's next word, run
the local core at full speed, snapshot every frame, and roll back + resimulate when
a prediction was wrong — no correctness loss, since mispredictions are repaired,
never silently applied.

Rollback is large and risky, so v2.1 opens with a **time-boxed feasibility study**
— **no production code until it returns a go.** Each part records its results here.

**(a) Record real transfer traces.** Using the M1 local link (two cores in one
process, cycle-accurate — ground truth), log every transfer: emulated cycle + both
16-bit words. Capture three sessions: idle in the link room, a full trade, a link
battle.

**(b) Replay against candidate predictors (offline) — DONE (idle + trade + battle)
✅ (2026-12-04).** Device traces from a real Pokémon FireRed session (host /
player 0; `cycle,mode,word0,word1` = emulated cycle, SIO mode, host word, guest
word). Replayed offline (`tools/rollback_replay.py`). All transfers were mode 1
(multiplayer), ~8–9 transfers/frame, ~490–540/s. Predictors on the REMOTE word:
*repeat-last* (= remote[n-1]), *mirror-local* (= our own word this transfer, known
at predict time), *best-of-both* (oracle: right if either would be — an achievable
**lower bound** for an adaptive predictor, not a free win).

| scenario | transfers | `w0==w1` | repeat-last /frame | **mirror-local /frame** | best-of /frame |
|---|---|---|---|---|---|
| idle (link room) | 3,591 | 100 % | 100 % | **0 %** | 0 % |
| full trade | 66,201 | 98.6 % | 44.8 % | **3.7 %** | 3.1 % |
| link battle | 53,862 | 92.3 % | 25.3 % | **17.8 %** | 14.0 % |

- The two games run a near-symmetric protocol, so the remote word usually equals
  our own (`w0==w1`) — that's what mirror-local exploits. Idle is a fixed 4-value
  cycle `0x0000→0x961E→0xCAFE→0x0011`; both trade and battle are ~84–92 % `0x0000`.
- **Battle is the stress case** (reactive inputs ⇒ symmetry drops to 92.3 %): the
  realistic single-predictor cost is **~17.8 % of frames needing a rollback**
  (repeat-last would be worse at 25.3 %; an adaptive predictor could approach the
  14 % oracle).

**Implication:** worst realistic case (battle) is ~18 % of frames rolled back. At
the desktop cost reference below (~1 ms snapshot + ~1.1 ms/resim ⇒ ~2 ms per
depth-1 rollback) that's ~0.36 ms average overhead per 16.7 ms frame (~2 %); the
trade is ~0.08 ms (~0.5 %). **Verdict: GO on the predictor prerequisite** — the
mirror-local predictor keeps rollback rare even in battle. The remaining unknown was
whether a snapshot+resim is still ~2 ms on the **A35** (step d) — now measured at
**2.04 ms**, so the gate is cleared.

**(c) Prove determinism — DONE ✅ (2026-12-03).** `native/test/determinism_test.c`
(mGBA core API directly, for frame-exact control) snapshots the full state, runs
*k* frames, restores the snapshot, re-runs the **same** *k* frames, and compares
the resulting state byte-for-byte — exactly what rollback does. Result:
**40/40 checkpoints bit-identical** at depths 1 / 2 / 4 frames, on both the plain
test ROM **and** the SOUNDBIAS (audio-active) ROM, ASan-clean. So the core is
deterministic and the save-state is rollback-complete. One gotcha recorded in the
test: `SAVESTATE_METADATA` embeds a creation timestamp + screenshot, so it must be
excluded from the comparison (compare machine state + save data + RTC, not
metadata). **Verdict: GO on the determinism prerequisite.**

**(d) Measure rollback cost — DONE ✅ (2026-12-04).** Ran the in-app **Rollback
timing probe** (⚙ menu → `GBA_CMD_ROLLBACK_PROBE`: snapshots, times 30 snaps + 16
`runFrame`s, then load-state restores — non-destructive) on the real gate device, a
**Samsung Galaxy A35 (SM-A356E, Cortex-A55 "a35x")**, in the FireRed link room:

| | desktop ref | **A35 (gate)** |
|---|---|---|
| snapshot size | ~388 KB | **516 KB** (128 KB flash save + state) |
| snapshot time | ~1.0 ms | **0.21 ms** |
| resim / frame | ~1.1 ms | **1.83 ms** |
| cost / mispredict @ depth 1 | ~2 ms | **2.04 ms** |
| @ depth 2 / 3 / 4 | — | **3.86 / 5.69 / 7.51 ms** |

The A35 runs a GBA frame in **1.83 ms** (≈9× real-time headroom in a 16.7 ms
budget), and its snapshot is actually *faster* than the desktop VFile path. Even the
deepest rollback we'd see (depth ≈4 at the §11 p-max 62 ms RTT) costs 7.51 ms — so a
frame that both runs *and* rolls back worst-case is 1.83 + 7.51 ≈ **9.3 ms, under
budget**. A depth-4 snapshot ring is ~2 MB. (Probe run with the Wi-Fi link
**disconnected first** — otherwise the 16 timed `runFrame`s block on lockstep SIO
and measure network latency, not CPU; the link room still gives representative
memory/IO state.)

**(a) / (b) done on device + real game.** Trace capture came from a real FireRed
trade/battle (no commercial ROM committed); see (a)/(b) above.

**Deliverable — overall verdict: GO ✅ (2026-12-04).** All four parts pass:
- **(a)** real idle/trade/battle traces captured;
- **(b)** mirror-local predictor → rollback on only ~3.7 % (trade) / ~17.8 %
  (battle) of frames;
- **(c)** snapshot+resim is bit-identical (deterministic, rollback-complete);
- **(d)** A35 depth-1 rollback = 2.04 ms, and even depth-4 battle frames stay under
  the 16.7 ms budget.

Combined worst case (battle, every mispredict at depth 4): 0.178 × 7.51 ≈ **1.3 ms
average overhead/frame (~8 %)**; typical (trade, depth 1): ~0.08 ms. Rollback is
feasible on the gate device with comfortable margin. **v2.1 implementation may now
begin**: in-memory snapshot ring, mirror-local predictor (+ adaptive fallback),
resimulation, SIO-transfer-as-per-frame-input, desktop test — built behind the
existing cadence (milestones, tag, stop/report). The milestone plan is §13.

## 13. v2.1 — rollback implementation plan (approved GO, 2026-12-04)

The §12 study returned an overall **GO**. This is the approved build plan. Same
cadence as v2.0: do milestones **in order**; after each → analyze clean, tests
pass, release build succeeds, commit, tag `v2.1.0-m<N>`, **STOP** with a short
report + on-device checklist, wait for "continue". Every milestone has a
**go/no-go gate**; a failed gate means stop and redesign, not push forward.

### 13.0 A correction to the study headline: value-only vs value+timing

The §12(b) rates — **3.7 % (trade) / 17.8 % (battle)** of frames needing a
rollback — are **VALUE mispredictions only**. That metric assigned each *actual*
transfer to its *actual* frame and asked only whether the remote **word** changed;
it assumed transfer **timing** was predicted perfectly. Timing is a separate,
harder prediction, and the guest genuinely needs it because the host owns the
transfer clock. Trace timing analysis shows:

- inter-transfer gaps are **bimodal**: ~19,222 cy (active transfer slot, ~1.15 ms)
  or ~127,000 cy (idle slot, ~7.6 ms), almost nothing between;
- the stream **switches regime on ~22 % of transfers** (trade and battle alike);
- a naive fixed-cadence timing predictor mispredicts the next gap ~11 % of the
  time and leaves **~91–99 % of frames with a >¼-frame timing surprise**.

So the real **combined (value OR timing)** rollback rate is higher than
3.7 %/17.8 %, and **M0 measures it before any engine code**. The lever that makes
timing tractable: the host already stamps every transfer with its emulated cycle
(§5 cycle-exact lockstep), so the guest has **ground-truth host timing** to predict
against and correct to. The rollback **input unit is therefore `(cycle, word)` per
transfer**, not a per-frame input.

### 13.1 Where each required property is handled

1. **Transfer timing prediction (not just values).** Measured in M0 (combined
   value+timing rate + depth distribution); designed into the `(cycle, word)` input
   unit and the timing predictor in M0/M1; the guest predicts the host's transfer
   cycles and confirms against the host's §5 stamps.
2. **Silent resimulation.** M1: resim frames discard audio samples and skip the
   framebuffer present; **audio is emitted only on confirmed frames** — never
   speculative ones — so a mispredict can never double audio or crackle.
3. **Automatic fallback.** M2: a sliding-window monitor of mispredict rate + depth;
   above threshold the live session switches to the **synchronous driver** at a
   point both sides agree on (no desync at the switch), and back when it recovers;
   the mode is shown in the speed chip.
4. **Tests.** M1 desktop: strict counter link ROM, **millions of transfers, state
   hashes compared between both sides every N frames, zero desyncs**. M2: a
   **delay/jitter harness** over the desktop transport (5 / 9 / 62 ms + jitter).
   M3 device: a **trade and a battle between the two phones at full speed**.
5. **"Experimental" label stays** on Wi-Fi link through M1–M3; only M4 may drop it,
   and only after M3 passes on device.

### 13.2 Design decisions (locked)

- **Audio = confirmed-only.** Zero double-audio / crackle, at the cost of ~16–67 ms
  (one prediction horizon) of added audio latency. Accepted.
- **M0 gate fail = hard stop + redesign.** If the combined value+timing rollback
  rate is too high to fit the A35 budget (2.04 ms @depth 1 … 7.51 ms @depth 4 in a
  16.7 ms frame) with margin, stop and redesign the predictor / rollback
  granularity and report — **no engine code on a shaky foundation.**

### 13.3 Milestones

- **M0 — design + measure combined value+timing rollback (offline, no gameplay
  code).** Extend `tools/rollback_replay.py` with a timing predictor; report the
  **combined per-frame rollback rate and depth distribution** for idle / trade /
  battle. Write this section's architecture (coupled two-cores, `(cycle, word)`
  input, guest predicts host value + cycle, snapshot ring, resim loop).
  **Hard gate:** combined rate × A35 cost fits the budget with margin, else stop
  and redesign (13.2).
- **M1 — core rollback engine (desktop-only, offline transport).** In-memory
  snapshot ring (`SAVESTATE_SAVEDATA|SAVESTATE_RTC`, exclude `METADATA` — the §12(c)
  gotcha); SIO-transfer-as-input; mirror-local value + timing predictor; resim loop
  (restore → replay confirmed + corrected → fast-forward). Silent resim (property
  2). **Gate:** strict-ROM desktop test — millions of transfers, both-side state
  hashes every N frames, **zero desyncs**; resim audio/video path verified silent.
- **M2 — network integration + adaptive fallback (property 3).** Wire rollback into
  the net driver; delay/jitter harness (property 4); auto fallback to the sync
  driver and back, shown in the speed chip. **Gate:** clean bi-directional
  switching under the harness, zero desyncs through a switch.
- **M3 — on-device (properties 2-verify, 4-device, 5).** Verify no double-audio /
  crackle on real rollbacks; a full **trade AND battle** between the two phones at
  full speed, zero desync/freeze. Experimental label stays. **Gate:** both
  scenarios pass on device.
- **M4 — de-experimental + release.** Only if M3 passes both scenarios: drop the
  Experimental label, update README, tag `v2.1.0`. Otherwise it stays Experimental
  and we document the residuals.

### 13.4 M0 results — combined value+timing rollback (DONE ✅, 2026-12-04)

`tools/rollback_replay.py --m0` models the per-frame rollback trigger as *value*
(mirror-local) **OR** *timing* (repeat-last-frame schedule: transfer count + the
active/idle intra-frame gap signature; a count mismatch = a different number of SIO
events resimulated = divergent state = rollback). Rollback resims whole frames, so
per-frame rate drives cost; depth == the RTT confirmation lag L (an isolated
mispredict resims ~L frames).

**Correction to §13.0's alarm:** at the *frame* granularity, timing is a steady
rhythm, not chaos — almost every frame is **9 transfers** (8–9 tight ~19,222 cy
slots + one ~127,000 cy inter-frame gap ≈ one 280,896 cy frame). The earlier
"~98 % of frames surprised" was an artifact of comparing every gap to one global
cadence; the long gap is regular and once-per-frame. So timing adds only a little
over value-only:

| scenario | value-only | timing-only | **combined** | A35 @ depth 1 (5–9 ms RTT) | A35 @ depth 4 (62 ms RTT) |
|---|---|---|---|---|---|
| idle | 0.0 % | 21.6 % | **21.6 %** | +0.44 ms/fr (2.6 %) | +1.62 ms/fr (9.7 %) |
| trade | 3.7 % | 1.4 % | **5.0 %** | +0.10 ms/fr (0.6 %) | +0.38 ms/fr (2.3 %) |
| battle | 17.8 % | 4.9 % | **20.4 %** | +0.42 ms/fr (2.5 %) | +1.53 ms/fr (9.2 %) |

Worst single frame (run + deepest rollback) = 1.83 + 7.51 = **9.34 ms < 16.74 ms
budget** in every scenario/RTT. Rollback bursts (consecutive mispredicted frames)
are mostly short (median 2–3), but battle has a **max 92-frame burst** (~1.5 s) —
sustained full rollback, still real-time per frame, and exactly the window the M2
adaptive fallback is meant to detect and ride out. (Idle's 21.6 % is count flicker
between 8/9/10 transfers while standing still; irrelevant to full-speed play and
still within budget.)

**M0 gate: GO.** Combined value+timing fits the A35 budget with comfortable margin
at all tested RTTs — no predictor redesign needed. Timing prediction is real but
cheap because the rhythm is per-frame-stable, and the host's §5 cycle stamps give
the guest ground truth to confirm against. Cleared to proceed to **M1** on
"continue".

### 13.5 M1 results — core rollback engine, desktop (DONE ✅, 2026-12-04)

**Built:** `native/rollback.c` + `rollback.h` — a standalone rollback engine (uses
the mGBA core API directly, like `determinism_test`, for frame-exact control), and
`native/test/rollback_test.c` (+ a `rollback_test` CMake target under
`GBA_BRIDGE_TESTS`). Desktop-only; the live-net integration is M2.

**Engine design:**
- **Snapshot ring** of per-frame states (`SAVESTATE_SAVEDATA|SAVESTATE_RTC`, no
  METADATA — the §12(c) gotcha).
- A **Multiplayer SIO driver** (player 0 / clock owner) that injects an
  engine-supplied remote word per transfer and records the local word — so a resim
  can replay the frame with corrected words. Modelled on the bridge's net driver but
  synchronous (the word comes from the engine, not a socket).
- A **global, reproducible transfer counter** (saved per frame, reset before a
  resim) so a transfer's identity is stable across rollbacks — robust to transfers
  that span a frame boundary.
- A **confirmed line separate from the speculative line**: a rollback always
  restarts from the committed end-of-(C−1) state, never from a speculative ring slot.
- **Commit = the only audio/video emission point**, fired exactly once per frame in
  order, never on a speculative or resimulated frame (property 2 — confirmed-only
  audio; the gate is unit-tested by commit-order/count).

**Desktop test + gate (strict counter-verify link ROM):**
- *Correctness* — a ground-truth core (perfect prediction) vs a rollback core that
  **mispredicts every transfer** (maximal stress), lag L=4. Over 4,000 frames /
  3,996 rollbacks: **every committed frame is bit-identical to the ground truth
  (0 hash mismatches)**; the self-checking ROM stays GREEN; commits fire once/frame
  in order; depth bounded at exactly L+1 resim/commit; no per-frame cost creep.
- *Soak* — single-pass, realistic 1/16 mispredict, 250,000 frames = **1,102,781
  transfers / 64,615 rollbacks**: the ROM latches its committed state RED forever on
  any desync, and it stayed **GREEN** → **zero desync over 1.1M transfers**.
- *Memory* — ASan + UBSan clean; the engine adds **zero leaks** (the only residual
  is the pre-existing per-core mGBA teardown gap — exactly 3× `determinism_test`'s
  single-core 7,296 B). The UBSan misaligned-read in vendored
  `cart/unlicensed.c` is the known benign warning (see test README).
- *92-frame worst burst* (user request) — reproduced the battle's worst burst (every
  frame rolls back at depth L+1): per-frame cost is **flat** (no creep, bounded
  depth), and the real-game A35 projection is **12.24 ms/frame < 16.74 ms budget**.
  (Raw desktop ms isn't the gate — the strict ROM's per-frame work isn't a real game
  frame; §12(d)'s measured A35 resim/snapshot costs are.)

**Three real bugs found + fixed** (recorded so M2 doesn't repeat them): (1) a
per-frame transfer-index base that miscounted transfers spanning a frame boundary →
replaced with the saved/restored global counter; (2) rolling back from a speculative
ring slot instead of the confirmed line → corrupted ~24% of committed frames; (3)
warming the core up *before* installing the driver let mGBA complete empty transfers
and the link ROM latched a spurious error → the engine now owns the warmup.

**M1 gate: PASS.** Snapshot+resim rollback reconstructs ground truth exactly under
maximal and realistic misprediction, zero desync at scale, memory-clean, silent
resim, worst burst within budget. Cleared to proceed to **M2** (live-net
integration + delay/jitter harness + adaptive fallback) on "continue".

### 13.6 M2 results — two-peer rollback + adaptive fallback, desktop (DONE ✅, 2026-12-04)

**Built:** `native/test/net_rollback_test.c` (+ `net_rollback_test` CMake target) —
two independent cores, each running its own M1 rollback engine as clock owner,
linked through an in-process **delay + jitter transport**. Both peers speculate and
roll back **concurrently**; each sends the words its core produced to the other,
confirms when they arrive, and rolls back on a mispredict. Deterministic +
single-threaded for reproducibility (the real sockets are covered by
`net_link_test`, the synchronous driver's oracle). Also added a fixed-cadence link
ROM (`tools/make_test_rom.py --link-rbfix`, see below) and three small engine
accessors (`rbHeadLocal`, `rbFrameRemote`, `rbRestoreConfirmed`).

**Why a new ROM:** on a GBA link the SIO send word is an *output that depends on
received words*, and the plain `strict` ROM's **transfer count per frame is
input-dependent** (a slip triggers a full-screen repaint that eats cycles → fewer
transfers that frame). Two independently-speculating peers would then disagree on how
many transfers a frame holds and their per-transfer indices would drift. `--link-rbfix`
clocks a **fixed K=4 transfers/frame gated by VCOUNT**, independent of the received
words, so both peers' transfer indices stay aligned through arbitrary mispredictions
— the precondition for index-paired two-peer rollback. Verified: exactly 4.0
transfers/frame, and it passes the full M1 engine suite.

**Desync oracle (two, independent):** (1) each peer's link ROM latches its committed
state RED forever on any slip → a GREEN committed state proves that peer never
desynced; (2) every 256 frames the peers **exchange a hash of their committed
partner-word stream and compare** — a mismatch is a desync. (Full machine-state
hashes can't be compared across two *different* games — each phone runs its own cart
— so the exchanged hash is over the agreed I/O history, which is what a real link can
actually cross-check.)

**Gate (all pass):**
- *RTT sweep* **0 / 5 / 10 / 20 / 50 ms RTT + jitter**, realistic mispredicts: both
  peers roll back concurrently, commits in order, **exchanged hashes match every
  time (0 mismatches)**, both committed states GREEN. Confirm-lag L scales with RTT
  (2 → 4 frames), so higher RTT = deeper rollback, as expected.
- *Worst burst* (mispredict **every** transfer, 4,000 frames at 20 ms RTT): both
  peers roll back every frame, 0 mismatches, GREEN.
- *Automatic fallback* — a good → **bad window** → good schedule: a windowed
  mispredict monitor drives both peers to **fall back to SYNCHRONOUS** during the
  bad window (modelled as the engine predicting truth → no speculation/rollback, the
  synchronous driver's behaviour), then **switch back to ROLLBACK** when it recovers.
  Both switched both ways, **zero desync across either switch**, GREEN after. The
  mode is the value the live speed chip will show.
- *Memory* — ASan + UBSan clean; the harness and engine add **zero leaks** (the
  residual 102,144 B / 756 allocs is exactly 14 cores × the pre-existing per-core
  mGBA teardown — 7 scenarios × 2 cores).
- *Scale* — the full suite at 40,000 frames/scenario = **~1.63M transfers**
  (5 × 319,984 sweep + 31,976 burst), **0 hash mismatches** across all RTTs, GREEN.

**M2 gate: PASS.** Two real
peers, both speculating and rolling back concurrently over a delay/jitter transport
across the full RTT sweep + worst burst, with exchanged-hash desync detection and a
bidirectional automatic fallback — all with zero desync.

### 13.6.1 Pre-M3 hardening (2026-12-04)

Extra stress runs before wiring to the live driver:
- **Variable / input-dependent cadence** (`--link-rbvar`): a link ROM that clocks a
  *bursty, data-driven* number of transfers per frame (K = 1 + ((frame+counter) & 3)
  → 1–4/frame, with idle gaps to vblank) instead of the fixed 4. This breaks the
  fixed-cadence assumption on purpose — now the per-frame transfer count varies and a
  mispredicted speculative frame has a *different* count than its committed version,
  which the engine's rollback must reconcile. Result: the single-core ground-truth
  oracle is still **bit-identical (0 mismatches)**, and the full two-peer suite
  (sweep + burst + fallback) is **0 mismatches, GREEN** — the index pairing survives
  variable cadence because both peers still compute the same committed counts.
- **Local determinism vs a no-speculation replay** — this *is* the M1 gate (ground
  truth = perfect prediction = no speculation), re-confirmed on the variable ROM.
- **Asymmetric latency** — per-direction delays (e.g. 10 ms fwd / 50 ms rev and the
  reverse): confirm-lag sized to the slower direction, hash exchange crosses at
  different times each way; **0 mismatches**.
- **Deferred, honestly:** (a) a true *stall / flow-control* test — the deterministic
  harness confirms at a fixed lag with prefilled deterministic words (it tests
  rollback correctness, not delivery back-pressure), so flow-control belongs with the
  live net driver in M3; (b) a cross-compiled *ARM micro-benchmark* — no arm64
  toolchain/qemu on the dev box, and §12(d) already measured the A35 snapshot/resim
  cost directly; the real on-device burst timing is part of M3.

**Remaining for shipping
(M3):** wire this into the live net driver + Dart, the speed-chip "Rollback / Sync
(fallback)" indicator, and on-device trade+battle between the two phones.

### 13.7 M3 plan — live-driver integration (proposed)

M3 is where rollback meets real sockets and a real game. Unlike M0–M2 it is a large
native refactor **plus** a device-gated final gate, so it splits into a
desktop-verifiable half and an on-device half.

**The hard part:** today's net SIO driver (`gba_bridge.c` `netDrvStart` →
`GbaNetLinkWaitAck`) is *synchronous* — the host emulation thread **blocks** on each
transfer's ACK (§5). Rollback is the opposite: never block; predict the partner word,
run on, snapshot every frame, and reconcile when the real word arrives late. So the
emu-thread control flow is replaced, not tweaked:
- **M3a (native engine wiring, desktop-testable):** drive the core through the M1
  rollback engine on the emulation thread; feed predicted partner words at each
  transfer; deliver real words from the network thread as they arrive; roll back on
  mispredict. Reuse `rollback.c`. Unlike the deterministic harness, the live path has
  real **flow control** (bounded speculation ahead of confirmed) — the stall case
  deferred in §13.6.1 lands here.
- **M3b (protocol, desktop-testable):** extend `link-protocol` with speculative
  input + correction + the periodic I/O-history hash (desync tripwire); keep the
  synchronous driver as the fallback target.
- **M3c (adaptive fallback live):** port the §13.6 windowed-mispredict controller;
  switch the live session between rollback and the synchronous driver at an agreed
  frame, no desync.
- **M3d (desktop proxy test):** run M3a–c through `net_link_test`'s existing TCP
  **delay/jitter proxy** (two cores, real sockets) with the strict + rbvar ROMs —
  the same gate as M2 but over real sockets with flow control. This is the last
  fully-desktop-verifiable checkpoint.
- **M3e (Dart + UI):** the net channel reports the mode; the speed chip shows
  **"Rollback"** vs **"Sync (fallback)"** alongside the live speed %.
- **M3f (device gate — needs the two phones):** a full **trade** and a **battle**
  between the phones at full speed, no desync/freeze, clean audio, speed chip shows
  ~full speed + the right mode; capture the real A35 rollback burst timing.

Risk: M3a is the single largest piece of the whole v2.1 effort (it rewrites the live
emu-thread SIO path). It is desktop-verifiable via M3d before any device time, so the
device-gated work (M3f) only starts once M3d is green. **Experimental** label stays
until M3f passes (M4).

### 13.7.1 M3a–M3d results (2026-12-08)

Built behind `gba_link_net_set_rollback` (OFF by default — the shipped v2.0
synchronous path is untouched and is the fallback target), in small commits each
re-verifying the flag-off baseline:
- **M3a** — flag scaffolding; symmetric word/hash transport in `gba_link_net.c`
  (`RBWORD{gi,word}` streamed by global transfer index, `RBHASH{frame,hash}`); the
  live run path on the emu thread: when the flag is on, `netService` creates the
  rollback engine (its own Multiplayer SIO driver, warmup=0) instead of `netSio`, and
  the emu loop drives `rbStep` via `runRollbackFrame` — predict mirror-local, stream
  local words, confirm with delivered words, roll back on mispredict, present the
  head. Flow control (`rbPendingConfirm` + `RecvHi`) stalls rather than confirm an
  undelivered frame (the live back-pressure the deterministic harness lacked).
  Rollback runs **clock-timed, not audio-driven** (one `rbStep` emulates several
  frames; confirmed-only audio is M3f).
- **M3d gate: PASS** — `net_link_test`'s TCP delay/jitter proxy, two live peers,
  rollback on, fixed-cadence ROM, **0 / 5 / 10 / 20 / 50 ms RTT + jitter**: both
  committed states stay GREEN, exchanged-hash desync count 0, and **~236 committed
  transfers/s at every RTT** (full 60 fps × 4/frame) versus the synchronous driver's
  RTT-bound ~100/s at 50 ms — rollback hides the latency. Full suite 100/100 (v2.0
  sync + rollback), flag-off path unchanged.
- **M3c (adaptive fallback): mechanism in place, WIP.** A SYNC mode (predict = the
  delivered word → no speculation, RTT-bound) + a windowed mispredict controller +
  `gba_link_net_rollback_mode` for the chip. The core rollback path and the M3d gate
  are unaffected, but the forced-bad-window fallback test (`GBA_RB_FALLBACK`) still
  trips a desync under heavy mispredicts — to debug before the fallback counts as
  done.

**Remaining:** finish M3c (fallback desync), then **M3e** (Dart/UI chip:
"Rollback"/"Sync (fallback)") and **M3f** (device-gated: on-device trade + battle,
confirmed-only audio, real A35 burst timing). Device work hasn't started — it needs
the two phones.

### 13.8 M3-A: single-clock-owner rollback (redesign, 2026-12-08)

Why: the M3a shortcut made **both** peers clock transfers (both `rbDrv` deviceId=0)
and paired words by a per-peer **global transfer counter**. That's fine when nobody
mispredicts (M3d is green with mirror-local on the counter ROM), but a real
misprediction can change a game's SIO **cadence** (the variable-cadence ROM proves
it: a slip → repaint → the VCOUNT-gated count shifts), so the two peers' global
indices **diverge** and the pairing breaks → desync. Root-caused in session 2.

Fix — one canonical cadence:
- The **host owns the transfer sequence**. Transfer index `N` is the host's clock
  count; the host stamps each with its emulated cycle `T_N` (§5). Both peers pair
  words by `N` — so even when a value is **re-sent corrected** after a rollback, it
  lands on the same `N` and can never mispair. This is the property both-owner lacked.
- Both peers still **speculate on values** for full speed (predict the partner's word
  for `N`, run on, roll back + **re-send** the corrected word when the real one
  arrives — a word message for an existing `N` overrides; the receiver rolls back to
  `N`). The guest additionally **predicts the host's cadence** (how many transfers a
  frame holds and their cycles — it runs the same ROM, so "same as the last confirmed
  frame" is a strong guess); a timing mispredict rolls back and re-aligns `N` to the
  host's real stamps.
- The **committed line** is the host's confirmed `(T_N, hostWord_N, guestWord_N)`
  sequence — identical on both peers, so the exchanged state-hash matches.

Transport: `RBWORD{N, word}` becomes **host-indexed and idempotent-override**; the
host also sends `T_N` so the guest maps cycles (reuse §5's offset + clamp). The engine
gains a **role** (host = owner/clocks; guest = slave/follows scheduled completions)
and a committed-vs-speculative `N` that never inherits speculative cadence.

**Gate (desktop, through the delay/jitter proxy):** the variable-cadence ROM + a
test-only adversarial predictor that mispredicts randomly at **5 / 20 / 50 %**, at
**0 / 5 / 10 / 20 / 50 ms RTT** → zero desync (state hashes compared), no deadlock,
transfers/s reported per case. **Time-box: two focused sessions**; if A isn't green,
stop and report (decide whether to ship v2.0's synchronous link as-is). Rollback
stays test-only until A **and** B (§13.9) pass.

### 13.9 M3-A result — SHELVED after the time-box (2026-12-09)

The §13.8 time-box (two sessions) elapsed at the **midpoint gate (0 % mispredict)**,
which the redesign failed. **Rollback is shelved; v2.0 ships with the synchronous
link.** What was built and why it stopped:

- Session 2 implemented the canonical index (`gi = frame*RB_MAXK + j`, never
  speculative) plus a finality-gated confirm (confirm frame `C` only once the partner
  frontier shows `C`'s words are final, exchanged via `RBWORD`'s sibling `RBFRONT`).
- It **regressed even the 0 % case**: committed throughput collapsed from M3d's
  ~236/s to ~21/s with a green slip, on **both** the fixed-cadence (`strict`) and
  variable-cadence (`rbvar`) ROMs. Root cause: canonical `(frame, j)` pairing assumes
  both independently-running cores put the **same number of transfers in the same
  frame**. They don't — speculation (mirror word) and commit (truth word) yield
  different per-frame counts, and a resim that reads `truth(frame*64+j) = 0` for a `j`
  the partner never produced makes the link ROM see "peer not ready" and stop
  transferring → the count collapses and cascades.
- The missing piece is §13.8's single-clock-owner **FOLLOW**: the guest doing exactly
  the host's transfers at the host's stamped cycles, so per-frame counts match by
  construction. Only the indexing + finality gate were built, **not** the follow;
  without it, no global-index scheme (canonical *or* contiguous) survives cadence
  divergence. Building the follow (guest SIO driven by host completion events, both
  sides speculating) is a multi-session effort, out of the time-box.

**A future attempt must start from the FOLLOW mechanism, not more index tweaks.** The
contiguous-counter **M3d** code is the best working baseline (green / zero-desync /
~236 transfers/s at 0–50 ms RTT under natural play; only the adversarial high-mispredict
+ variable-cadence torture case is unsolved). The failed single-owner attempt is
preserved on the **`archive/rollback-single-owner-attempt`** branch (one commit on top
of the adversarial repro, d160a27); the full session post-mortem is in
`memory/v2-1-rollback-session2-result.md`.

**Code state of the shelf:**
- The speculative run path compiles in **only** under `GBA_ROLLBACK_ENABLED`
  (CMake `GBA_ENABLE_ROLLBACK`, OFF by default; forced ON only when
  `GBA_BRIDGE_TESTS` is on). Release/production builds omit it entirely, and
  `gba_link_net_set_rollback` is a hard no-op there — it is **impossible to enable
  rollback in a shipping build**, not merely off-by-default at runtime.
- The desktop rollback tests are quarantined behind **`GBA_RB_TESTS=1`** so the
  default `net_link_test` suite is fully green (75/75). To run the shelved rollback
  tests (needs a `GBA_BRIDGE_TESTS` build): `GBA_RB_TESTS=1 net_link_test multi.gba
  workdir plain.gba strict.gba rbvar.gba` — add `GBA_RB_FALLBACK=1` for the adaptive
  fallback cycle (M3c WIP: its exchanged-hash tripwire still fires — expected), or
  `GBA_RB_AGATE=1` for the §13.8 adversarial 5/20/50 % sweep across the RTT range
  (narrow with `GBA_RB_AGATE_PCT` / `GBA_RB_AGATE_OW`).

> **Consolidated findings (docs-only on `feature/link-v2`).** §13.9.1–§13.9.2 and §14
> below record two follow-up spikes whose **code is not on this branch** — it lives only
> on the named `spike/*` branches (kept for the record, never merged). They are
> written here so the "what we tried and why it's NO-GO" conclusions survive on the main
> line regardless of those branches. Nothing in §13.9.1–§14 ships: rollback stays
> compiled out, and the fixed-delay toggle is debug-only and absent from `feature/link-v2`.

### 13.9.1 FOLLOW spike, part 1 — risk localized (decisive test still open), 2026-12-09

A one-session spike (code on branch `spike/rollback-follow`, not on `feature/link-v2`) to
decide whether to attempt the single-clock-owner FOLLOW build. Rather than build the
follower-pacing first, the spike used the existing desktop rollback tests as probes to
*localize* the risk by running the variable-cadence ROM through paths that currently
only use the fixed-cadence one. The result sharply narrows where the problem lives.

**Evidence (strict/rbfix = fixed cadence, rbvar = variable cadence):**

| Test | ROM | Mispredict | Result |
|---|---|---|---|
| `rollback_test` (single-core engine, ground-truth compare) | **rbvar** | **every transfer** (`predict_wrong`) | **PASS** — 2996 rollbacks, **0 hash mismatches**, committed bit-identical to ground truth, resim depth bounded by lag, committed state GREEN |
| `net_rollback_test` (two-peer, independent per-peer index) | rbfix | realistic 1/16 | PASS — all 9 scenarios, 0 desync, GREEN (control) |
| `net_rollback_test` (two-peer, independent per-peer index) | **rbvar** | realistic 1/16 | **FAIL — runaway/hang** once lag ≥ 3 frames (20–50 ms RTT); earlier sweeps pass, then a frame never completes (`timeout`, exit 124) |

**Interpretation.** The rollback engine's speculate → roll back → resimulate machinery
**already reconstructs ground truth on variable cadence under maximal misprediction**
(single-core rbvar passes). That was the deepest unknown and it is resolved favourably.
The *only* thing that breaks is the **two-peer case**: with each peer numbering
transfers by its own running counter, a misprediction-induced cadence change desynchs
the two peers' indices, a peer is then fed the wrong partner word for a transfer, and
its link ROM spins waiting for the value it expected → the frame never completes (the
observed hang). Fixed cadence never triggers this because the per-peer counters stay
aligned for free — which is exactly the assumption `net_rollback_test` documents.

This is precisely what FOLLOW is designed to remove: a **leader-owned transfer index**
(both peers pair by the leader's N) plus the follower **paced to the leader's cadence**
makes the two peers agree on what each transfer is, regardless of speculation. That
**reduces the two-peer problem to the single-core problem — which already passes.**

**This is NOT a GO.** Part 1 only localized the risk; it did not build or test the
follower pacing, which is the decisive question. The finding is favourable but the
spike's actual deliverable — a follower paced to the leader's schedule, speculating on
the leader's timing and re-aligning via rollback — is tested in part 2 below. The
GO/NO-GO is decided there, by evidence, with nothing in between.

### 13.9.2 FOLLOW spike, part 2 — result: **NO-GO**, 2026-12-09

Built a desktop test (`native/test/spike_follow_test.c`, on branch
`spike/rollback-follow`): capture a leader schedule, run a follower **child** core paced
to it (completion scheduled at the leader's cycle, as the v2.0 guest does), first as
ground truth then speculatively with a "same slots as the previous frame" timing
predictor + rollback, comparing committed per-frame state hashes. It **did not pass**,
and failed for two reasons that matter more than the test itself:

1. **A cleanly-playing leader's schedule is NOT variable.** Captured from a leader that
   never mispredicts, rbvar clocks a *steady* `K = 3` transfers/frame (strict: 4–5,
   also steady). The variable cadence that broke the both-owner model is
   **misprediction-induced**, not a property the leader "owns" and streams. So the
   "leader captures a variable schedule, follower replays it" framing is wrong at the
   root — there is no variable schedule to capture from the authoritative (committed)
   side.
2. **A standalone child core driven by a synthetic schedule never reaches GREEN**, even
   in ground truth (no speculation). The real guest reaches phase through the live
   handshake with a real host (exchanging real words, incl. boot); feeding a child a
   synthetic counter schedule does not reproduce that, so the follower never gets in
   phase and every committed hash differs. The pacing primitive is not faithfully
   reproducible in isolation from a real leader.

**Why this is decisive, not just a buggy harness.** Both failures point to the same
thing: the follower and the leader are *coupled* — the follower only reaches a valid
state by exchanging real words with a leader through the handshake, and the only
cadence variability that exists is produced by *each side's own speculation/rollback*
against the other's live words. A faithful test therefore requires **two coupled cores,
each with a live rollback engine, one clocking and one following** — i.e. essentially
the whole feature. The risk the spike set out to isolate (follower predicts leader
timing, re-aligns via rollback) **cannot be isolated from the full two-core build**; the
reduced single-core-schedule-replay harness can neither reproduce variable cadence nor
bring the follower into phase.

**Decision: NO-GO under the time-box.** The decisive test could not be built and passed
in one focused session, because a faithful version of it is not a spike — it is the
feature. Per the standing rule, rollback stays **shelved and compiled out of release**;
v2.0's synchronous link ships as-is. What part 1 established still stands and is worth
keeping for any future attempt: the rollback/resim engine is correct on variable cadence
in isolation (single-core, maximal mispredict, zero desync), so a future effort should
go straight to the **coupled two-core leader/follower build with both engines live** —
not another reduced spike — and budget it as a multi-session feature, stage-gated on the
two-core rbvar case going from the observed hang to zero desync.

Spike code: `native/test/spike_follow_test.c` + its `GBA_BRIDGE_TESTS` target, on branch
`spike/rollback-follow` (kept for the record on that branch; `feature/link-v2` carries
these findings as docs only).

## 14. Fixed-delay link (no speculation) — the practical alternative to rollback

> Code on branch `spike/delay-link` (not merged; `feature/link-v2` carries no delay code).

After rollback was shelved (§13.9, NO-GO), the direction changed to a **fixed-delay**
(input-delay) link: never speculate; deliver the partner's **real** words with a fixed,
symmetric, deterministic delay `D` (in SIO transfers). Each side acts on partner data
that is `D` transfers old. Rationale from the rollback post-mortem: cadence variability
was *misprediction-induced*; with no speculation there is no misprediction, so clean
play has a steady cadence and this failure mode cannot occur. Latency is hidden as long
as the one-way delivery time stays within the `D`-transfer buffer; if data is late
beyond it, that side simply **stalls** (correct, just slower) — never desyncs.

### 14.1 Phase A — does the game tolerate link latency? (local link, no network)

Mechanism (code on branch `spike/delay-link`, not on `feature/link-v2`): the local
link's `finish*` wrapper (which we already own, for transfer counting — no mGBA edit)
records the partner's fresh word into a per-core ring and returns the word from `D`
transfers earlier. Both cores apply the same `D`, so the link stays symmetric and
deterministic. API: `gba_link_set_delay(emu, D)` (C) / `EmuCore.linkSetDelay(D)` (Dart);
`D = 0` is the shipped behaviour. During the first `D` transfers the ring isn't full, so
it returns the fresh word (the delay ramps in) — a real game absorbs this in its link
handshake.

**Desktop results** (`delay_link_test strict.gba rbvar.gba workdir multi.gba`, the real
two-core lockstep link, D = 0 / 9 / 18 / 27 ≈ 0 / 1 / 2 / 3 frames at Pokémon's ~9
transfers/frame):

| ROM | D=0 | D=9 | D=18 | D=27 | What it tells us |
|---|---|---|---|---|---|
| `multi` (liveness: green on *any* received word) | GREEN | GREEN | GREEN | GREEN | The mechanism delivers delayed **real** words, link stays alive, **both cores full speed, zero dropouts** at every delay. |
| `strict` (counter-verify: seeds, then needs every word = prev+1 forever) | GREEN | red | red | red | Control passes. At D>0 it seeds green then **red-latches at the one-time ramp-in discontinuity** — the delay shifts the counter once at transfer D, which a "+1 forever" oracle cannot absorb. Confirms steady-state is clean +1 (it stays green until the ramp), and that the only issue is startup. |
| `rbvar` (variable cadence) | fail | fail | fail | fail | **Not a usable oracle here** — it does not link GREEN even at D=0 in the real lockstep harness (verified against the stock `link_test`); it was only ever exercised by the rollback tests' abstract driver. |

**Reading of Phase A desktop:** the delay mechanism itself is sound — it delivers real
partner words late, keeps the link running at full frame rate with zero dropouts, and
never hangs (the `multi` row). The counter-verify ROMs are a poor oracle for a *delayed*
link because they demand exact +1 continuity from their seed and cannot absorb the
one-time startup shift (a property real games don't share — they handshake). So the
desktop half cannot answer the real question; **that is what the on-phone real-game test
(step 3) decides**, using the same `gba_link_set_delay` mechanism on the two-games-on-one
-phone local link: for each D, idle in the Cable Club, a full trade, and a short link
battle, recording which D complete without a communication error.

**Phase A on-phone results** (2026-12-09, Galaxy A35, real **Pokémon FireRed ↔ LeafGreen**
trade over the local two-games-on-one-phone link, via the `≡` → "Link delay (debug)"
toggle; delay confirmed on-screen; link transfers watched in `adb logcat -s gba.link`):

| D | Result |
|---|---|
| **0** | **Trade COMPLETES.** Sustained 9.00 transfers/frame, thousands of transfers, no error. The local link does a full real Pokémon trade fine at baseline. |
| **9** | **Communication error.** Flipping D 0→9 breaks the trade instantly (a one-time data discontinuity the game detects). |
| **18 / 27** | **Communication error.** A near-constant-D run limped ~5 s at 9/frame, then desynced on its own. |

### 14.2 Phase A verdict — **NO-GO** for fixed delay

**Fixed delay does not work for a real Pokémon trade, and the reason is fundamental,
not a tunable bug.** A GBA Multiplayer trade is a **tightly-coupled synchronous
conversation**: each GBA's next word is its *response* to the partner's word it just
received (`send[N] = f(recv[≤N])`). Input-delay netcode is only correct when a side's
output does **not** depend on the just-received input (independent inputs, e.g. a
fighting game). Feed a coupled protocol the partner's word from `D` transfers ago and
each side responds to the **wrong message** → the two conversations drift → the game's
own consistency check trips "Communication error." The on-phone data matches exactly:
only `D = 0` (no delay) completes; every `D > 0` corrupts within seconds.

This closes the loop on the whole latency investigation. The GBA link is inherently
coupled/synchronous, so there are only two correct options and no cheap third one:

- **Pay the latency** — the shipped **v2.0 synchronous link** (`D = 0`, proven to carry
  a real trade on-device), RTT-bound by nature.
- **Speculate + roll back** — the only way to *hide* the latency, and it was **NO-GO**
  (§13.9): too hard for a coupled, variable-cadence protocol within the time-box.

Fixed delay was the attempted cheap third option; it is **NO-GO** because the protocol
is coupled. Link trades/battles being RTT-bound is therefore a property of the hardware
protocol, not a shortcoming to engineer around.

**What does ship from this spike:** nothing to the delay path — `gba_link_set_delay`
defaults to `D = 0` (shipped behaviour) and is a debug-only toggle. The genuinely useful
confirmation is that the **two-games-on-one-phone local link carries a full real Pokémon
FireRed↔LeafGreen trade at full speed** (`D = 0`) — a solid, validated capability. The
delay mechanism, the `delay_link_test`, and the `≡` debug toggle stay on branch
`spike/delay-link` for the record; `feature/link-v2` carries no delay code (these
findings are docs-only here).

### 14.3 Phase B — network design: **cancelled** (Phase A was NO-GO)

Not written. Phase B was gated on some `D ≥ 9` completing a real trade on-device; none
did (§14.1/§14.2). A delayed network link would carry the same coupled-protocol
corruption as the local test, so there is nothing to design. If link speed is revisited,
the only latency-hiding path is rollback (§13.9), as a dedicated multi-session feature.

## 15. Bluetooth link (v2.0 addition, alongside Wi-Fi)

A second way to link two phones. Since rollback and fixed delay are both NO-GO (§13.9,
§14), Bluetooth uses the **existing synchronous link driver exactly as Wi-Fi does** — so
it is only worth building if Bluetooth's round-trip time is low enough to be playable.
Hence BT0 measures first. Milestones (each: default suite green, release build OK, commit,
tag `v2.0.0-bt<N>`, STOP + on-device checklist): **BT0** measure · **BT1** transport
abstraction (TCP + Bluetooth behind one interface) · **BT2** connect over Bluetooth
(host/join, pairing, permissions) · **BT3** session parity + store/policy docs.

### 15.1 BT0 — measure first (the gate)

The Link-test screen (§11) gains a **Bluetooth (RFCOMM) mode** next to Wi-Fi: pick a
*paired* phone, one hosts and one joins, and it runs the same serial-ping load for ~30 s,
reporting median / p95 / max RTT and the projected link speed at Pokémon's 9 transfers/
frame — `fps ≈ 1000 / (16.7 + 9 × RTT)`, same formula as Wi-Fi. **Measurement only:** it
opens its own RFCOMM channel and never touches the native link or emulator (that is BT1);
no mGBA edits; the bridge stays plain C. Paired-devices-only, so the only runtime
permission is `BLUETOOTH_CONNECT` (Android 12+); discovery/pairing is BT2.

Code: `android/.../BluetoothLinkTest.kt` (RFCOMM + ping/echo on a worker thread),
`lib/emulator/bt_link_test.dart` (channel `gba/bt_linktest`), and the Bluetooth mode in
`lib/ui/link_test_screen.dart`.

**RTT comparison** (fps at 9 tpf; higher is better; ~59.7 = full speed), measured
2026-12-10 between two paired phones:

| Transport | median RTT | p95 | max | projected fps @ median | % of full |
|---|---|---|---|---|---|
| **Wi-Fi** (A35, 5 GHz, same AP) | 5 ms | 9 ms | spikes 62–101 ms | ~16 fps | ~27% |
| **Bluetooth (RFCOMM)** | **30 ms** | **90 ms** | **220 ms** | **~3.5 fps** | **~5.8%** |

Projected at each percentile (Bluetooth): median 30 ms → ~3.5 fps (~5.8%); p95 90 ms →
~1.2 fps (~2.0%); max 220 ms → ~0.5 fps (~0.8%).

**BT0 verdict.** Bluetooth RFCOMM is **~6× worse RTT than Wi-Fi at the median** (30 ms vs
5 ms) and far more jittery (p95 90 ms, spikes to 220 ms). Its **median** just clears the
~5% gate (~5.8%), but the **p95/max are well below it** (2% / 0.8%) — so in practice a trade
would crawl and a battle would be unusable, strictly worse than Wi-Fi in every column.
As a **speed** play, Bluetooth is a **NO-GO**. The only remaining reason to build BT1+ is
**connectivity**: a fallback for two phones that can't share a Wi-Fi network at all
(no common AP, captive-portal/guest-isolation Wi-Fi), accepting trade-only, very-slow
play. That is a product call, not a performance one. **Gate decision: continue BT1+ as a
connectivity fallback** (user's call), with the slowness surfaced clearly in the UI (BT2).

### 15.2 BT1 — transport abstraction (TCP + Bluetooth behind one interface) — DONE, tag `v2.0.0-bt1`

The link protocol (handshake, TRANSFER/ACK, keep-alives, drift bound, liveness/disconnect)
now runs over a `struct NetTransport` (pollfd / recv / send_all / close) instead of a raw
socket, so the transport is swappable and the protocol code is identical for Wi-Fi and
Bluetooth. Built in three verified steps (each kept Wi-Fi byte-identical — `net_link_test`
75/75):

1. **Transport abstraction + TCP** (`native/gba_link_net.c`, `gba_link_net_internal.h`).
   TCP wraps `link->sock` exactly as before; the net thread polls/recvs/sends only through
   the interface. Wi-Fi path byte-identical.
2. **Generic byte-ring transport** — two lock-free SPSC byte rings (one each way) plus
   inbound/outbound wake pipes (`ByteTransport`), bridging the link's net thread to an
   external pump. `GbaNetLinkStartWithTransport` starts a link over a pre-connected
   transport (the net thread skips TCP connect/accept). **Test** (`native/test/
   bt_transport_test.c`): two real links over the byte-ring transport, connected by an
   in-order delay+jitter pump at **20 / 40 / 80 ms RTT + jitter** → handshake reaches
   READY, N transfers round-trip **bit-exact (zero mismatches)**, and a dropped transport
   is detected in **~10 ms (< 2 s)** via recv-EOF (not the 5 s liveness).
3. **Bluetooth implementation** — `gba_link_net_create_bt` builds a link whose byte stream
   is a `ByteTransport` (same SIO driver + protocol as TCP; returns the handle). The
   Android JNI bridge (`native/gba_bt_jni.c`) and Kotlin `BluetoothLinkPump` run two
   dedicated threads — reader (`socket → nativeBtPushIn`) and writer (`nativeBtPopOut →
   socket`) — so the **emulation/net thread only ever touches the lock-free rings, never
   Kotlin or JNI**. A dropped RFCOMM socket marks the transport closed → the link sees EOF.
   JNI symbols are exported and survive release stripping (verified).

What BT1 does **not** do: establish the RFCOMM connection or wire the pump to a live game —
that is **BT2** (host/join UI, pairing, discovery, permissions, handshake). BT1 is the
plumbing, proven on desktop over a simulated Bluetooth-like transport.

### 15.3 BT2 — connecting over Bluetooth (host/join, pairing, the 4-digit code) — DONE, tag `v2.0.0-bt2`

"Link with a friend" now asks **Wi-Fi or Bluetooth** first (Bluetooth labelled *"Usually
slower than Wi-Fi; best for trading"*). The Wi-Fi flow is unchanged; Bluetooth adds a
parallel connect path that ends in the same live link.

- **Host** (`BluetoothLink.kt`): opens an RFCOMM server on the app's link service UUID,
  requests ~2 min of discoverability, generates a random **4-digit session code**, accepts
  one client, and writes the code. **Join**: lists **paired** devices plus **nearby**
  ones (classic discovery via a `BluetoothDevice.ACTION_FOUND` receiver), connects
  (pairing on demand), and reads the code. Both phones show the code; the joiner confirms
  it matches the host's screen before linking — this is the guard against connecting to
  the wrong same-app device. The native HELLO handshake still checks app version, link
  protocol version, and device/game name (same as Wi-Fi).
- **Handoff**: on confirm, Dart creates the native BT link (`GbaCore.linkNetBt` →
  `gba_link_net_create_bt`, BT1) and hands the `ByteTransport` handle back to Kotlin
  (`attach`), which starts `BluetoothLinkPump` on the held socket. From there it is an
  ordinary synchronous link — same status chip (reads "Bluetooth link"), connection-lost
  dialog, and teardown as Wi-Fi. Teardown stops/joins the pump threads **before** the
  native link/transport is freed.
- **Permissions**: requested only when the player picks Bluetooth. 12+:
  `BLUETOOTH_CONNECT` (host/join), `BLUETOOTH_SCAN` (`neverForLocation`, discovery),
  `BLUETOOTH_ADVERTISE` (discoverable). Pre-12: legacy `BLUETOOTH`/`ADMIN` + fine location
  for discovery. "Denied" / "Bluetooth off" are handled with a toast and no-op.

Gates: Wi-Fi link byte-identical (`net_link_test` 75/75), `flutter analyze` clean,
`flutter test` 281, release APK builds.

**On-device confirmed (2026-12-10, two paired phones):** a **full Pokémon trade over
Bluetooth completed end-to-end** — pairing → host 4-digit code → join/confirm → Cable Club
trade. Measured link speed during the trade **4–7%**, matching the BT0 projection (~5.8% at
the median 30 ms RTT, §15.1). So the whole stack works as predicted: RFCOMM → byte-ring
transport (BT1) → synchronous link + SIO driver. As expected, it is **trade-usable but
slow** — the connectivity-fallback role, not a speed win over Wi-Fi. BT3 adds the rest of
the on-device checklist (BT-off mid-session, keep-awake, socket release) + session parity +
the store/policy docs.

### 15.4 BT3 — session parity + store/policy docs — DONE, tag `v2.0.0-bt3`

Everything a Wi-Fi link session has now applies to Bluetooth, via shared code so the two
can't drift:

- **Save backup before the session, cheats warning, "Connection lost" dialog, speed chip,
  Experimental label** — all shared (`_preLinkChecks` / `_beginNetSession` / `_onLinkLost`
  / the status chip). UI copy is now **transport-aware** (`_transportLabel`): the menu
  entry reads "Link with a friend", and the chip / lost dialog say "Bluetooth" or "Wi-Fi"
  to match the active session.
- **Screen kept awake** during any link session (BT3): a `gba/keep_awake` window-flag
  toggle (`FLAG_KEEP_SCREEN_ON`), set on at session start and cleared on teardown/dispose,
  so a slow Bluetooth trade isn't cut off by the display sleeping. Applies to both
  transports.
- **Socket released + discovery stopped** on every exit path: `_stopNetLink` (and
  `dispose`) stop/join the Kotlin pump threads before `gba_link_net_destroy` frees the
  transport; `BluetoothLink.stop()` cancels discovery, closes the server + RFCOMM socket.
  **Bluetooth turned off mid-session** flows through the existing loss handling: the RFCOMM
  read throws → the pump marks the transport closed → the native link sees EOF → goes LOST
  → the poll loop raises the "Connection lost" dialog and tears down.
- **Store/policy docs** updated: `docs/privacy-policy.md` (link play is device-to-device
  only; nearby-devices permission is connect-only, `neverForLocation`, never for location)
  and `docs/play-console.md` (Data Safety nuance for link play; why nearby-devices is
  requested; Location stays "No" thanks to `neverForLocation`).

Gates: Wi-Fi byte-identical (`net_link_test` 75/75), `flutter analyze` clean, `flutter
test` 281, release APK builds. On-device checklist: ✅ full Bluetooth trade (§15.3); ✅ a
Wi-Fi session still works (BT1 regression); remaining to tick on hardware — Bluetooth
turned off mid-session shows a clean "Connection lost", and pairing from scratch.

## 16. Input-layer "Together" netplay (the right layer) — v2.2 spike

The three rollback NO-GOs (§13.9.1/.2/.3) and the fixed-delay NO-GO (§14) were **all at
the serial layer** — trying to carry the GBA link *cable* (SIO words/timing) over the
network. §13.9.3 pinned the wall: you cannot bootstrap a serial link over the network via
speculation, because boot needs a synchronous cycle-exact handshake the network can't
provide cheaply.

**"Together" netplay moves to the input layer** — the approach real emulator netplay uses
(RetroArch, Dolphin; prior art: ROCKNIX/armGBA "Together", MatyMeatBoy/GBANoCable,
cartouche). The reframe:

- **Each peer runs BOTH consoles locally**, joined by the **existing M1 local lockstep
  cable** (`gba_link_local_create`) — full speed, no network cable, boots perfectly
  because it's the proven in-process link.
- Over the network we exchange **only per-frame controller inputs** for both players
  (a few bytes/frame), never the cable traffic.
- **GGPO-style rollback on the INPUT stream:** a small input delay `D`; predict the
  partner's next input = **repeat-last** (buttons rarely change frame-to-frame → ~99%
  hit vs the serial layer's unpredictable words); a ring of whole-session snapshots
  (BOTH cores); on a mismatched late input, restore + **resim silently** (no draw/sound/
  pace), present only the newest frame.
- Both peers run the **identical** two-console lockstep from identical inputs, so their
  simulations stay **bit-identical** (determinism proven for a single core, §12c; the
  lockstep's own state is included in mGBA savestates, so the pair snapshots cleanly).

**Why this dodges the §13.9.3 wall:** the cable never crosses the network and never boots
over it — it boots locally at full speed on each peer. The network only keeps the two
peers' *input* streams in step, and inputs are highly predictable. There is no coupled-
over-network boot to fail.

**Saves:** each peer simulates both consoles; because both peers are bit-identical, console
A's save is the same on both machines. Player 1 keeps console A's save, player 2 keeps
console B's — a real trade with persistent, per-console saves.

**Snapshot budget** (prior art + §12d): ~740 KB per core per frame, ×2 cores, ×~32-frame
ring; resim ~1.83 ms/core/frame. A few frames of rollback depth fit the 16.7 ms budget.

### 16.1 `run_linked_frame` — single-threaded cooperative (corrected S2)

**S1 thought this needed threads; S2 found it does not.** mGBA's lockstep does **not** block
inside `runLoop`. When a core must wait for its partner, `GBASIOLockstepPlayerSleep` sets
`cpu->nextEvent = 0` so `runLoop` *returns* promptly; the threaded frontend then parks in
`user->sleep` only as a way to idle *after* `runLoop` has returned. So the pair can be driven
**single-threaded and cooperatively**: run whichever core is awake; when it is put to sleep,
its `runLoop` returns and we run the other. The coordinator's own invariant (`_verifyAwake`:
never *all* players asleep) guarantees forward progress, and `user->sleep`/`wake` become
trivial flag flips. Single-threaded ⇒ **fully deterministic**, no thread barrier, no
deadlock, no quiescent-snapshot gymnastics — the pair is just a deterministic, snapshottable
unit. `run_to(frames)` runs until both cores have advanced `frames`, allowing deterministic
overshoot (running an awake core past its target to service a partner still behind — a pure
function of the sim, so it reproduces exactly on a re-run).

### 16.2 S1 gate (desktop) + status

Gate: two coupled peers, each running both cores, over a simulated 0/20/50 ms RTT + jitter
transport carrying only inputs, with forced input mispredicts → both peers bit-identical
(state-hash compare), no hang, full speed; a real Pokémon trade completes and each side
keeps its own console's save.

### 16.3 S1 result (2026-12-11) — **GO on the approach; one primitive left to build**

S1 established the design (§16) and verified, on this branch, that the **three components
the approach composes already work**:

| Component test | Result | What it proves for Together |
|---|---|---|
| `determinism_test` | **1/1** | single-core snapshot + resim is **bit-identical** (§12c) — the basis for cross-peer determinism and silent resim |
| `rollback_test` | **11/11** | the **rollback ring** (snapshot → predict → resim on mismatch) reconstructs ground truth under maximal misprediction |
| `link_test` | **12/12** | the **M1 local two-core lockstep** link trades GREEN at full speed, no network |

So the pieces — deterministic snapshot/resim, the rollback ring, and the local two-console
link — are each proven. Together netplay = composing them, with the network carrying only
inputs. Unlike the serial-layer attempts, every sub-mechanism here already passes.

**The one genuinely new integration** (and the honest remaining risk) is **snapshotting a
*live* lockstep pair** so the rollback ring can restore + resim *both* cores together. The
feasibility study (§16.1) showed this needs the `run_linked_frame` primitive built on the
**threaded** lockstep (single-threaded cooperative driving is impossible — mGBA's lockstep
blocks in `wait` and `runFrame` can't be suspended), and that the snapshot must be taken at
a **quiescent** point (no transfer in flight) — a strict per-frame barrier is unsafe
because the cable couples across frame boundaries. mGBA 0.11's lockstep carries a
*serialized* state (it's part of the savestate), which is what makes the pair snapshot
feasible; wiring that into a deadlock-free quiescent-snapshot barrier is the focused build.

**Verdict: GO on the approach — it is the right layer and sidesteps the §13.9.3 wall, and
all composed components pass.** S1 did **not** build the full two-peer input-rollback gate;
the feasibility work showed it hinges entirely on the `run_linked_frame` + quiescent-pair-
snapshot primitive, which is a focused build of its own (next session), not a rush at the
tail of S1. No gate result is claimed until that primitive exists and the two-peer
bit-identical + trade test actually runs.

### 16.4 S2 step 1 result (2026-12-11) — **PASS: the live pair snapshots/resims bit-identically**

`native/test/together_test.c` builds `run_linked_frame` (single-threaded cooperative,
§16.1) and proves the make-or-break claim: run the M1 lockstep pair to GREEN, snapshot
**both** cores, run a window, restore both, re-run the same window → compare. Result,
robust across warmup/window = {240/120, 180/300, 300/500, 240/60}:

- Both cores reach GREEN (local lockstep cable works, no network).
- **Game RAM (EWRAM+IWRAM) is bit-identical** on *both* cores after restore+resim — the
  real desync oracle.
- Both cores still GREEN after resim.

**Key finding for steps 2–3:** the *raw savestate bytes* are **not** byte-idempotent across
save→load→save — the lockstep's serialized block carries transient fields (pending-event
timestamps / cycle offsets) that differ after a load-reconcile, even though game state is
identical (the parent's full savestate happened to match; the child's differed only in those
transient bytes). So the **cross-peer desync hash must be taken over game RAM (or a
SIO-excluded state), not the raw savestate.** With that, the live pair is a clean rollback
unit. **GO to step 2** (input-delay + predict + rollback over `run_linked_frame`).

### 16.5 S2 steps 2+3 result (2026-12-14) — **PASS: input rollback + two-peer gate**

Built the GGPO input-rollback layer over `run_linked_frame` and the two-peer gate.

- **`keylink` test ROM** (`make_test_rom.py --link-keylink`): links like the `multi` ROM
  (reaches GREEN) but folds `KEYINPUT` into an EWRAM accumulator each frame, so mispredicted
  inputs actually diverge the sim — otherwise the input-rollback test is vacuous (the
  strict/multi ROMs ignore the keypad).
- **`native/test/together_net_test.c`**: each peer runs BOTH consoles on the local lockstep
  cable; the network carries only per-frame inputs. Input delay `D`; predict partner input =
  **repeat-last**; a ring of whole-pair snapshots; on a mismatched late input, restore +
  **silently re-sim**. Desync oracle = EWRAM+IWRAM hash (§16.4).

Gate, N=150 frames, scenarios {0 ms/0 %, 20 ms (D=1)/5 %, asymmetric D=1·D=3/20 %,
50 ms (D=3)/50 %} — **all pass**:

| Check | Result |
|---|---|
| peer0 committed == non-speculative reference | ✅ every frame |
| peer1 committed == non-speculative reference | ✅ every frame |
| two peers agree bit-identically (EWRAM+IWRAM) at every confirmed frame | ✅ |
| no-correct control **diverges** (inputs genuinely affect the sim) | ✅ (non-vacuous) |
| rollbacks scale with mispredict rate | 0 → 7/8 → 31/24 → **78/85** |
| no hang, completes (~15 s for 4 scenarios × 150 frames × 4 runs each) | ✅ |

Worst-case resim depth is `D` frames (≤3 here); at ~1.83 ms/frame resim (§12d) that is
≤ ~5.5 ms, well inside the 16.7 ms budget — so full speed is feasible.

**Verdict: Together netplay is a GO through the desktop gate.** Input-layer netplay — run
both consoles locally on the real lockstep cable, sync only inputs, GGPO-rollback on the
input stream — keeps two peers bit-identical under 0–50 ms delay and up to 50 % input
misprediction, with no hang. This is the full-speed link the three serial-layer rollback
attempts (§13.9) could never reach, because here the cable never crosses the network.

**Remaining (not in this gate, on-device / real ROMs):** a real Pokémon trade completing
between the two consoles with each side keeping its own console's save, and the Flutter/
bridge integration (two in-process cores per device, input exchange over the existing
Wi-Fi/Bluetooth transports). The desktop foundation — the deterministic snapshottable pair
(§16.4) + correct input rollback over it (here) — is proven.

### 16.6 Phase I1 on-device perf (2026-12-14, Galaxy A35) — **PASS (perf), + an mGBA lockstep bug found & worked around**

`native/test/together_bench.c`, cross-compiled for arm64 (`native/bench_android/`) and run on
the A35 via `adb shell`, models the production real-time loop: run BOTH cores one frame,
snapshot the pair into the rollback ring, and on a late mispredicted input restore + silently
re-sim. Remote input simulated locally (fixed delay D, mispredict rate) — isolates the CPU
question with the `keylink` ROM (no commercial ROM).

A35 results, 60 s (3583 frames) each:

| scenario | avg ms | p99 ms | worst ms | frames > 16.7 ms | rollbacks | fps |
|---|---|---|---|---|---|---|
| baseline (2 cores + snapshot/frame, no rollback) | 1.09 | 1.31 | 1.50 | 0 | 0 | 59.7 |
| light (D=1, 5 %) | 1.22 | 4.05 | 4.56 | 0 | 5 % | 59.7 |
| mid (D=2, 20 %) | 1.89 | 5.47 | 5.96 | 0 | 20 % | 59.7 |
| D=3, 15 % | 1.85 | 6.49 | 7.01 | 0 | 15 % | 59.7 |
| **stress (D=3, 50 %)** | 3.93 | 7.56 | **8.28** | **0** | 50 % | 59.7 |

**Perf verdict: GREEN.** Two cores + snapshot-every-frame + rollback resim sustain 59.7 fps on
the A35 with large headroom — worst single frame 8.28 ms even at 50 % misprediction (half the
16.7 ms budget), zero dropped frames over 60 s.

**mGBA lockstep bug found (and worked around, no mGBA edit).** Under sustained rollback the
app crashed (SEGV in `_enqueueEvent`, lockstep.c:887) after ~100+ cumulative save/loads:
mGBA's lockstep (de)serialization **leaks one event from each player's free-list per
save/load cycle**, draining it to NULL. Because the coordinator + player structs live at
stable addresses for the session (events in `player->buffer[]`, all list pointers
intra-player), the fix is to **raw-snapshot/restore the live lockstep state ourselves**
(`LockRaw`: memcpy the coordinator + both player structs) and overwrite mGBA's lossy
deserialize after every core load. Verified: ASan-clean, and 60 s @ 50 % (1811 rollbacks) no
longer crashes. **The production Together engine will need this same workaround.**

**Caveats / not yet done (Phase I1 remainder + I2):**
- `keylink` is a trivial ROM, so this measures the **rollback/snapshot machinery overhead**
  (~1–8 ms), *not* the 2×-real-game CPU. A real GBA game doubles the emulation cost; with the
  machinery overhead small, real-game feasibility is likely but must be confirmed with a real
  ROM (I2).
- The **two-phone Wi-Fi input exchange + bit-identical-over-60 s-at-real-RTT** was not run
  here (single-device perf harness). Cross-peer bit-identity is already proven on desktop
  (§16.5); wiring the input exchange over the existing Wi-Fi transport is the next I1 step.

### 16.7 Phase I1 with a REAL game (2026-12-14, A35, Pokémon FireRed)

Re-ran the on-device perf harness (`together_bench`) with a real 16 MB Pokémon FireRed ROM
(supplied on-device, not committed) instead of the trivial `keylink` — so the 2×-real-game
CPU is now in the measurement. A35, 60 s (3583 frames) each:

| scenario | avg ms | worst ms | frames > 16.7 ms | rollbacks |
|---|---|---|---|---|
| baseline: 2 real cores + snapshot/frame, no rollback | 3.72 | 7.63 | **0 %** | 0 |
| light (D=1, 5 %) | 3.64 | 14.15 | **0 %** | 5 % |
| mid (D=2, 20 %) | 5.26 | 18.16 | 0.3 % | 20 % |
| D=3, 15 % | 5.52 | 23.77 | 11.3 % | 15 % |
| stress (D=3, 50 %) | 10.58 | 24.10 | 36.9 % | 50 % |

**The 2×-CPU worry is a non-issue:** two real FireRed cores + a full-pair snapshot every
frame run in **~3.7 ms** (≈22 % of the 16.7 ms budget), 0 frames over budget. The headroom
the keylink measurement implied holds for a real game.

**The real cost is rollback depth.** A rollback re-sims `D+1` frames in one display frame, and
for a real game each re-sim frame ≈ the ~3.7 ms per-frame cost, so worst-frame ≈ (D+1)×~4 ms:
D=1 → ~8–14 ms (fits), D=2 → ~15–18 ms (0.3 % over), D=3 → ~20–24 ms (hitches). So the
operating envelope is **low input delay**: at D=1–2 (which is what low-RTT local Wi-Fi needs),
FireRed holds full speed with ~0 % dropped frames even at 15–20 % misprediction. D=3 (for
higher RTT) hitches on ~11 % of frames — a tunable, not a wall (future: snapshot stride /
cap re-sim depth / incremental snapshots).

**Verdict (perf): GREEN for realistic conditions.** On the A35, Together with a real game
sustains 59.7 fps at the input delays local Wi-Fi actually needs; the two-cores + rollback
machinery fits with room to spare.

**Bit-identical on-device (real ROM):** two independent `together_p2p` instances on the A35
(real arm64 hardware, FireRed, exchanging per-frame inputs over a TCP socket, localhost
~0.6 ms RTT) ran bit-identical — **40 cross-peer EWRAM+IWRAM hash checks, zero desync,
BIT-IDENTICAL: YES**. This proves the full P2P engine on-device: input exchange + rollback +
the lockstep event-leak workaround + cross-peer determinism, with a real game. (Perf there
is ~2× a real session because both peers — 4 cores — share one phone; per-phone perf is
§16.7's `together_bench`.) Bit-identity is RTT-independent (determinism; RTT only changes
rollback frequency), so this holds at higher RTT too — the only leg not yet run on separate
hardware is two distinct devices over real Wi-Fi (A35 ↔ a second device), pending a second
phone or the emulator's adb port.

**I1 status:** real-game 2×-CPU perf GREEN on the A35 (§16.7); on-device cross-peer
bit-identity YES with a real game. Together netplay is validated on real hardware; the
two-separate-devices-over-Wi-Fi confirmation is the last optional check before I2.

### 16.8 Phase I1 COMPLETE — two devices, real Wi-Fi, real game (2026-12-16)

Ran the final leg: **A35 (arm64) = host ↔ a second device (x86-64) = join**, over **real Wi-Fi**
(same LAN, **measured RTT 3.6 ms**), both running Pokémon FireRed, exchanging only per-frame
inputs over TCP, for **60 s (3583 frames)**:

- **BIT-IDENTICAL: YES on both sides** — 120 cross-peer EWRAM+IWRAM hash checks, **zero
  desync**. (The two ends are different CPU architectures, so this also demonstrates
  **cross-architecture determinism** — strictly stronger than two identical phones.)
- rollbacks ~7–8 % (from real Wi-Fi jitter), stalls handled, no hang.

Note on the numbers: the `together_p2p` harness's per-frame work (host avg ~10 ms, worst
~150 ms) is inflated by **in-loop instrumentation** — the every-30-frame full-RAM hash
desync check (2 extra savestate loads + 2×288 KB hashes) and blocking network I/O are all
timed inside the frame. That is a *measurement* cost, not production. Clean machinery perf is
§16.7's `together_bench`: **two real cores + snapshot every frame ≈ 3.7 ms**, full speed at
the input delays local Wi-Fi needs.

**I1 verdict — both unknowns resolved on real hardware:**
1. **Real-game 2× CPU on the A35:** GREEN — full speed at realistic delay (§16.7).
2. **Two devices bit-identical over real Wi-Fi at real RTT:** YES (§16.8).

Together netplay is validated end-to-end on real hardware. **Proceed to I2** (the real
feature: session setup, both-ROMs-present check, per-console saves, the "Link together" UI,
and a completed Pokémon trade), carrying forward the mGBA lockstep event-leak workaround
(§16.6) in the production engine.

## 17. v2.2 I2 — the real "Link together" feature (plan)

I1 (§16) validated the approach on real hardware. I2 builds it into the app. Rules unchanged
(never edit mGBA; gated OUT of release until it ships; the lockstep event-leak workaround
§16.6 is mandatory in the engine).

**Architecture / decisions (defaults, revisit as needed):**
- **Driver:** the single-threaded cooperative two-core driver (§16.1) in one dedicated
  "together" thread — NOT the per-GbaEmu threaded model. Each peer runs BOTH consoles; the
  network carries only inputs.
- **Transport:** reuse the existing **Wi-Fi link transport** for the input stream first
  (Bluetooth later); inputs are a few bytes/frame. Discovery reuses the existing NSD flow.
- **Input delay:** **adaptive from measured RTT** (D ≈ clamp(round(RTT/16.7)+1, 1, 4)) and
  **cap the re-sim depth** — I1 showed worst-frame ≈ (D+1)×per-frame, fine at D≤2, hitches at
  D=3.
- **ROMs:** each phone must hold BOTH games (it runs both consoles). Session setup does a
  **ROM-hash exchange** ("I have A; do you have B?") and errors clearly on mismatch.
- **Saves:** **per-console** — after the session each player keeps their own console's save
  (write-back the right console's battery save to the right player).
- **Present/audio:** show + play **only the LOCAL console's COMMITTED frames**; resim is
  silent (no draw/sound/pacing).

**Milestones:**
- **I2.1** — native Together engine as a bridge module (`gba_together.*`): two cores +
  lockstep + input-rollback + workaround, driven by submitted inputs, exposing the local
  console's committed video + per-console saves + a desync hash. Desktop-verified. Gated OFF
  in release. ← **DONE (2026-12-16):** `gba_together.{c,h}` + `together_engine_test` — two
  engine peers bit-identical at every confirmed frame under 5/20/50% mispredict + net lag
  (keylink AND real FireRed), rollbacks exercised, no stalls; windowed inputs (unbounded
  session); carries the lockstep workaround. Test-only (not in `gbabridge`) = out of release.
- **I2.2** — on-device, ONE phone: engine in the app, local console video + real touch input,
  a real game. ← **DONE (2026-12-17):** (a) threaded bridge wrapper `gba_together_bridge.c`
  + FFI bindings `together_core.dart`, gated `GBA_ENABLE_TOGETHER` (stubs in release);
  (b) Gradle passes `-DGBA_ENABLE_TOGETHER=ON` for debug only; (c) `TogetherDebugScreen`
  renders the LOCAL console via a Ticker + `decodeImageFromPixels`. On the A35: real **FireRed**
  boots in-app (intro → title screen), `head`/`confirmed` advance at **ui 60 fps, 0 rollbacks**
  — full path native engine (2 cores + per-frame snapshot) → bridge → FFI → Flutter video,
  solo-idle. The two-sided **completed trade** is naturally a two-phone test → I2.5.
- **I2.3** — input exchange over the real Wi-Fi transport; two-phone session + the adaptive
  delay. ← **DONE (2026-12-17):** (3a) `gba_together_session_start_net(role, host, port, name,
  inputDelay)` runs the engine over the production `GbaNetLink` transport (inputs via its word
  channel); adaptive `D = clamp(round(RTT/16.7)+1, 1, 4)` measured with the ping; each frame's
  input is published exactly once (a stalled step is a no-op → no double-send/desync).
  `together_net_engine_test`: two engines over a real loopback link bit-identical at 5/20/50%
  mispredict, ASan-clean. (3b) Dart `TogetherSession.startNet` + a `TogetherLauncher`
  (Solo/Host/Join) reusing NSD discovery; the bridge records RTT/delay/worst-frame + an in-band
  committed-hash desync tripwire. Headless `together_bridge_p2p` drives the shipping path on
  both ends — **A35 (arm64) host ↔ WSL (x86-64) join over REAL Wi-Fi, RTT 4 ms, 60 s:
  BIT-IDENTICAL YES both sides** (74/72 hash checks, 0 desync, cross-arch), ~56 fps, D=1,
  rollbacks ~13%. Note: the per-frame worst (~69 ms) is inflated by the in-loop desync hash
  (2 savestate loads every 30 frames) + rollback coincidence — a tuning knob for I2.4/I2.5
  (lower cadence / off the hot path); clean engine cost is ~3.7 ms (§16.7).
- **I2.4** — "Link together" UI: transport choice, discovery, ROM-match check, per-console
  save write-back. ← **Core DONE (2026-12-17):** ROM-match check — the HELLO name piggybacks
  a whole-file hash of both ROMs; the net thread compares before building the engine, failing
  clearly (`netState=4`) instead of silently diverging on mismatched copies. Per-console save
  write-back — `gba_together_session_stop` writes the LOCAL console's battery save back to its
  file once the engine thread has joined (networked: only the local player's own console;
  solo: both). Verified on WSL loopback: correct-size FireRed/LeafGreen saves written, ROM
  mismatch caught cleanly on both ends (no crash, engine never built), normal bit-identity
  unaffected. Transport choice = Wi-Fi only (Together isn't wired to Bluetooth yet); discovery
  reuses the existing NSD `TogetherLauncher` (Host/Join) from I2.3b. **Still debug-gated**, not
  promoted to a non-debug menu entry — that promotion is a deliberate ship-time decision, not
  done here.
- **I2.5** — audio + polish + on-device two-phone **completed trade**, each side keeping its
  save. ← **IN PROGRESS (2026-12-17):** first real two-device run through the shipping app
  (A35 phone = Host/console A = FireRed, MuMu Player x86 = Join/console B = LeafGreen, real
  Wi-Fi). First attempt desynced 100% of checks (72/72, then 45/45) — diagnosed as **divergent
  starting SAVE data**: Together's per-device write-back (I2.4) had written a real save for the
  Host's own console after an earlier aborted session, while the Join side's copy of that same
  game was still the pristine import; since EACH device simulates BOTH consoles locally,
  mismatched starting SRAM for either console is a real desync source distinct from a ROM
  mismatch (which the I2.4 hash check does NOT catch — it only hashes the immutable ROM file,
  never the mutable save). After a full clean slate on both devices (no save files for either
  game on either side), the SAME two real app instances held zero desync for sustained real
  play (head 3783, confirmed 3781, 112 hash checks, 0 desync, 0 rollbacks, ~60s, RTT 4ms,
  D=1) through real navigation (title → new game → the controls tutorial). Confirms the engine
  + transport + the real app's FFI/launcher path are correct; the problem was purely
  environmental test-data hygiene.
  **NEW REQUIRED WORK ITEM found by this test (not yet built):** a save-data sync step at
  session start. Right now nothing synchronizes each device's local copy of "the other
  console's" save before the engine starts; any real player will have real progress, so this
  will reproduce every time without it. Needs: at connect (after the I2.4 ROM-match check,
  before building the engine), each peer sends its own console's current save bytes to the
  partner, who adopts them as the authoritative starting state for that console. The I2.4
  write-back at session END is already correct (per-console, local-player-only) — this is the
  missing START-of-session counterpart.
  **Save-sync-at-connect BUILT and verified (same day):** `lib/emulator/together_save_sync.dart`
  — a tiny one-shot exchange over its own socket (port+1, Dart-layer only, no changes to the
  shared native transport), run before the engine starts; each peer sends its own console's
  current save and adopts the partner's. Verified standalone (8/8 checks, desktop loopback).
  **Live retry surfaced one more real bug:** a pre-existing race in `do_connect`
  (gba_link_net.c) — the guest's connect() made exactly one attempt, no retry (unlike the
  host's polling `do_accept`). Always present, but normally masked by the human delay between
  tapping Join and the host starting to listen; the new save-sync pre-phase removed that
  slack, so both peers now proceed straight from the exchange into the main link with no gap,
  occasionally losing the race. **Fixed:** `do_connect` retries up to 50×100ms. General
  transport robustness fix (benefits v2.0/BT too). After the fix: **A35 (host) + MuMu Player
  (join) verified live, in sync** (head 2686/confirmed 2684, 76 checks, 0 desync, 0 rollbacks,
  RTT 4ms) through the full save-sync → connect → render pipeline.
  **Live extended play surfaced a third real bug: RTC wall-clock nondeterminism.** On a real
  A35+MuMu run, real play (title → new game → Viridian City, Pokédex 2, playtime 1:25) stayed
  in sync for a while, then desynced severely (662/682 checks, both devices showing Pokémon's
  own "Communication error" screen) — user pinpointed it started "right after the intro, when
  the game starts." Root cause confirmed in mGBA source: `gpio.c`'s `_rtcUpdateClock` falls
  back to `time(0)` (the HOST's real wall clock) whenever no custom `mRTCSource` is registered
  — which `gba_together.c` never did. FireRed/LeafGreen query the RTC chip right around when
  the player gains control (day/night tint, berry growth, Day Care steps) — exactly the
  observed trigger point. Two physically separate devices can never read bit-identical wall
  clocks, so this is a structural nondeterminism source independent of the rollback engine
  (already proven correct repeatedly). No desktop test ever caught it because every test
  creates both peers in the SAME process microseconds apart — `time_t`'s 1-second resolution
  means they almost always land on the same second by luck; two real devices, created minutes
  apart with independently drifting clocks, never get that luck. **Fixed:** register a custom
  `mRTCSource` on both consoles that always returns one fixed, compile-time-constant timestamp
  — both peers agree on it without any exchange, since it's a literal constant in code both
  sides run. `together_rtc_race_test` creates two peers 3 real seconds apart with real
  FireRed to exercise the structural fix; full regression suite re-verified clean.
  **Remaining for I2.5:** re-verify live with this fix (did not get to retest on-device before
  session end); reach and complete an actual two-sided trade in-game (needs real progression,
  not just the title/intro); confirm each phone keeps its own save after; audio. **Also
  flagged, not yet built:** the engine detects severe desync (that's what the hash-check
  counter is for) but doesn't act on it — it keeps simulating indefinitely even after
  catastrophic divergence instead of stopping and surfacing a clear error. Worth adding before
  ship so a future break fails fast and loud instead of quietly corrupting a long play session.
