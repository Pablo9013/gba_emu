# Builds libgbabridge: mGBA's GBA core (static) + the gba_bridge C API (shared).
#
# Used by:
#   - Android: android/app/build.gradle.kts -> externalNativeBuild { cmake { path = "../../native/CMakeLists.txt" } }
#   - Desktop: cmake -S native -B build -DGBA_BRIDGE_TESTS=ON   (smoke test, see native/test/README.md)
#   - iOS (v1.5): same sources, built as a static library / XCFramework
#
# C++ is enabled for the Oboe audio backend (Android). The public bridge API
# stays plain C (gba_bridge.h); C++ never leaks into it.

cmake_minimum_required(VERSION 3.18)
project(gbabridge C CXX)

set(CMAKE_C_STANDARD 11)        # stdatomic.h, _Atomic
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 17)      # Oboe
set(CMAKE_CXX_STANDARD_REQUIRED ON)

option(GBA_BRIDGE_TESTS "Build the desktop smoke test" OFF)

# v2.1 rollback netcode is SHELVED (see docs/link-protocol.md §13.9) and must never
# ship. It is compiled into libgbabridge ONLY when this is ON — OFF by default, so
# release/production builds (Android, iOS) omit the speculative run path entirely and
# gba_link_net_set_rollback becomes a hard no-op. The desktop test suite forces it on
# so the quarantined rollback tests can still build + run.
option(GBA_ENABLE_ROLLBACK "Compile the shelved v2.1 rollback netcode (debug/test only)" OFF)
if(GBA_BRIDGE_TESTS)
	set(GBA_ENABLE_ROLLBACK ON)
endif()

# v2.2 "Together" input-layer netplay (docs §16-17): the engine (gba_together.c) is compiled
# into libgbabridge ONLY when this is ON — OFF by default so release omits it. The bridge
# wrapper (gba_together_bridge.c) is always compiled, but becomes FFI stubs when OFF so the
# symbols still resolve. Desktop tests force it on.
option(GBA_ENABLE_TOGETHER "Compile the v2.2 Together netplay engine (debug/test only)" OFF)
if(GBA_BRIDGE_TESTS)
	set(GBA_ENABLE_TOGETHER ON)
endif()
if(GBA_ENABLE_TOGETHER)
	set(GBA_TOGETHER_SRC gba_together.c)
endif()

