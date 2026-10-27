# Desktop smoke test

`bridge_smoke_test.c` exercises the full threaded `gba_bridge` API against the
homebrew test ROM, with the null audio backend driving timing: create, load,
start, read frames, change keys, save/load state, reset, **cheats**
(set/peek/poke), fast-forward, pause/resume, stop. It is plain POSIX C
(pthreads), so it builds on Linux/macOS (or WSL on Windows) — not with the
Android NDK.

## Build & run

```bash
# From the repo root. Needs cmake + a C/C++ toolchain and the mGBA submodule.
python3 tools/make_test_rom.py /tmp/test.gba          # tiny homebrew ROM

cmake -S native -B build-test -DGBA_BRIDGE_TESTS=ON -DCMAKE_BUILD_TYPE=Debug
cmake --build build-test --target bridge_smoke_test -j"$(nproc)"

./build-test/bridge_smoke_test /tmp/test.gba /tmp     # prints "all checks passed"
```

On Windows, run the same commands inside WSL, e.g.:

```bash
wsl -e bash -lc '
  cd /mnt/c/Users/<you>/path/to/gba_emu
  python3 tools/make_test_rom.py ~/test.gba
  cmake -S native -B ~/gba-build -DGBA_BRIDGE_TESTS=ON -DCMAKE_BUILD_TYPE=Debug
  cmake --build ~/gba-build --target bridge_smoke_test -j"$(nproc)"
  ~/gba-build/bridge_smoke_test ~/test.gba ~
'
```

(Build under the WSL home, not `/tmp` — a stopped WSL distro clears `/tmp`.)

## Timing test

`timing_test.c` checks audio-driven 1.0x pacing: with the null backend draining
at 48 kHz and 44.1 kHz, the core must run 597 ± 3 frames over 10 real seconds,
regardless of device rate. Pass a second ROM built with `--soundbias` (it raises
the GBA audio rate to 65536 Hz at boot, like Pokémon FireRed) to also guard the
runtime rate-change path — if the resampler's source rate goes stale the core
emits 2x the samples per frame and pacing drops to ~30 fps (~300 frames).

```bash
python3 tools/make_test_rom.py ~/test.gba
python3 tools/make_test_rom.py --soundbias ~/test_sb.gba

cmake -S native -B build-test -DGBA_BRIDGE_TESTS=ON -DCMAKE_BUILD_TYPE=Debug
cmake --build build-test --target bridge_timing_test -j"$(nproc)"

./build-test/bridge_timing_test ~/test.gba ~/test_sb.gba   # "all checks passed"
```

Takes ~42 s (four 10 s runs). The `soundbias` lines must report ~597 frames; a
regression that leaves the source rate stale shows them at ~300.

## Sanitizers

The test is designed for AddressSanitizer / UBSan / ThreadSanitizer. Add the
flags at configure time:

```bash
cmake -S native -B build-asan -DGBA_BRIDGE_TESTS=ON -DCMAKE_BUILD_TYPE=Debug \
  -DCMAKE_C_FLAGS="-fsanitize=address,undefined -fno-omit-frame-pointer" \
  -DCMAKE_EXE_LINKER_FLAGS="-fsanitize=address,undefined"
cmake --build build-asan --target bridge_smoke_test -j"$(nproc)"
ASAN_OPTIONS=detect_leaks=1 ./build-asan/bridge_smoke_test /tmp/test.gba /tmp
```

## Cheat checks

The cheat section uses a VBA direct-write code (`02000000:42`) on a byte of
EWRAM the ROM never touches. Because it is hook-less it re-applies every frame,
so the test can prove, via `PEEK`/`POKE`, that enabling it changes memory, that
it keeps restoring the value after an overwrite, and that disabling it (empty
payload) stops the writes.

## ROM patch check

The patch section crafts tiny IPS, UPS and BPS patches (with correct CRC32
footers for UPS/BPS), applies them with `gba_apply_patch`, and checks the output
byte-for-byte: the target byte changed, surrounding bytes and the size are
preserved, and the source ROM is left untouched. It also confirms a UPS patch
applied to a different same-size ROM is rejected as `GBA_ERR_PATCH_MISMATCH`.

Note: under UBSan you may see a "misaligned address" warning from
`third_party/mgba/.../cart/unlicensed.c` during ROM load — that's in vendored
mGBA cart-detection code, unrelated to the bridge.
