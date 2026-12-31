// Run with Node, no browser or game files. Treat the deploy directory as a
// closed set: a stray game pack, local save or symlink must stop publication.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { Script } = require('node:vm');

const files = new Set([
  'index.html', 'COPYING.txt', 'app.js', 'game.js', 'audio.js', 'files.js', 'gpu.js',
  'scene.wgsl', 'direct.wgsl', 'paint.wgsl', 'primary.wgsl', 'lens.wgsl',
  'materials.js', 'profiles.js', 'intrinsic.js', 'intrinsic.wasm',
  'ultra.js', 'stages.wgsl', 'lighting.wgsl', 'resolve.wgsl', 'reconstruct.wgsl', 'sr.bin',
  'alice.js', 'alice.wasm', 'cgame.wasm', 'fgame.wasm', 'paks.js', 'paks.wasm',
]);

function checkSite(site) {
  assert(fs.lstatSync(site).isDirectory(), 'Expected a real site directory');
  assert.deepEqual(new Set(fs.readdirSync(site)), files, 'Unexpected or missing site files');
  let bytes = 0;
  for (const name of files) {
    const file = path.join(site, name);
    const stat = fs.lstatSync(file);
    assert(stat.isFile() && stat.size, `Expected a non-empty regular file: ${name}`);
    bytes += stat.size;
    if (name.endsWith('.wasm')) assert(WebAssembly.validate(fs.readFileSync(file)), name);
    if (name.endsWith('.js')) new Script(fs.readFileSync(file, 'utf8'), {filename: name});
  }
  const html = fs.readFileSync(path.join(site, 'index.html'), 'utf8');
  assert(!html.includes('@revision@') && !html.includes('@source_ref@'), 'Unexpanded page template');
  assert.match(html, /\bBuild [0-9]{12}\b/, 'Missing build number');
  const base = new URL('https://example.invalid/alice/');
  for (const [, src] of html.matchAll(/<script\b[^>]*\bsrc="([^"]+)"/g)) {
    const url = new URL(src, base);
    assert(url.href.startsWith(base.href) && files.has(url.pathname.slice(base.pathname.length)), src);
  }
  console.log(`Site OK: ${files.size} files, ${(bytes / 1048576).toFixed(2)} MiB before compression`);
}

if (require.main === module) checkSite(process.argv[2] || path.resolve(__dirname, '../../build/web/site'));
module.exports = { files, checkSite };
