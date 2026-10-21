# GBA Emu — v0.1 (Android MVP)

Flutter app on top of the mGBA core, following the roadmap: **v0.1 = import a ROM, play, battery saves, touch controls**. Save-state slots, fast-forward and reset are already in the menu too.

```
lib/
  main.dart                  game library + "Import ROM"
  emulator/gba_core.dart     dart:ffi bindings to the native bridge
  emulator/game_library.dart where ROMs, .sav files and states are stored
  ui/emulator_screen.dart    frame loop, rendering, menu
  ui/gamepad.dart            multi-touch on-screen gamepad
native/
  gba_bridge.h / .c          small C API over mGBA (same code for Android and iOS)
  CMakeLists.txt             builds mGBA (GBA core only) + libgbabridge
  test/bridge_smoke_test.c   desktop test of the bridge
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

## 3. Run it

```bash
python3 tools/make_test_rom.py test.gba    # then copy test.gba to the phone
flutter run --release                       # use release for real speed
```

Import `test.gba`: the screen is **red**, and turns **green while you hold A**. That proves the core, rendering and touch input are connected. Then try a game you own.

Use `--release` (or `--profile`) when judging speed. Debug builds of Dart are much slower.

## Test the bridge on your computer (Linux/macOS)

```bash
cmake -S native -B build/native -DGBA_BRIDGE_TESTS=ON -DCMAKE_BUILD_TYPE=Release
cmake --build build/native
python3 tools/make_test_rom.py build/test.gba
./build/native/bridge_smoke_test build/test.gba build
```

It checks ROM loading, the header title, video output, the A button, audio output, and that save states rewind the game. Expected last line: `all checks passed`.

## What's verified and what isn't yet

- **Verified:** the C bridge and CMake build against mGBA on Linux; the smoke test passes all 17 checks.
- **Not compiled yet:** the Dart code and the Android NDK build. Flutter and the NDK weren't available where this was written. Run `flutter analyze` first and fix anything it reports.
- **Battery saves:** wired up (the core writes `.sav` files directly as games save), but the test ROM doesn't save, so check with a real game: save in-game, close the app, reopen.

## Known limits of v0.1 (planned for v0.5)

- **No sound yet.** The bridge already outputs audio (`gba_read_audio`, 32,768 Hz stereo). Playback should go through Oboe in native code for low latency.
- The core runs on the UI isolate. mGBA is fast enough for that, but a native emulation thread (added together with audio) gives steadier timing.
- Fast-forward is a simple 3× multiplier, and its speed depends on the display refresh rate.

## License notes

mGBA is licensed under **MPL-2.0**. You can ship a closed-source app with it, but:

- publish any changes you make to mGBA's own files (keeping it as an unmodified submodule avoids that), and
- show the mGBA copyright notice and license in the app (an About / Licenses screen; Flutter's `showLicensePage` works if you register it with `LicenseRegistry`).

Never bundle ROMs or Nintendo's BIOS. Users import their own files; mGBA's built-in BIOS replacement is used when no BIOS is loaded.
