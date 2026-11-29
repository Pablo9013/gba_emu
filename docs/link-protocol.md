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
| 0x10 | TRANSFER      | seq(u32), mode(u8), data(u32), frame(u32) | host → guest |
| 0x11 | TRANSFER_ACK  | seq(u32), data(u32), frame(u32) | guest → host |
| 0x20 | KEEPALIVE     | frame(u32) | both |
| 0x2F | BYE           | reason(u8) | either |

- `mode` ∈ {MULTI=1, NORMAL8=2, NORMAL32=3} (mirrors `enum GBASIOMode`). It tells
  the receiver how many bytes of `data` are meaningful (2 / 1 / 4) so Multiplayer
  and Normal sessions use the same wire format.
- `data` is the sender's outgoing shift-register value for that transfer
  (`SIOMLT_SEND` for MULTI, `SIODATA8/32` for NORMAL), right-aligned in the u32.
- `frame` is the sender's current video frame counter, piggybacked for the
  drift bound (§5a). KEEPALIVE carries it too so the bound still holds while idle.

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
1. On `TRANSFER{seq, MULTI, hostSend}` the network thread posts it to the
   emulation thread, which captures the guest's current `SIOMLT_SEND`, sends
   `TRANSFER_ACK{seq, guestSend}`, then completes its own transfer:
   `SIOMULTI0 = hostSend`, `SIOMULTI1 = guestSend`, clear busy, raise IRQ.
2. The guest never calls `start()` (a child's start bit is ignored, as in M1).

Both ends therefore end the transfer holding the **same** `{hostSend, guestSend}`
in `SIOMULTI0/1`. 4-player slots (`SIOMULTI2/3`) stay `0xFFFF` (2 players only).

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

## 5. Bounding cycle drift

The two cores run on independent clocks; we never share a cycle counter. Sync is
**transfer-driven**, and drift is bounded by the request/response handshake rather
than by a shared clock:

- **The host cannot start transfer _N+1_ until _N_ completes.** The game holds the
  busy bit until the driver finishes _N_, and the driver finishes _N_ only when the
  guest's ACK for _N_ arrives. So the host is at most **one transfer ahead** of the
  data the guest has produced.
- **The guest processes transfers strictly in order** (TCP ordering) and cannot run
  _N+1_'s exchange before _N_'s. So the guest can't outrun the host either.
- Between transfers both free-run, but the next transfer is a hard rendezvous on
  the data, so logical state can't diverge — only wall-clock timing does, by up to
  one transfer + one RTT. GBA link games tolerate this (real cables had their own
  latency; the games gate on the busy bit / SIO IRQ, not on absolute cycle counts).

**Correctness invariant:** for every `seq`, both ends apply the identical
`{hostSend, guestSend}` to the identical registers, in `seq` order. TCP gives us
in-order, lossless delivery, and `seq` lets each end match an ACK to its transfer
and assert monotonicity (a gap ⇒ protocol error ⇒ disconnect). This is what the
desktop test asserts over thousands of transfers under injected delay + jitter.

A `seq` is also the guard against a stale ACK after a mode change / reset: the
driver drops any `TRANSFER_ACK` whose `seq` isn't the one it's waiting on.

### 5a. Frame-drift bound (positive back-pressure)

Transfer ordering (§5) only bounds drift *while the games are transferring*. Two
cases it does not cover: long idle stretches with no transfers, and one phone
simply running the emulator faster/slower than the other (CPU, thermal throttling,
battery saver). Left unchecked, the fast side runs arbitrarily far ahead; when the
next transfer comes it stalls hard, and a game with an SIO timeout could give up.

So — like mGBA's in-process lockstep, which bounds the two cores by **cycles** —
we bound them by **frames** across the network:

- Each side piggybacks its current `frame` on every `TRANSFER`, `TRANSFER_ACK`
  and `KEEPALIVE`, so each always knows the peer's recent frame (staleness ≤ one
  message, i.e. ≤ RTT during play, ≤ 500 ms while idle thanks to keep-alives).
- **Rule:** before the emulation thread starts a new video frame, if
  `myFrame − peerFrame > AHEAD_LIMIT`, it **parks** (same cv it parks on for an
  ACK) until a newer peer `frame` lands that brings it back inside the limit.
