cmake_minimum_required(VERSION 3.22)
project(anvil_companion C)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

# The shared C files come from the desktop sources and the Meson subprojects. Nothing is copied.
get_filename_component(REPO "${CMAKE_CURRENT_SOURCE_DIR}/../../../../.." ABSOLUTE)
set(SUBPROJECTS "${REPO}/subprojects")
if(NOT EXISTS "${SUBPROJECTS}/tree-sitter/lib/src/lib.c")
  message(FATAL_ERROR "The Meson subprojects are missing. Configure the desktop build first.")
endif()

add_library(tree-sitter STATIC "${SUBPROJECTS}/tree-sitter/lib/src/lib.c")
target_include_directories(tree-sitter
  PUBLIC "${SUBPROJECTS}/tree-sitter/lib/include"
  PRIVATE "${SUBPROJECTS}/tree-sitter/lib/src")
target_compile_definitions(tree-sitter PRIVATE _POSIX_C_SOURCE=200112L _DEFAULT_SOURCE)

# Each grammar has its own copy of tree_sitter/parser.h, so each one builds alone.
set(GRAMMARS)
function(add_grammar name dir)
  file(GLOB sources "${dir}/parser.c" "${dir}/scanner.c")
  add_library(${name} STATIC ${sources})
  target_include_directories(${name} PRIVATE "${dir}")
  target_compile_options(${name} PRIVATE -w)
  set(GRAMMARS ${GRAMMARS} ${name} PARENT_SCOPE)
endfunction()

# languages.c registers every desktop grammar.
add_grammar(ts-c "${SUBPROJECTS}/tree-sitter-c/src")
add_grammar(ts-cpp "${SUBPROJECTS}/tree-sitter-cpp/src")
add_grammar(ts-odin "${SUBPROJECTS}/tree-sitter-odin/src")
add_grammar(ts-kotlin "${SUBPROJECTS}/tree-sitter-kotlin/src")
add_grammar(ts-rust "${SUBPROJECTS}/tree-sitter-rust/src")
add_grammar(ts-javascript "${SUBPROJECTS}/tree-sitter-javascript/src")
add_grammar(ts-typescript "${SUBPROJECTS}/tree-sitter-typescript/typescript/src")
add_grammar(ts-tsx "${SUBPROJECTS}/tree-sitter-typescript/tsx/src")
add_grammar(ts-markdown "${SUBPROJECTS}/tree-sitter-markdown/tree-sitter-markdown/src")
add_grammar(ts-markdown-inline "${SUBPROJECTS}/tree-sitter-markdown/tree-sitter-markdown-inline/src")

# libghostty-vt from the desktop's Ghostty subproject, with its revision and patches, so the phone reads the
# host's snapshots with the same codec. Zig 0.17.0 builds it; `scripts/ensure-zig.sh` installs it. Anvil's patch
# `ghostty-android-libc.patch` links it with libc, so its weak libc stubs do not replace bionic's functions.
# One Zig job keeps the peak memory low enough for a 16 GB PC.
if(DEFINED ENV{ANVIL_ZIG})
  set(ZIG "$ENV{ANVIL_ZIG}")
else()
  file(TO_CMAKE_PATH "$ENV{LOCALAPPDATA}/anvil-build-tools/zig-x86_64-windows-0.17.0/zig.exe" ZIG)
endif()
if(NOT EXISTS "${ZIG}")
  message(FATAL_ERROR "Zig 0.17.0 is missing. Run scripts/ensure-zig.sh, or set ANVIL_ZIG.")
endif()
if(ANDROID_ABI STREQUAL "arm64-v8a")
  set(ZIG_TARGET aarch64-linux-android)
elseif(ANDROID_ABI STREQUAL "x86_64")
  set(ZIG_TARGET x86_64-linux-android)
else()
  message(FATAL_ERROR "No Zig target for ${ANDROID_ABI}")
endif()
set(GHOSTTY "${SUBPROJECTS}/ghostty")
set(GHOSTTY_PREFIX "${CMAKE_CURRENT_BINARY_DIR}/ghostty-vt")
set(GHOSTTY_LIBRARY "${GHOSTTY_PREFIX}/lib/libghostty-vt.a")
add_custom_command(OUTPUT "${GHOSTTY_LIBRARY}"
  COMMAND "${CMAKE_COMMAND}" -E env "ANDROID_NDK_HOME=${ANDROID_NDK}"
    "${ZIG}" build -j1 -Demit-lib-vt=true -Dsimd=false -Doptimize=ReleaseFast "-Dtarget=${ZIG_TARGET}"
    -p "${GHOSTTY_PREFIX}"
  WORKING_DIRECTORY "${GHOSTTY}"
  DEPENDS "${SUBPROJECTS}/.anvil-wrap-state/ghostty" "${SUBPROJECTS}/ghostty.wrap" "${GHOSTTY}/src/build/GhosttyZig.zig"
    "${GHOSTTY}/include/ghostty/vt/terminal.h"
  COMMENT "Building libghostty-vt for ${ANDROID_ABI}"
  VERBATIM)
add_custom_target(ghostty-vt-build DEPENDS "${GHOSTTY_LIBRARY}")
add_library(ghostty-vt STATIC IMPORTED)
set_target_properties(ghostty-vt PROPERTIES IMPORTED_LOCATION "${GHOSTTY_LIBRARY}")
add_dependencies(ghostty-vt ghostty-vt-build)

add_library(anvil_companion SHARED
  machine_frames.c
  markdown_styles.c
  memory_account.c
  terminal_client.c
  "${REPO}/src/machine_frame.c"
  "${REPO}/src/markdown_parser.c"
  "${REPO}/src/markdown_extensions.c"
  "${REPO}/src/treesitter/languages.c"
  "${REPO}/src/treesitter/memory.c"
  "${REPO}/src/treesitter/snapshot.c")
# The sdl folder goes first: it gives the SDL calls of the shared modules without SDL.
target_include_directories(anvil_companion PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/sdl" "${REPO}/src"
  "${GHOSTTY}/include")
target_compile_definitions(anvil_companion PRIVATE GHOSTTY_STATIC)
target_compile_options(anvil_companion PRIVATE -Wall)
target_link_libraries(anvil_companion PRIVATE tree-sitter ${GRAMMARS} ghostty-vt)
