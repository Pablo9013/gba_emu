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
