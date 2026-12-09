# Pocket — GBA Emulator (v1.0, closed testing)

By White Bull Studio. A GBA emulator for Android, built in Flutter on top of the
mGBA core. Package `com.whitebullstudio.gbabullemulator`. No games are included —
use your own legally obtained ROMs.

Flutter app on top of the mGBA core. **v0.1** (shipped): import a ROM, play,
battery saves, touch controls, save-state slots, fast-forward, reset.

**v0.5 — Milestone 1 (done): native emulation thread + audio.** The core now
runs on its own native thread inside the bridge; Dart only talks to it through a
thread-safe command API, pulling finished frames from a triple buffer once per
vsync. Audio plays through **Oboe** (low-latency), resampled from mGBA's
32,768 Hz output to the device rate, and audio consumption drives emulation
timing at 1.0x.

**Milestone 2 (done): save states + fast-forward.** Five slots per game (an auto
slot plus four manual), each with a PNG thumbnail (rendered from the framebuffer
in Dart) and a timestamp, shown in a grid. The auto slot is written when you
background or leave a game, and the library offers **Resume**. Fast-forward has
2×/3×/4×/max speeds with a toggle, audio muted while fast, and its speed no
longer depends on the display refresh rate. (Hold-to-fast-forward is deferred to
Milestone 3 as a mappable controller action — on touch it needs a thumb that is
already busy on the gamepad, so an on-screen hold button isn't useful.)

**Milestone 3 (done): physical controllers + keyboard.** Bluetooth/USB gamepads
and keyboards work through a small Android input channel (`MainActivity.kt` ->
`lib/input/`): it forwards key events *and* analog-stick / hat-D-pad motion with
the device name, which Flutter's own key handling can't do. Mappings are pure
Dart and unit-tested; there's a "press a button for X" mapping screen with a
default profile plus one profile per controller (fast-forward and menu are
mappable, and fast-forward is hold-to-go-fast on a controller). The on-screen
pad hides automatically while a controller is in use and returns on touch.

**Milestone 4 (done): on-screen layout editor.** Separate portrait and
landscape layouts (landscape centres the screen with controls on both sides).
An edit mode lets you drag and resize every control (D-pad, A, B, L, R, Start,
Select, fast-forward, menu), set global opacity, and reset to defaults; layouts
persist as JSON. The multi-touch behaviour (independent fingers, sliding, 8-way
D-pad, haptics) is kept, with a haptics on/off setting. On-screen fast-forward
and menu buttons fire on the press edge.

**M4 follow-up (done): adaptive layouts + full-screen.** The default gamepad
layout is now *generated from the device* — available size, safe-area insets,
orientation and physical size — so controls are a comfortable physical size,
stay inside the safe area (cutouts and gesture zones included), never overlap,
and scale up to tablets under a cap (all enforced by unit tests across six
device profiles). An untouched layout is "auto" and regenerates on rotation /
different screens; editing makes it "custom" (kept, but clamped to the current
safe area). The emulator runs in immersive full-screen (`immersiveSticky`,
`shortEdges` cutout), re-asserted after resume/rotation/dialogs, with a "Hide
system bars" setting. Layout JSON is schema v2 with migration from v1.

The default is also designed, not just valid: drawn size is separate from the
touch target (hit = drawn grown to ≥48dp, a circle for round buttons), so only
the D-pad and a tight 45° A/B cluster are large; L/R, Start/Select and the
outlined »/≡ are small and secondary. The D-pad and A/B mirror each other on one
line. `test/layout_preview_test.dart` renders the default for each device to
`build/previews/*.png` (samples in `docs/layout_previews/`).

**Milestone 5 (done): cheats.** Per-game cheat lists — each cheat is a name,
its code lines and an enabled toggle — managed from the in-game pause menu
(add / edit / delete / enable). Codes are auto-detected per line
(GameShark / Pro Action Replay / Codebreaker, and VBA `AAAAAAAA:VV` direct
writes) by mGBA, applied live each frame while enabled and stopped the moment
you toggle them off; the list persists per game as JSON. The native bridge gained
`GBA_CMD_SET_CHEATS` plus `PEEK`/`POKE` (all run on the emulation thread), and
the desktop smoke test verifies a code changes game memory, keeps re-applying
over an overwrite, and stops once disabled (clean under ASan/UBSan).

**Milestone 6 (done): ROM patching.** Apply an IPS, UPS or BPS patch (romhack or
fan translation) to a game from the library's per-game menu: the patch is applied
to a *copy*, which is added to the library as its own entry — so the hack gets its
own save, states and cheats, and the original ROM is untouched. The native bridge
gained a standalone `gba_apply_patch` (format auto-detected via mGBA's `loadPatch`,
output sized correctly per format). UPS/BPS carry checksums, so the base ROM is
verified against the patch's source CRC (and the result against the target CRC):
a wrong ROM is reported as a distinct mismatch and the UI says "This patch is for
a different version of the game." IPS has no checksums, so it's applied with a
one-line heads-up to use the right base ROM. The desktop smoke test crafts IPS,
UPS and BPS patches, applies them, checks the output byte-for-byte, and confirms a
wrong same-size ROM is rejected (clean under ASan/UBSan).

**v0.6 (done): "Playful" redesign — themes, search, new look.** The whole app is
re-skinned from a single theme built from two settings: **mode** (dark / light,
default dark) and **accent** (orange / green / red / purple), both persisted and
applied live. Colours flow through an `AppColors` theme extension (accent `tint`
and `deep` shades) so widgets never hard-code hex; accent text uses the `deep`
shade on light backgrounds to keep WCAG AA contrast (all 8 combinations are
contrast-tested). Fonts are **Fredoka** (headings/labels) and **Nunito** (body),
bundled for offline use with their OFL licences on the About page. The **library**
gets a header, a live **search** (case- and accent-insensitive), a "Jump back in"
card for the last-played game with an auto state, thumbnailed game rows with a
"Patched" chip, and an accent "Add a game" FAB. A new **Settings** screen groups
Appearance (theme + accent with a live preview), Gameplay (bars, haptics,
fast-forward, controllers) and System (BIOS, About). The **in-game controls** are
redrawn — rounded game view with an accent border, a dark D-pad with grey
direction triangles, an accent A / tint B, dark L/R and Start/Select pills, and
outlined system circles — without touching the layout engine (sizes, auto/custom,
hit areas unchanged). New **app icon**: a fixed-orange adaptive icon (black
console-face foreground, monochrome layer for Android 13+, legacy PNG mipmaps).
Rendered screens live in `docs/goldens_v0.6/`.

**v0.5 release polish (done).** Library management: **rename** a game (moves its
ROM and all attached saves/states/cheats together) and **delete** it (with
confirmation, removing everything). **Save safety**: manual **export/import** of a
game's battery `.sav` via the system file picker, plus Android Auto Backup rules
that back up progress (saves, states, thumbnails, cheats, settings) while
excluding the ROMs folder. **Optional official BIOS**: import a `gba_bios.bin` in
Settings (verified by size + CRC32, never bundled); it's used in place of mGBA's
built-in HLE BIOS when present. **About** page (library menu) shows the app
version and mGBA's MPL-2.0 licence in full, with a link to its source — satisfying
MPL-2.0. v0.5 is feature-complete and the release APK builds.

**v2.0 (in progress, branch `feature/link-v2`): link-cable play.** Two games can
be linked for trades and battles. **The headline, full-speed path is two games on
one phone** (local in-process lockstep via mGBA's `GBASIOLockstep*`). **Linking two
phones over Wi-Fi** is also supported but labelled **Experimental** — it's bound by
network round-trip time, so it runs slower (a live "~N% speed" chip shows how much),
and finding a host is automatic over the LAN (Android NSD/mDNS, `_gbapocket._tcp`,
with a manual-IP fallback). The net link is a custom `GBASIODriver` over TCP with
**cycle-exact lockstep** (the host stamps each transfer with its emulated cycle and
grants; the guest clamps to the grant and samples SIO at the mapped cycle), which
fixed the "Communication error" slip real trades hit; design in
`docs/link-protocol.md`. **Session safety (M4):** the battery save is backed up
before every link session (restore via the per-game "Restore save backup" menu),
cheats raise a desync warning before linking, and a dropped link surfaces a clear
"Connection lost" dialog. A real Pokémon FireRed Wi-Fi trade completed end-to-end;
`native/test/net_link_test.c` soaks a strict counter-verify ROM (1,000,013 transfers,
zero slips) clean under ASan/TSan.

**Deferred to a v2.0.x update:** the two *advanced* M4 parts — reconnect-within-30s
and pause propagation across the link — need new protocol messages and state resync;
the pre-session save backup is the safety net until then. **v2.1: rollback netcode
(SHELVED after a time-box).** It aimed to make the Wi-Fi path feel full-speed, and
got far — the determinism prerequisite is proven (snapshot + resimulate is
bit-identical, `native/test/determinism_test.c`) and a desktop two-peer engine ran
green, zero-desync, full-speed at 0–50 ms RTT under natural play (M3d). But the
single-clock-owner redesign needed to survive adversarial/variable-cadence
misprediction failed its midpoint gate within the allotted time, so rollback is
shelved and v2.0 ships with the synchronous link. It is **compiled out of release
builds entirely** (CMake `GBA_ENABLE_ROLLBACK`, OFF by default) — not merely off at
runtime — so shipping code always uses the synchronous driver. A future attempt
should start from the single-clock-owner **FOLLOW** mechanism; see
`docs/link-protocol.md` §13.9 and `memory/v2-1-rollback-session2-result.md` (the
failed attempt is preserved on the `archive/rollback-single-owner-attempt` branch).

```
lib/input/
  controller_profile.dart    GbaAction, InputTrigger (key/axis), per-device profile
  controller_mappings.dart   load/save profiles (JSON), resolve device -> profile
  input_router.dart          pressed triggers -> GBA key mask + FF/menu edges
  gamepad_channel.dart        Android EventChannel -> normalised input events
ui/controller_mapping_screen.dart   "press a button for X" mapping UI
```

```
lib/
  main.dart                  game library + "Import ROM"
  emulator/gba_core.dart     dart:ffi bindings to the threaded native bridge
  emulator/game_library.dart where ROMs, .sav files and states are stored
  emulator/cheats.dart       per-game cheat model + JSON persistence + payload
  emulator/game_library.dart ROM/save/state storage, patch->new game, rename/delete, BIOS
  emulator/crc32.dart        zlib CRC32 (verifies an imported BIOS)
  ui/emulator_screen.dart    display-only Ticker (grabs newest frame), menu
  ui/cheats_screen.dart      per-game cheats manager (add/edit/delete/toggle)
  ui/settings_screen.dart    app settings (optional official BIOS import)
  ui/gamepad.dart            multi-touch on-screen gamepad
native/
  gba_bridge.h / .c          threaded C API over mGBA (same code for Android/iOS)
  audio_backend.h            platform-agnostic audio interface (C)
  audio_android.cpp          Oboe backend (Android)
  audio_null.c               silent virtual backend (desktop + tests)
  pcm_ring.h                 thread-safe PCM ring buffer shared by the backends
  CMakeLists.txt             builds mGBA (GBA core only) + libgbabridge (C + C++)
  test/bridge_smoke_test.c   desktop test of the threaded bridge (ASan/TSan)
  third_party/mgba           mGBA source (git submodule)
tools/make_test_rom.py       builds a tiny homebrew test ROM (no Nintendo code)
```

## 1. Set up the project

You need Flutter 3.27 or newer, Android Studio with the **NDK** and **CMake** installed (SDK Manager → SDK Tools).

```bash
cd gba_emu
git init
git submodule add https://github.com/mgba-emu/mgba.git native/third_party/mgba
# Optional: pin the exact mGBA commit this was tested with
git -C native/third_party/mgba checkout 143adf5aa2a60c6036810b0cd72445e13d74b0e6

# Generates the android/ folder; existing files in lib/ are kept
flutter create --org com.whitebullstudio --project-name gba_emu --platforms android .
rm test/widget_test.dart   # the generated sample test references a counter app that isn't here
flutter pub get
```

## 2. Wire the native library into Android

Edit `android/app/build.gradle.kts`. Inside `android { ... }` add the `externalNativeBuild` block, and inside `defaultConfig { ... }` set `minSdk` and the ABIs:

```kotlin
android {
    // ...keep what flutter create generated...

    defaultConfig {
        // ...
        minSdk = 24
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a", "x86_64")
        }
    }

    externalNativeBuild {
        cmake {
            path = file("../../native/CMakeLists.txt")
            version = "3.22.1"   // or whichever CMake you installed in the SDK Manager
        }
    }
}
```

Gradle now builds `libgbabridge.so` for each ABI and packages it into the APK, where `gba_core.dart` loads it.

The native build also pulls in **Oboe** for audio. That is wired up already:
`android/app/build.gradle.kts` enables `buildFeatures { prefab = true }` and
declares `implementation("com.google.oboe:oboe:1.9.3")`, and
`native/CMakeLists.txt` consumes it with `find_package(oboe REQUIRED CONFIG)`.
No manual step is needed beyond `flutter pub get` + the Gradle sync.

## 3. Run it

```bash
python3 tools/make_test_rom.py test.gba    # then copy test.gba to the phone
flutter run --release                       # use release for real speed
```

Import `test.gba`: the screen is **red**, and turns **green while you hold A**. That proves the core, rendering and touch input are connected. Then try a game you own.

Use `--release` (or `--profile`) when judging speed. Debug builds of Dart are much slower.

## App identity (permanent)

- **applicationId / namespace:** `com.whitebullstudio.gbabullemulator`. This is
  the Play Store identity and **can never change** after the first upload. The
  Kotlin package matches it. (The Dart package stays `gba_emu`; the input
  EventChannel name `gba_emu/input` is an internal Dart↔Kotlin contract and is
  intentionally left as-is.)
- **Names:** launcher icon label **Pocket** (short, so Android doesn't truncate
  it under the icon); the full product name **Pocket — GBA Emulator** is used in
  the library header, the About page, and the recents / task switcher (set via
  `setTaskDescription` in `MainActivity`). The Android package id stays
  `com.whitebullstudio.gbabullemulator` (permanent) and the developer is
  **White Bull Studio**.

## Versioning

`pubspec.yaml` holds `version: x.y.z+BUILD`. `x.y.z` is the user-facing version
name; `BUILD` (the `+N`) is the Android `versionCode`. **`BUILD` must strictly
increase on every upload to Google Play** — Play rejects a bundle whose
versionCode it has seen before. The version name can repeat or go backwards;
only `BUILD` is load-bearing. Bump `BUILD` by 1 for each build you upload
(1.0.0+1 → 1.0.0+2 → 1.0.1+3 …). `flutter build appbundle` reads both from
pubspec; for split APKs Flutter adds `1000 * ABI` to the versionCode, which
still only increases.

## Release signing

Release builds are signed with an **upload key** whose keystore and passwords
live in `android/key.properties` — **git-ignored, never committed** (along with
`*.jks`). When the file is absent (fresh checkout, CI without the secret) the
build falls back to the debug key so `flutter run --release` still works.

Create the keystore once (keep the `.jks` and passwords somewhere safe — losing
them means you can't update the app unless you enrol in Play App Signing key
reset):

```bash
keytool -genkey -v -keystore upload-keystore.jks \
  -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

Then create `android/key.properties` (not committed):

```properties
storePassword=<the store password you chose>
keyPassword=<the key password you chose>
keyAlias=upload
storeFile=/absolute/path/to/upload-keystore.jks
```

Build the bundle for the Play closed/production track:

```bash
flutter build appbundle --release
# -> build/app/outputs/bundle/release/app-release.aab
```

The bundle targets **API 36** (Google Play's requirement for new apps as of the
31 Aug 2026 deadline), ships `arm64-v8a`, `armeabi-v7a` and `x86_64`, and keeps
the 16 KB page-size link flag (`native/CMakeLists.txt`) for Android 15+ devices.

## Test the bridge on your computer (Linux/macOS)

Needs a C **and C++** toolchain (the bridge is C++ internally now) plus zlib.
On Debian/Ubuntu: `sudo apt install build-essential clang cmake ninja-build pkg-config zlib1g-dev`.
The desktop build uses the silent null audio backend, so no audio device is
required.

```bash
cmake -S native -B build/native -DGBA_BRIDGE_TESTS=ON -DCMAKE_BUILD_TYPE=Debug
cmake --build build/native
python3 tools/make_test_rom.py build/test.gba
./build/native/bridge_smoke_test build/test.gba build
```

It drives the whole threaded API: create, load ROM/save, start the emulation
thread, verify frames and the triple-buffer sequence, that the screen responds
to the A button, save/load state and reset through the command queue + event
poll, fast-forward vs unthrottled timing, pause/resume, and a clean stop
(drain + battery flush + join) that leaves the core restartable. Expected last
line: `all checks passed`.

Run it under the sanitizers to check the threading and memory (use clang):

```bash
# ThreadSanitizer (data races / lock order)
cmake -S native -B build/tsan -G Ninja -DGBA_BRIDGE_TESTS=ON \
  -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
  -DCMAKE_C_FLAGS=-fsanitize=thread -DCMAKE_CXX_FLAGS=-fsanitize=thread \
  -DCMAKE_EXE_LINKER_FLAGS=-fsanitize=thread -DCMAKE_SHARED_LINKER_FLAGS=-fsanitize=thread
cmake --build build/tsan
LD_LIBRARY_PATH=build/tsan ./build/tsan/bridge_smoke_test build/test.gba build

# AddressSanitizer + leak check: swap thread -> address above.
```

## What's verified and what isn't yet

- **Verified:** the threaded C/C++ bridge builds against mGBA on Linux and the
  smoke test passes, clean under both ThreadSanitizer and AddressSanitizer; the
  Android NDK build links Oboe for all ABIs; `flutter analyze` is clean.
- **Verify on a device:** audio has no desktop output (null backend), so sound
  quality, underrun behaviour and device changes (headphones/Bluetooth) need a
  phone. The `emulator_screen` display loop and background pause/resume also
  want a real run.
- **Battery saves:** the core writes `.sav` files directly as games save, and
  `gba_stop()` flushes them. The test ROM doesn't save, so check with a real
  game: save in-game, close the app, reopen.

## Known limits of v0.5 so far

- Cheats and ROM patching are Milestones 5–6.
- Save-state thumbnails are rendered from the last displayed frame, so they
  match the save within a frame or two.
- Controller input is **unverified on real hardware** here (built and
  unit-tested, but no controller was available). The default profile uses
  standard Android gamepad key codes; rebind in **Controls** for your pad or
  keyboard. Verify: pair a gamepad, map the buttons, play; unplug it and the
  touch pad returns.

## License notes

mGBA is licensed under **MPL-2.0**. You can ship a closed-source app with it, but:

- publish any changes you make to mGBA's own files (keeping it as an unmodified submodule avoids that), and
- show the mGBA copyright notice and license in the app (an About / Licenses screen; Flutter's `showLicensePage` works if you register it with `LicenseRegistry`).

Never bundle ROMs or Nintendo's BIOS. Users import their own files; mGBA's built-in BIOS replacement is used when no BIOS is loaded.
