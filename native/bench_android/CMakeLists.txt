# Standalone cross-compile of together_bench for Android (arm64), run via `adb shell`.
# Deliberately minimal: mGBA core (static) + the benchmark only — NO gbabridge/Oboe, so it
# configures outside Gradle (the app's CMakeLists find_package(oboe REQUIRED) needs Gradle's
# prefab). Phase I1 on-device perf measurement for Together netplay; not shipped.
#
#   cmake -S native/bench_android -B build-bench -G Ninja \
#     -DCMAKE_TOOLCHAIN_FILE=<ndk>/build/cmake/android.toolchain.cmake \
#     -DANDROID_ABI=arm64-v8a -DANDROID_PLATFORM=android-24
#   cmake --build build-bench
cmake_minimum_required(VERSION 3.18)
project(togetherbench C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

set(MGBA_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../third_party/mgba")

add_compile_options(-O2)
add_compile_definitions(NDEBUG)

set(LIBMGBA_ONLY ON CACHE BOOL "" FORCE)
set(M_CORE_GBA ON CACHE BOOL "" FORCE)
set(M_CORE_GB OFF CACHE BOOL "" FORCE)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
add_subdirectory("${MGBA_DIR}" mgba EXCLUDE_FROM_ALL)

get_target_property(MGBA_DEFINES mgba COMPILE_DEFINITIONS)
foreach(tgt together_bench together_p2p)
	add_executable(${tgt} "${CMAKE_CURRENT_SOURCE_DIR}/../test/${tgt}.c")
	target_include_directories(${tgt} PRIVATE
		"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
	target_compile_definitions(${tgt} PRIVATE ${MGBA_DEFINES} USE_PTHREADS)
	target_link_libraries(${tgt} PRIVATE mgba)
	if(ANDROID)
		target_link_libraries(${tgt} PRIVATE log)
	endif()
endforeach()

# I2.3b: headless driver over the shipping bridge net path — multi-source (bridge + engine +
# transport), gated on GBA_ENABLE_TOGETHER. Cross-compiled for arm64 + x86-64, run via adb/WSL.
add_executable(together_fingerprint
	"${CMAKE_CURRENT_SOURCE_DIR}/../test/together_fingerprint.c"
	"${CMAKE_CURRENT_SOURCE_DIR}/../gba_together.c")
target_include_directories(together_fingerprint PRIVATE
	"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
target_compile_definitions(together_fingerprint PRIVATE ${MGBA_DEFINES} USE_PTHREADS)
target_link_libraries(together_fingerprint PRIVATE mgba)
if(ANDROID)
	target_link_libraries(together_fingerprint PRIVATE log)
endif()

add_executable(together_bridge_p2p
	"${CMAKE_CURRENT_SOURCE_DIR}/../test/together_bridge_p2p.c"
	"${CMAKE_CURRENT_SOURCE_DIR}/../gba_together_bridge.c"
	"${CMAKE_CURRENT_SOURCE_DIR}/../gba_together.c"
	"${CMAKE_CURRENT_SOURCE_DIR}/../gba_link_net.c"
	"${CMAKE_CURRENT_SOURCE_DIR}/../audio_null.c")
target_include_directories(together_bridge_p2p PRIVATE
	"${MGBA_DIR}/include" "${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
target_compile_definitions(together_bridge_p2p PRIVATE ${MGBA_DEFINES} USE_PTHREADS GBA_ENABLE_TOGETHER HASH_EVERY=5)
target_link_libraries(together_bridge_p2p PRIVATE mgba)
if(ANDROID)
	target_link_libraries(together_bridge_p2p PRIVATE log)
endif()
