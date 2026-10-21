# Builds libgbabridge: mGBA's GBA core (static) + the gba_bridge C API (shared).
#
# Used by:
#   - Android: android/app/build.gradle.kts -> externalNativeBuild { cmake { path = "../../native/CMakeLists.txt" } }
#   - Desktop: cmake -S native -B build -DGBA_BRIDGE_TESTS=ON   (smoke test, see native/test/README.md)
#   - iOS (v1.5): same sources, built as a static library / XCFramework

cmake_minimum_required(VERSION 3.18)
project(gbabridge C)

option(GBA_BRIDGE_TESTS "Build the desktop smoke test" OFF)

set(MGBA_DIR "${CMAKE_CURRENT_SOURCE_DIR}/third_party/mgba")
if(NOT EXISTS "${MGBA_DIR}/CMakeLists.txt")
	message(FATAL_ERROR "mGBA not found at ${MGBA_DIR}. Run: git submodule update --init --recursive")
endif()

# mGBA as a lean static library: GBA core only, no frontends or optional deps.
set(LIBMGBA_ONLY ON CACHE BOOL "" FORCE)
set(M_CORE_GBA ON CACHE BOOL "" FORCE)
set(M_CORE_GB OFF CACHE BOOL "" FORCE)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
add_subdirectory("${MGBA_DIR}" mgba EXCLUDE_FROM_ALL)

add_library(gbabridge SHARED gba_bridge.c)
target_include_directories(gbabridge PRIVATE
	"${MGBA_DIR}/include"
	"${CMAKE_CURRENT_BINARY_DIR}/mgba/include")
target_link_libraries(gbabridge PRIVATE mgba)
# mGBA's headers expose parts of the API (e.g. VFileOpen) only under the same
# feature defines the library was built with, so the bridge reuses them.
get_target_property(MGBA_DEFINES mgba COMPILE_DEFINITIONS)
target_compile_definitions(gbabridge PRIVATE ${MGBA_DEFINES})
# A missing declaration silently truncates 64-bit pointers in C; make it fatal.
target_compile_options(gbabridge PRIVATE -Werror=implicit-function-declaration -Werror=int-conversion)
set_target_properties(gbabridge PROPERTIES C_VISIBILITY_PRESET hidden)
if(NOT APPLE)
	# Export only the gba_* API, not every symbol of the static mGBA library.
	target_link_options(gbabridge PRIVATE "-Wl,--exclude-libs,ALL")
endif()

if(ANDROID)
	# 16 KB page alignment, required for new Play Store uploads on Android 15+.
	target_link_options(gbabridge PRIVATE "-Wl,-z,max-page-size=16384")
	target_link_libraries(gbabridge PRIVATE log)
endif()

if(GBA_BRIDGE_TESTS)
	add_executable(bridge_smoke_test test/bridge_smoke_test.c)
	target_link_libraries(bridge_smoke_test PRIVATE gbabridge)
endif()
