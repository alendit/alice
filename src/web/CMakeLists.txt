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
find_package(Python3 REQUIRED COMPONENTS Interpreter)
# Adapt the port's Settings layout at build time, outside the served site.
set(pc_menu "${src}/../paks/pak6_fixes/controls_pc_int.urc")
set(web_menu "${CMAKE_BINARY_DIR}/controls_web.urc")
add_custom_command(OUTPUT "${web_menu}"
    COMMAND ${Python3_EXECUTABLE} "${src}/../tools/web-menu.py" "${pc_menu}" "${web_menu}"
    DEPENDS "${src}/../tools/web-menu.py" "${pc_menu}" VERBATIM)
add_custom_target(browser_menu DEPENDS "${web_menu}")
# The real single-player engine is the main module. The side modules share
# its heap and function table, but keep their C++ registries separate.
file(GLOB engine CONFIGURE_DEPENDS ${src}/qcommon/*.cpp ${src}/qcommon/*.c
    ${src}/common/*.cpp ${src}/renderer/*.cpp ${src}/renderer/*.c)
list(FILTER engine EXCLUDE REGEX "/snd_.*")
add_executable(alice ${engine} ${src}/qcommon/snd_music.c ${src}/fgame/q_math.c
    ${src}/fgame/q_mathsys.c platform.c audio.c raster.cpp scene.c rays.cpp
    ${src}/mac/scene.c ${src}/mac/geometry.cpp)
set_property(TARGET alice PROPERTY CXX_STANDARD 17)
add_dependencies(alice fgame cgame browser_menu)
target_include_directories(alice PRIVATE ${src}/mac)
target_compile_options(alice PRIVATE -fPIC -fwasm-exceptions -sSUPPORT_LONGJMP=wasm)
set_target_properties(alice PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${site}" SUFFIX ".js")
target_link_options(alice PRIVATE -sMAIN_MODULE=2 -fwasm-exceptions -sSUPPORT_LONGJMP=wasm
    -sSTACK_SIZE=4MB -sINITIAL_MEMORY=192MB -sALLOW_MEMORY_GROWTH -sMODULARIZE
    -sEXPORT_NAME=AliceGame -sENVIRONMENT=worker -lidbfs.js
    --no-entry -sEXPORTED_RUNTIME_METHODS=FS,IDBFS,HEAPU8
    "SHELL:--embed-file ${src}/../paks/pak6_fixes/default_pc.cfg@/game/base/default_pc.cfg"
    "SHELL:--embed-file ${web_menu}@/game/base/controls_pc_int.urc"
    $<TARGET_FILE:fgame> $<TARGET_FILE:cgame>)
set_property(TARGET alice APPEND PROPERTY LINK_DEPENDS $<TARGET_FILE:fgame> $<TARGET_FILE:cgame>
    ${src}/../paks/pak6_fixes/default_pc.cfg "${web_menu}")
foreach(module fgame cgame)
    add_custom_command(TARGET alice POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different
        $<TARGET_FILE:${module}> "${site}/${module}.wasm" VERBATIM)
endforeach()

# The material worker operates on a single local image at a time. Generate
# the shared classification table using only the Python standard library.
add_custom_command(OUTPUT "${site}/profiles.js"
    COMMAND ${Python3_EXECUTABLE} "${src}/../tools/web-profiles.py" "${site}/profiles.js"
    DEPENDS "${src}/../tools/web-profiles.py" "${src}/../tools/surface_profiles.py"
            "${src}/../tools/relief_campaign.py" VERBATIM)
add_custom_target(profiles DEPENDS "${site}/profiles.js")
add_executable(intrinsic intrinsic.cpp)
set_property(TARGET intrinsic PROPERTY CXX_STANDARD 17)
set_target_properties(intrinsic PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${site}" SUFFIX ".js")
target_link_options(intrinsic PRIVATE --no-entry -sMODULARIZE -sEXPORT_NAME=SurfaceBuilder
    -sENVIRONMENT=worker -sALLOW_MEMORY_GROWTH -sMAXIMUM_MEMORY=64MB
    -sEXPORTED_FUNCTIONS=_malloc,_free -sEXPORTED_RUNTIME_METHODS=HEAPU8)

# Use the engine's ZIP reader for the optional outer archive.
add_executable(paks archives.c unzip_compat.c ${src}/qcommon/unzip.c)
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
        "-Dpython=${Python3_EXECUTABLE}" -P "${CMAKE_CURRENT_SOURCE_DIR}/index.cmake"
    DEPENDS paks alice profiles intrinsic VERBATIM)
