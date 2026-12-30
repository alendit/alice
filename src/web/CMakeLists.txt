cmake_minimum_required(VERSION 3.22)
project(AliceWeb LANGUAGES C CXX)
if(NOT EMSCRIPTEN)
    message(FATAL_ERROR "Configure with emcmake cmake -S src/web -B build/web")
endif()
set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 14)
get_filename_component(src "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
include_directories(${src} ${src}/cgame ${src}/common ${src}/fgame ${src}/qcommon ${src}/renderer)
add_compile_options(-include ${src}/mac/portable.h -fms-extensions -fno-strict-aliasing
    -Wno-writable-strings -Wno-deprecated-non-prototype $<$<COMPILE_LANGUAGE:CXX>:-fno-operator-names>)

# Keep each module's event queues, class tables and inline definitions private.
set(shared ${src}/qcommon/q_shared.c)
foreach(name script class listener str container)
    list(APPEND shared ${src}/common/${name}.cpp)
endforeach()
function(game_module target kind entry)
    file(GLOB files CONFIGURE_DEPENDS ${src}/${target}/*.cpp ${src}/${target}/*.c)
    add_executable(${target} ${files} ${shared} ${ARGN})
    target_compile_definitions(${target} PRIVATE ${kind}_DLL)
    target_compile_options(${target} PRIVATE -fPIC -fvisibility=hidden -fwasm-exceptions)
    target_link_options(${target} PRIVATE -sSIDE_MODULE=2 -fwasm-exceptions -Wl,--export=${entry})
    set_target_properties(${target} PROPERTIES SUFFIX ".wasm")
endfunction()
game_module(fgame GAME GetGameAPI)
game_module(cgame CGAME GetCGameAPI ${src}/fgame/q_math.c ${src}/fgame/q_mathsys.c
    ${src}/fgame/bg_misc.c ${src}/fgame/bg_pmove.c)

add_executable(module_check module_check.c)
set_target_properties(module_check PROPERTIES LINKER_LANGUAGE CXX)
add_dependencies(module_check fgame cgame)
target_link_options(module_check PRIVATE -sMAIN_MODULE=2 -fwasm-exceptions -sALLOW_MEMORY_GROWTH=1
    -sASSERTIONS=1 $<TARGET_FILE:fgame> $<TARGET_FILE:cgame>)
set_property(TARGET module_check APPEND PROPERTY LINK_DEPENDS $<TARGET_FILE:fgame> $<TARGET_FILE:cgame>)

# Only build/web/site is served. Never copy a game folder into the site.
set(site "${CMAKE_BINARY_DIR}/site")
# The real single-player engine is the main module. The side modules share
# its heap and function table, but keep their C++ registries separate.
file(GLOB engine CONFIGURE_DEPENDS ${src}/qcommon/*.cpp ${src}/qcommon/*.c
    ${src}/common/*.cpp ${src}/renderer/*.cpp ${src}/renderer/*.c)
list(FILTER engine EXCLUDE REGEX "/snd_.*")
add_executable(alice ${engine} ${src}/qcommon/snd_music.c ${src}/fgame/q_math.c
    ${src}/fgame/q_mathsys.c platform.c audio.c raster.cpp scene.c rays.cpp)
add_dependencies(alice fgame cgame)
target_include_directories(alice PRIVATE ${src}/mac)
target_compile_options(alice PRIVATE -fPIC -fwasm-exceptions -sSUPPORT_LONGJMP=wasm)
set_target_properties(alice PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${site}" SUFFIX ".js")
target_link_options(alice PRIVATE -sMAIN_MODULE=2 -fwasm-exceptions -sSUPPORT_LONGJMP=wasm
    -sSTACK_SIZE=4MB -sINITIAL_MEMORY=192MB -sALLOW_MEMORY_GROWTH -sMODULARIZE
    -sEXPORT_NAME=AliceGame -sENVIRONMENT=worker -lidbfs.js
    --no-entry -sEXPORTED_RUNTIME_METHODS=FS,IDBFS,HEAPU8
    # Only the port's PC binding and control definitions, no game assets.
    "SHELL:--embed-file ${src}/../paks/pak6_fixes/default_pc.cfg@/game/base/default_pc.cfg"
    "SHELL:--embed-file ${src}/../paks/pak7_extra/controls_pc_int.urc@/game/base/controls_pc_int.urc"
    $<TARGET_FILE:fgame> $<TARGET_FILE:cgame>)
set_property(TARGET alice APPEND PROPERTY LINK_DEPENDS $<TARGET_FILE:fgame> $<TARGET_FILE:cgame>
    ${src}/../paks/pak6_fixes/default_pc.cfg ${src}/../paks/pak7_extra/controls_pc_int.urc)
foreach(module fgame cgame)
    add_custom_command(TARGET alice POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different
        $<TARGET_FILE:${module}> "${site}/${module}.wasm" VERBATIM)
endforeach()

# Build only the public-domain C reader/decoders from Igor Pavlov's SDK.
# Pinned build-time dependency; the browser never contacts a CDN.
include(FetchContent)
if(POLICY CMP0135)
    cmake_policy(SET CMP0135 NEW)
endif()
FetchContent_Declare(sevenzip
    URL https://github.com/ip7z/7zip/releases/download/26.06/7z2606-src.tar.xz
    URL_HASH SHA256=a4e374c8f864f51df48c2cfd0e1413ec3b2ea030deae852d6a655402ebb61ac4
    SOURCE_SUBDIR C)
FetchContent_MakeAvailable(sevenzip)
set(sdk ${sevenzip_SOURCE_DIR}/C)
add_library(sevenzip_reader STATIC ${sdk}/7zArcIn.c ${sdk}/7zBuf.c ${sdk}/7zCrc.c
    ${sdk}/7zCrcOpt.c ${sdk}/7zDec.c ${sdk}/7zStream.c ${sdk}/Bcj2.c ${sdk}/CpuArch.c
    ${sdk}/LzmaDec.c ${sdk}/Lzma2Dec.c)
target_compile_definitions(sevenzip_reader PRIVATE Z7_EXTRACT_ONLY Z7_NO_METHODS_FILTERS)
target_include_directories(sevenzip_reader PUBLIC ${sdk})

add_executable(paks archives.c unzip_compat.c ${src}/qcommon/unzip.c)
target_link_libraries(paks PRIVATE sevenzip_reader)
set_target_properties(paks PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${site}" SUFFIX ".js")
target_link_options(paks PRIVATE -sMODULARIZE -sEXPORT_NAME=AlicePaks
    -sENVIRONMENT=worker -sALLOW_MEMORY_GROWTH -sMAXIMUM_MEMORY=320MB -sEXPORTED_FUNCTIONS=_malloc
    -sEXPORTED_RUNTIME_METHODS=FS,HEAPU8)

# The site contains only the game runtime, shaders, model and license.
# Generate the page last so its cache key covers the actual JS/WASM binaries.
set(ALICE_SOURCE_REVISION "main" CACHE STRING "Branch or commit for the source link")
if(NOT ALICE_SOURCE_REVISION MATCHES "^[a-zA-Z0-9._-]+$")
    message(FATAL_ERROR "Invalid source revision")
endif()
configure_file("${src}/../COPYING.txt" "${site}/COPYING.txt" COPYONLY)
add_custom_target(site_index ALL
    COMMAND ${CMAKE_COMMAND} "-Dsite=${site}" "-Dsource_ref=${ALICE_SOURCE_REVISION}"
        -P "${CMAKE_CURRENT_SOURCE_DIR}/index.cmake"
    DEPENDS paks alice VERBATIM)