set(MGBA_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/mgba")
if(NOT EXISTS "${MGBA_DIR}/CMakeLists.txt")
	message(FATAL_ERROR "mGBA not found at ${MGBA_DIR}. Run: git submodule update --init --recursive")
endif()

# Always optimise the emulator core + bridge, even in Debug / unspecified
# builds — an unoptimised mGBA can't reach full GBA speed on a mid-range phone.
# (Release builds already get -O2+; this only lifts Debug, and applies to every
# target defined below, including the mGBA subdirectory.)
if(NOT CMAKE_BUILD_TYPE STREQUAL "Release" AND NOT CMAKE_BUILD_TYPE STREQUAL "RelWithDebInfo")
	add_compile_options(-O2)
	add_compile_definitions(NDEBUG)
endif()

# mGBA as a lean static library: GBA core only, no frontends or optional deps.
set(LIBMGBA_ONLY ON CACHE BOOL "" FORCE)
set(M_CORE_GBA ON CACHE BOOL "" FORCE)
set(M_CORE_GB OFF CACHE BOOL "" FORCE)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
add_subdirectory("${MGBA_DIR}" mgba EXCLUDE_FROM_ALL)

# Audio backend: Oboe on Android, a silent virtual backend everywhere else.
if(ANDROID)
	set(GBA_AUDIO_SRC audio_android.cpp)
else()
	set(GBA_AUDIO_SRC audio_null.c)
endif()

# Network link cable (v2.0 M2): POSIX sockets only, so skip it on Windows.
if(NOT WIN32)
	set(GBA_LINK_SRC gba_link_net.c)
endif()

# Bluetooth RFCOMM JNI bridge (v2.0 BT1): Android only (needs the NDK's jni.h). Bridges
# the Kotlin RFCOMM pump to the native byte-ring transport in gba_link_net.c.
if(ANDROID)
	set(GBA_BT_SRC gba_bt_jni.c)
endif()

add_library(gbabridge SHARED gba_bridge.c rollback.c gba_together_bridge.c
	${GBA_AUDIO_SRC} ${GBA_LINK_SRC} ${GBA_BT_SRC} ${GBA_TOGETHER_SRC})
target_include_directories(gbabridge PRIVATE
	"${MGBA_DIR}/include"
	"${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
target_link_libraries(gbabridge PRIVATE mgba)

# Gate the shelved rollback run path at compile time (see the option above).
if(GBA_ENABLE_ROLLBACK)
	target_compile_definitions(gbabridge PRIVATE GBA_ROLLBACK_ENABLED)
endif()
if(GBA_ENABLE_TOGETHER)
	target_compile_definitions(gbabridge PRIVATE GBA_ENABLE_TOGETHER)
endif()

# pthreads for the emulation thread (no-op on Android, -pthread on Linux).
find_package(Threads REQUIRED)
target_link_libraries(gbabridge PRIVATE Threads::Threads)

# mGBA's headers expose parts of the API (e.g. VFileOpen) only under the same
# feature defines the library was built with, so the bridge reuses them.
get_target_property(MGBA_DEFINES mgba COMPILE_DEFINITIONS)
target_compile_definitions(gbabridge PRIVATE ${MGBA_DEFINES})
# mGBA enables threading with add_definitions(-DUSE_PTHREADS) (see its
# CMakeLists.txt) — a DIRECTORY-scoped define that the get_target_property above
# does NOT capture. Without it, <mgba-util/threading.h> falls back to
# DISABLE_THREADING here, so `Mutex` is `void*` (8B) in the bridge but
# `pthread_mutex_t` (40B) inside libmgba. Any mGBA struct holding a Mutex (e.g.
# the SIO lockstep coordinator) then has a different sizeof on each side — an ABI
# mismatch that corrupts the heap. Match mGBA on every pthreads platform we ship.
if(NOT WIN32)
	target_compile_definitions(gbabridge PRIVATE USE_PTHREADS)
endif()
# On Linux mGBA also adds -D_GNU_SOURCE (needed so <pthread.h> declares
# pthread_setname_np, which posix/threading.h uses). It does NOT on Android
# (bionic declares it unconditionally), so scope this to Linux to match exactly.
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
	target_compile_definitions(gbabridge PRIVATE _GNU_SOURCE)
endif()
# A missing declaration silently truncates 64-bit pointers in C; make it fatal.
# (C-only flags — guard so they are not passed to the C++ backend.)
target_compile_options(gbabridge PRIVATE
	$<$<COMPILE_LANGUAGE:C>:-Werror=implicit-function-declaration>
	$<$<COMPILE_LANGUAGE:C>:-Werror=int-conversion>)
set_target_properties(gbabridge PROPERTIES
	C_VISIBILITY_PRESET hidden
	CXX_VISIBILITY_PRESET hidden)
if(NOT APPLE)
	# Export only the gba_* API, not every symbol of the static mGBA library.
	target_link_options(gbabridge PRIVATE "-Wl,--exclude-libs,ALL")
endif()

if(ANDROID)
	# 16 KB page alignment, required for new Play Store uploads on Android 15+.
	target_link_options(gbabridge PRIVATE "-Wl,-z,max-page-size=16384")
	target_link_libraries(gbabridge PRIVATE log)
	# Oboe, delivered as an AAR prefab (see android/app/build.gradle.kts).
	find_package(oboe REQUIRED CONFIG)
	target_link_libraries(gbabridge PRIVATE oboe::oboe)
endif()

if(GBA_BRIDGE_TESTS)
	add_executable(bridge_smoke_test test/bridge_smoke_test.c)
	target_link_libraries(bridge_smoke_test PRIVATE gbabridge Threads::Threads)
	add_executable(bridge_timing_test test/timing_test.c)
	target_link_libraries(bridge_timing_test PRIVATE gbabridge Threads::Threads)
	add_executable(link_test test/link_test.c)
	target_link_libraries(link_test PRIVATE gbabridge Threads::Threads)
	# v2.1 rollback feasibility: snapshot+resim determinism (uses the mGBA core API
	# directly, so it needs mgba's headers + link, unlike the bridge-API tests).
	add_executable(determinism_test test/determinism_test.c)
	target_include_directories(determinism_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(determinism_test PRIVATE ${MGBA_DEFINES})
	target_link_libraries(determinism_test PRIVATE mgba gbabridge Threads::Threads)
	# v2.1 M1 rollback engine + its desktop test (also direct mGBA core API).
	add_executable(rollback_test test/rollback_test.c rollback.c)
	target_include_directories(rollback_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(rollback_test PRIVATE ${MGBA_DEFINES})
	target_link_libraries(rollback_test PRIVATE mgba Threads::Threads)
	# v2.1 M2 two-peer rollback over a desktop delay/jitter transport.
	add_executable(net_rollback_test test/net_rollback_test.c rollback.c)
	target_include_directories(net_rollback_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(net_rollback_test PRIVATE ${MGBA_DEFINES})
	target_link_libraries(net_rollback_test PRIVATE mgba Threads::Threads)
	# v2.2 Together netplay (spike/together-netplay): linked-pair snapshot/restore/resim
	# bit-identical — the make-or-break run_linked_frame primitive. Direct mGBA core +
	# lockstep API, threaded.
	add_executable(together_test test/together_test.c)
	target_include_directories(together_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_test PRIVATE ${MGBA_DEFINES})
	# This test uses mGBA's lockstep COORDINATOR directly, which embeds a Mutex. Match
	# mGBA's directory-scoped USE_PTHREADS / _GNU_SOURCE (not captured by the property
	# above) or Mutex is 8B here vs 40B in libmgba — an ABI mismatch that corrupts the
	# heap (see the gbabridge target's note).
	if(NOT WIN32)
		target_compile_definitions(together_test PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_test PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_test PRIVATE mgba Threads::Threads)
	# Together steps 2+3: input rollback over run_linked_frame + two-peer gate.
	add_executable(together_net_test test/together_net_test.c)
	target_include_directories(together_net_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_net_test PRIVATE ${MGBA_DEFINES})
	if(NOT WIN32)
		target_compile_definitions(together_net_test PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_net_test PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_net_test PRIVATE mgba Threads::Threads)
	# Together Phase I1: on-device perf benchmark (cross-compiled for arm64, run via adb).
	add_executable(together_bench test/together_bench.c)
	target_include_directories(together_bench PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_bench PRIVATE ${MGBA_DEFINES})
	if(NOT WIN32)
		target_compile_definitions(together_bench PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_bench PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_bench PRIVATE mgba Threads::Threads)
	# Together Phase I1 final: two-peer P2P over TCP (real Wi-Fi), cross-peer bit-identical.
	add_executable(together_p2p test/together_p2p.c)
	target_include_directories(together_p2p PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_p2p PRIVATE ${MGBA_DEFINES})
	if(NOT WIN32)
		target_compile_definitions(together_p2p PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_p2p PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_p2p PRIVATE mgba Threads::Threads)
	# I2.1: the production Together engine module + its two-peer desktop test.
	add_executable(together_engine_test test/together_engine_test.c gba_together.c)
	target_include_directories(together_engine_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_engine_test PRIVATE ${MGBA_DEFINES})
	if(NOT WIN32)
		target_compile_definitions(together_engine_test PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_engine_test PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_engine_test PRIVATE mgba Threads::Threads)
	# Targeted regression (2026-12-18): the RTC wall-clock race found on a real two-device run.
	add_executable(together_rtc_race_test test/together_rtc_race_test.c gba_together.c)
	target_include_directories(together_rtc_race_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_rtc_race_test PRIVATE ${MGBA_DEFINES})
	if(NOT WIN32)
		target_compile_definitions(together_rtc_race_test PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_rtc_race_test PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_rtc_race_test PRIVATE mgba Threads::Threads)
	# Diagnostic (2026-12-25): compare a speculating+rollback engine against a non-speculative
	# reference to localize the input-dependent-transfer rollback desync (keylinkdata ROM).
	add_executable(together_rollback_ref_test test/together_rollback_ref_test.c gba_together.c)
	target_include_directories(together_rollback_ref_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_rollback_ref_test PRIVATE ${MGBA_DEFINES})
	if(NOT WIN32)
		target_compile_definitions(together_rollback_ref_test PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_rollback_ref_test PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_rollback_ref_test PRIVATE mgba Threads::Threads)
	# Regression (2026-12-18): a REAL two-different-ROM pair (every other test used one ROM
	# for both slots), matching the live two-device scenario exactly.
	add_executable(together_pair_test test/together_pair_test.c gba_together.c)
	target_include_directories(together_pair_test PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(together_pair_test PRIVATE ${MGBA_DEFINES})
	if(NOT WIN32)
		target_compile_definitions(together_pair_test PRIVATE USE_PTHREADS)
	endif()
	if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
		target_compile_definitions(together_pair_test PRIVATE _GNU_SOURCE)
	endif()
	target_link_libraries(together_pair_test PRIVATE mgba Threads::Threads)
	if(NOT WIN32)
		add_executable(net_link_test test/net_link_test.c)
		target_link_libraries(net_link_test PRIVATE gbabridge Threads::Threads)
		# BT1 item 2: the link protocol over the generic byte-ring transport at BT-like
		# latency. Compiles gba_link_net.c directly (its BT1 internals aren't exported
		# from libgbabridge); no mGBA dependency.
		add_executable(bt_transport_test test/bt_transport_test.c gba_link_net.c)
		target_link_libraries(bt_transport_test PRIVATE Threads::Threads)
		# I2.3: the Together engine driven over the REAL Wi-Fi transport (GbaNetLink).
		# Compiles both the engine and the transport directly (the transport's symbols
		# aren't exported from libgbabridge). Sockets => POSIX only.
		add_executable(together_net_engine_test test/together_net_engine_test.c gba_together.c gba_link_net.c)
		target_include_directories(together_net_engine_test PRIVATE
			"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
		target_compile_definitions(together_net_engine_test PRIVATE ${MGBA_DEFINES})
		target_compile_definitions(together_net_engine_test PRIVATE USE_PTHREADS)
		if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
			target_compile_definitions(together_net_engine_test PRIVATE _GNU_SOURCE)
		endif()
		target_link_libraries(together_net_engine_test PRIVATE mgba Threads::Threads)
		# I2.3b: headless two-endpoint driver over the SHIPPING bridge path (start_net).
		# Compiles the bridge + engine + transport directly with GBA_ENABLE_TOGETHER.
		add_executable(together_bridge_p2p test/together_bridge_p2p.c
			gba_together_bridge.c gba_together.c gba_link_net.c)
		target_include_directories(together_bridge_p2p PRIVATE
			"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
		target_compile_definitions(together_bridge_p2p PRIVATE ${MGBA_DEFINES} GBA_ENABLE_TOGETHER USE_PTHREADS)
		if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
			target_compile_definitions(together_bridge_p2p PRIVATE _GNU_SOURCE)
		endif()
		target_link_libraries(together_bridge_p2p PRIVATE mgba Threads::Threads)
	endif()
endif()
