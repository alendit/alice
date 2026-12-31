# Keep the loader, worker, shaders and WASM on one revision across deployments.
# Copy these files on every build (only when changed), not just on configure.
set(runtime app.js files.js audio.js game.js gpu.js ultra.js materials.js
    stages.wgsl scene.wgsl direct.wgsl paint.wgsl primary.wgsl lens.wgsl lighting.wgsl resolve.wgsl reconstruct.wgsl sr.bin)
foreach(file IN LISTS runtime)
    configure_file("${CMAKE_CURRENT_LIST_DIR}/${file}" "${site}/${file}" COPYONLY)
endforeach()
file(SHA256 "${CMAKE_CURRENT_LIST_DIR}/index.html" hashes)
foreach(file ${runtime} alice.js alice.wasm fgame.wasm cgame.wasm paks.js paks.wasm profiles.js intrinsic.js intrinsic.wasm)
    file(SHA256 "${site}/${file}" hash)
    string(APPEND hashes "${hash}")
endforeach()
string(SHA256 revision "${hashes}")
string(SUBSTRING "${revision}" 0 16 revision)
configure_file("${CMAKE_CURRENT_LIST_DIR}/index.html" "${site}/index.html" @ONLY)