- `AHEAD_LIMIT ≈ 2` frames (≈ 33 ms): one frame of genuine lead plus one frame to
  absorb the ≤ RTT staleness of the peer's reported `frame`. Small enough that a
  stalled transfer never waits more than ~2 frames for the partner; large enough
  not to throttle at ≤ 20 ms RTT.

This is **symmetric** and distinct from §4's ACK wait: §4 blocks a single transfer
on its reply; §5a throttles the whole emulation so neither core can outrun the
other by more than `AHEAD_LIMIT` frames even between transfers. It is the
mechanism that keeps the artificially-slowed-peer test (one side sleeping per
frame) from ever letting the fast side time a transfer out: the fast side simply
paces itself to the slow side's frame rate. The wake path is the same as §6's
`linkError` wake, so a disconnect can never leave a frame-throttled thread parked
forever.

---

## 6. Keep-alives & detecting a broken connection

- When no transfer has been sent for **500 ms**, each side sends `KEEPALIVE`. This
  keeps the stream warm and gives the peer a liveness signal even when the games
  aren't trading.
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

### 8c. Latency-hiding options (only if §8b says we need them)

Both trade correctness guarantees for latency, so they're opt-in and gated on the
measurement, not the default:

- **Guest send-register push-ahead.** The guest streams its current `SIOMLT_SEND`
  (versioned) to the host between transfers; the host completes a transfer with the
  latest value it holds instead of waiting for a fresh ACK — near full speed.
  *Correctness:* safe **only** when the guest's send value is settled before the
  transfer (the common "write SEND, then the parent clocks" pattern). If the guest
  computes its value *in response to* the transfer it's receiving, the host used a
  stale value → the two apply different data → **desync**. The version lets both
  sides *detect* the mismatch, but without rollback it can't be *repaired* — so the
  only safe reaction is to disconnect, which is worse than a slowdown. Verdict:
  **violates correctness-first for an unknown game**; adopt only for a specific
  game whose protocol is proven stable-value, as an explicit opt-in.
- **Batching / coalescing transfers.** GBA link is lockstep — the game reads
  `SIOMULTI` and *then* decides the next `SIOMLT_SEND`, so transfer N+1 depends on
  N's result and can't be sent early. Inapplicable to the general case.

**Recommendation:** keep the synchronous round-trip (correctness-first) unless a
measured real phase is both high-rate and unplayable at the target RTT; only then
add push-ahead behind the version-check, documented as a per-game opt-in.

### 8d. Targets to report (desktop delay/jitter test)

- **≤ 10 ms RTT:** full speed (59.7 fps) during normal play (between transfers
  there is zero network interaction).
- **Up to 50 ms RTT:** transfers still complete correctly; a temporary slowdown
  while transferring is accepted — desync is not.
- Report the test ROM's fps at **0 / 5 / 10 / 20 / 50 ms RTT**, plus the projected
  fps for the measured real-game tpf from §8b.

---

## 9. Desktop test (what M2 must prove)

- Two cores on two threads in one test process, each with a net driver, connected
  over **localhost** through a shim that injects configurable **delay + jitter**.
- Run the M1 link test ROMs (Multiplayer and Normal-32) for **thousands of
  transfers** at several RTTs with **zero mismatches** (every `seq` applies the
  same data both sides).
- Measure and print fps at 0/5/10/20/50 ms RTT.
- **Drift bound (§5a):** artificially slow one core (inject a per-frame sleep);
  assert `|frameA − frameB|` stays within a few frames of `AHEAD_LIMIT` for the
  whole run and the link test ROM never hits a timeout — the fast side must pace
  itself to the slow side.
- Kill the connection mid-session; assert **both** sides report loss **within 2 s**
  and neither hangs.

---

## 10. Out of scope for M2 (deferred)

- Discovery + host/join UI, 4-digit code, mDNS/NSD → **M3**.
- Pause propagation, reconnect-within-30 s, restore-from-backup UI, cheats-desync
  warning → **M4**.
- Rollback/prediction netcode, internet play via a relay, >2 players → out of
  scope for all of v2.0.
