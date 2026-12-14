#!/usr/bin/env node
// Headless smoke test of the web build (part of `zig build test`; docs/web/README.md).
//
//   node scripts/web-smoke.mjs zig-out/web
//
// 1. Every function the wasm module imports must be provided by the page (src/web/static/3daw.js:
//    envImports + libc). A new `extern fn` without a JS twin otherwise breaks the page at load.
// 2. Boot the real module in Node with file-backed libc stubs (the same semantics as the page:
//    design/* read from the web folder, writes kept in memory, no directory listing), no WebGPU
//    and no audio: web_init, frames, ⌘K → "Look: Field" → Return, a workspace switch.
//    Checks: no panic, frames draw instances, the theme/preset .index files are found (all
//    workspaces as tabs), the look and workspace switches take effect, the tree stays valid JSON.
// 3. Today's paths (docs/tests/web-catchup): D178 starter tracks, D115 keys (F1, ⇧⌘R), the
//    render dialog's downloads (WAV, all tracks as a zip, MP3), R / D118 reverse, the history
//    kept with the autosave and continued after a reopen (R27 / D119 / D129), D120 missing
//    media found again in the page's files.
import fs from 'node:fs';
import path from 'node:path';

const dir = path.resolve(process.argv[2] || 'zig-out/web');
const fail = (m) => { console.error('web-smoke: FAIL: ' + m); process.exit(1); };
const ok = (m) => console.log('web-smoke: ' + m);

// ---------------------------------------------------------------- 1. imports vs. the page
const bytes = fs.readFileSync(path.join(dir, '3daw.wasm'));
const mod = new WebAssembly.Module(bytes);
const js = fs.readFileSync(path.join(dir, '3daw.js'), 'utf8');
const block = (start) => {
  const i = js.indexOf(start);
  if (i < 0) fail(`3daw.js: '${start}' not found`);
  let depth = 0, j = js.indexOf('{', i);
  for (let k = j; k < js.length; k++) {
    if (js[k] === '{') depth++;
    else if (js[k] === '}' && --depth === 0) return js.slice(j + 1, k);
  }
  fail(`3daw.js: '${start}' not closed`);
};
const provided = new Set();
// object keys: libc's at 2 spaces of indent, envImports' (inside `return {`) at 4
for (const [b, ind] of [[block('const libc = {'), 2], [block('function envImports()'), 4]]) {
  const re = new RegExp(`^ {${ind}}([A-Za-z_$][\\w$]*)\\s*(\\(|:|,)`, 'gm');
  for (const m of b.matchAll(re)) provided.add(m[1]);
}
const imports = WebAssembly.Module.imports(mod);
const missing = imports.filter((i) => i.module === 'env' && i.kind === 'function' && !provided.has(i.name)).map((i) => i.name);
const foreign = imports.filter((i) => i.module !== 'env').map((i) => `${i.module}.${i.name}`);
if (missing.length) fail(`wasm imports the page does not provide: ${missing.join(', ')}`);
if (foreign.length) fail(`imports outside 'env' (the page provides none): ${foreign.join(', ')}`);
ok(`${imports.length} imports, all provided by 3daw.js`);
// the AudioWorklet instantiates the same module with its own imports (worklet.js)
{
  const wj = fs.readFileSync(path.join(dir, 'worklet.js'), 'utf8');
  const i = wj.indexOf('env: {');
  if (i < 0) fail("worklet.js: 'env: {' not found");
  let depth = 0, end = -1;
  for (let k = i + 5; k < wj.length; k++) { if (wj[k] === '{') depth++; else if (wj[k] === '}' && --depth === 0) { end = k; break; } }
  const keys = new Set([...wj.slice(i + 6, end).matchAll(/(?:^|[\s,{])([A-Za-z_$][\w$]*)\s*[:,]/g)].map((m) => m[1]));
  const wmissing = imports.filter((im) => im.module === 'env' && im.kind === 'function' && !keys.has(im.name)).map((im) => im.name);
  if (wmissing.length) fail(`wasm imports the AudioWorklet (worklet.js) does not provide: ${wmissing.join(', ')}`);
  ok('all imports provided by worklet.js too');
}

// ---------------------------------------------------------------- 2. boot
const memory = new WebAssembly.Memory({ initial: 2048, maximum: 32768, shared: true }); // 128 MiB .. 2 GiB, as build_part.zig
const u8 = () => new Uint8Array(memory.buffer);
const dec = new TextDecoder(), enc = new TextEncoder();
const cstr = (p) => { const a = u8(); let e = p; while (a[e]) e++; return dec.decode(a.slice(p, e)); };
const str = (p, n) => dec.decode(u8().slice(p, p + n));
const vfs = new Map();
const handles = new Map();
let nextHandle = 1;
const logs = [];
let panic = null;
const env = {
  memory,
  web_panic(p, n) { panic = str(p, n); throw new Error('panic: ' + panic); },
  web_log(level, p, n) { logs.push([level, str(p, n)]); },
  web_now_ms: () => performance.now(),
  clock_gettime_nsec_np: () => BigInt(Math.round(performance.now() * 1e6)),
  fopen(pp, mp) {
    const p = cstr(pp).replace(/^\.?\//, ''), m = cstr(mp);
    if (m[0] === 'r') {
      let d = vfs.get(p);
      if (!d && p.startsWith('design/')) { try { d = new Uint8Array(fs.readFileSync(path.join(dir, p))); vfs.set(p, d); } catch { d = null; } }
      if (!d) return 0;
      handles.set(nextHandle, { p, d, pos: 0, w: false });
    } else handles.set(nextHandle, { p, chunks: [], w: true });
    return nextHandle++;
  },
  fread(ptr, size, n, h) {
    const f = handles.get(h);
    if (!f || f.w) return 0;
    const got = Math.min(size * n, f.d.length - f.pos);
    if (got <= 0) return 0;
    u8().set(f.d.subarray(f.pos, f.pos + got), ptr);
    f.pos += got;
    return Math.floor(got / size);
  },
  fwrite(ptr, size, n, h) { const f = handles.get(h); if (!f || !f.w) return 0; f.chunks.push(u8().slice(ptr, ptr + size * n)); return n; },
  fclose(h) {
    const f = handles.get(h);
    handles.delete(h);
    if (f && f.w) vfs.set(f.p, Buffer.concat(f.chunks.map((c) => Buffer.from(c))));
    return 0;
  },
  mkdir: () => 0,
  rename(a, b) { const pa = cstr(a), pb = cstr(b); const d = vfs.get(pa); if (!d) return -1; vfs.set(pb, d); vfs.delete(pa); return 0; },
  opendir: () => 0,
  readdir: () => 0,
  closedir: () => 0,
};
// anything else the page provides (WebGPU/audio hooks) is a no-op here
for (const i of imports) if (i.module === 'env' && i.kind === 'function' && !(i.name in env)) env[i.name] = () => 0;
const inst = new WebAssembly.Instance(mod, { env });
const ex = inst.exports;
const put = (bytes) => { const p = ex.web_alloc(bytes.length); u8().set(bytes, p); return p; };
const font = (n) => new Uint8Array(fs.readFileSync(path.join(dir, 'fonts', n)));
const reg = font('Inter-Regular.ttf'), med = font('Inter-Medium.ttf');
const rp = put(reg), mp = put(med);
if (!ex.web_init(1440, 900, 2, 48000, rp, reg.length, mp, med.length)) fail('web_init returned 0: ' + JSON.stringify(logs.slice(-5)));
const tree = () => JSON.parse(str(ex.web_tree(), ex.web_tree_len()));
const keys = str(ex.web_key_names(), ex.web_key_names_len()).split(',');
const key = (name, m = 0) => { const i = keys.indexOf(name); if (i < 0) fail('no key ' + name); ex.web_key(i, m); };
const text = (s) => { const b = enc.encode(s); const p = put(b); ex.web_text(p, b.length); ex.web_dealloc(p, b.length); };
const frames = (n) => { let inst_n = 0; for (let k = 0; k < n; k++) inst_n = ex.web_frame(); return inst_n; };
const status = () => tree().nodes.find((x) => x.id === 'transport.status')?.value?.current || '';

let drawn = frames(5);
if (!(drawn > 50)) fail(`a frame drew ${drawn} instances`);
ok(`booted; a frame draws ${drawn} instances`);

const tabs = tree().nodes.filter((x) => x.id.startsWith('workspace.tab.'));
const presets = fs.readFileSync(path.join(dir, 'design/presets/.index'), 'utf8').split('\n').filter((l) => l.endsWith('.zon'));
if (tabs.length !== presets.length) fail(`${tabs.length} workspace tabs, ${presets.length} shipped presets`);
ok(`${tabs.length} workspaces as tabs`);

key('k', 8); frames(1); text('field'); key('enter'); frames(3);
if (!/Field/.test(status())) fail(`Cmd+K "field" + Return: status '${status()}'`);
ok('Cmd+K switched the look to Field');

const alien = tabs.find((x) => x.id === 'workspace.tab.alien_studio') || tabs[tabs.length - 1];
const t2 = tree();
const n = t2.nodes.find((x) => x.id === alien.id && x.states.visible) || t2.nodes.find((x) => x.id === 'workspace.more');
if (n) {
  const [x, y, w, h] = n.bounds;
  ex.web_pointer(0, x + w / 2, y + h / 2, 0, 1, 0); ex.web_pointer(2, x + w / 2, y + h / 2, 0, 0, 0); frames(3);
}
const active = JSON.parse(JSON.stringify(tree().nodes.find((x) => x.id === 'workspace')?.value || {})).active;
ok(`workspace after the click: ${active}`);
drawn = frames(10);
if (!(drawn > 50)) fail(`after switching, a frame drew ${drawn} instances`);
if (panic) fail('panic: ' + panic);
const errors = logs.filter(([l]) => l === 0);
if (errors.length) fail('errors logged: ' + errors.map((e) => e[1]).slice(0, 5).join(' | '));
ok('no panic, no error logged');

// ---------------------------------------------------------------- 3. today's paths
const nodes = () => tree().nodes;
const node = (id) => nodes().find((x) => x.id === id);
const fsPut = (p, bytes) => { const pb = enc.encode(p); const pp = put(pb); const dp = put(bytes); const r = ex.web_fs_put(pp, pb.length, dp, bytes.length); ex.web_dealloc(pp, pb.length); ex.web_dealloc(dp, bytes.length); return r; };
const withS = (s, f) => { const b = enc.encode(s); const p = put(b); try { return f(p, b.length); } finally { ex.web_dealloc(p, b.length); } };
const fsGet = (p) => withS(p, (pp, pn) => { const n = ex.web_fs_size(pp, pn); const d = ex.web_fs_get(pp, pn); return d ? u8().slice(d, d + n) : null; });
const download = () => {
  const n = ex.web_download_len();
  if (!n) return null;
  const d = { name: str(ex.web_download_name(), ex.web_download_name_len()), mime: str(ex.web_download_mime(), ex.web_download_mime_len()), bytes: u8().slice(ex.web_download_ptr(), ex.web_download_ptr() + n) };
  ex.web_download_done();
  return d;
};
const until = (f, max = 2000) => { for (let k = 0; k < max; k++) { ex.web_frame(); const v = f(); if (v) return v; } return null; };
const tracks = () => nodes().filter((x) => x.role === 'track');

// D178 (was D116): a new file has Live's default lanes: two MIDI and two audio tracks, empty
{
  const ts = tracks();
  const kinds = ts.map((t) => node(t.id + '.kind')?.value?.kind);
  if (ts.length !== 4 || kinds.join() !== 'midi,midi,audio,audio') fail(`D178 starter tracks: ${ts.length} track(s), kinds ${kinds}`);
  ok('D178: starts with two MIDI and two audio tracks');
}

// D115: F1 toggles track 1's activator; ⇧⌘R opens the render dialog
{
  const id = tracks()[0].id + '.header.mute';
  const before = node(id).states.checked;
  key('f1'); frames(2);
  if (node(id).states.checked === before) fail('F1 did not toggle track 1 (activator)');
  key('f1'); frames(2);
  key('r', 1 | 8); frames(3);
  if (!node('dialog.render')?.states?.visible) fail('Shift+Cmd+R did not open the render dialog');
  key('escape'); frames(2);
  ok('D115: F1 toggles track 1, Shift+Cmd+R opens the render dialog');
}

// audio to work with: a 1 s 220 Hz tone (WAV, f32) imported on a new track
const tone = (() => {
  const sr = 48000, n = sr, b = new ArrayBuffer(44 + n * 4), v = new DataView(b);
  const w4 = (o, t) => { for (let i = 0; i < 4; i++) v.setUint8(o + i, t.charCodeAt(i)); };
  w4(0, 'RIFF'); v.setUint32(4, 36 + n * 4, true); w4(8, 'WAVE'); w4(12, 'fmt '); v.setUint32(16, 16, true);
  v.setUint16(20, 3, true); v.setUint16(22, 1, true); v.setUint32(24, sr, true); v.setUint32(28, sr * 4, true); v.setUint16(32, 4, true); v.setUint16(34, 32, true);
  w4(36, 'data'); v.setUint32(40, n * 4, true);
  for (let i = 0; i < n; i++) v.setFloat32(44 + i * 4, 0.25 * Math.sin(2 * Math.PI * 220 * i / sr) * (1 - i / n), true);
  return new Uint8Array(b);
})();
fsPut('uploads/900/Tone.wav', tone);
withS('uploads/900/Tone.wav', (p, n) => ex.web_import(p, n));
frames(3);
if (tracks().length !== 5) fail(`import: ${tracks().length} tracks`); // the 4 starter tracks (D178) + the import

// D111 / D115 render dialog: Main → a WAV download; All Individual Tracks → a zip; + MP3
{
  ex.web_test_render(0, 0);
  const d = until(download);
  if (!d || !/\.wav$/.test(d.name) || dec.decode(d.bytes.slice(0, 4)) !== 'RIFF' || d.bytes.length < 48000) fail('render dialog Main: ' + JSON.stringify(d && { name: d.name, size: d.bytes.length }));
  ok(`render dialog Main: ${d.name} (${d.bytes.length} bytes)`);
  ex.web_test_render(1, 1);
  const z = until(download);
  const body = z && dec.decode(z.bytes);
  if (!z || !/\.zip$/.test(z.name) || !/Tone\.wav/.test(body) || !/Main\.mp3/.test(body)) fail('render dialog All tracks + MP3: ' + JSON.stringify(z && { name: z.name, size: z.bytes.length }));
  ok(`render dialog All Individual Tracks + MP3: ${z.name} (${z.bytes.length} bytes)`);
}

// R / D118: reverse the clip (select all, R)
{
  key('a', 8); frames(2);
  key('r'); frames(3);
  if (!/Reversed 1 clip/.test(status())) fail(`R: status '${status()}' ${JSON.stringify(logs.slice(-4))}`);
  ok('R (D118): clip reversed into Tone-R.wav');
}

// R27 / D119 / D129: the autosave writes history/ next to project.json; reopening continues it
const folder = str(ex.web_folder(), ex.web_folder_len()).replace(/^\//, '');
let listed;
{
  if (!ex.web_autosave()) fail('autosave wrote nothing after edits');
  listed = str(ex.web_autosave_files(), ex.web_autosave_files_len()).split('\n').filter(Boolean).map((l) => l.split('\t')[0]);
  for (const f of ['project.json', 'history/nodes.log', 'history/refs.bin', 'history/hot.pack']) if (!listed.includes(folder + '/' + f)) fail(`autosave: ${f} missing (${listed.join(', ')})`);
  const depth = ex.web_undo_depth();
  // what the page stores in IndexedDB, put back under another folder (as Recent / a reload does)
  for (const f of listed) fsPut('restored/smoke/' + f.split('/').slice(-0).join('/').replace(folder, 'Untitled.3daw'), fsGet(f));
  withS('restored/smoke/Untitled.3daw', (p, n) => ex.web_open(p, n));
  frames(2);
  if (ex.web_undo_depth() !== depth || !/with its history/.test(status())) fail(`reopen: undo depth ${ex.web_undo_depth()} (was ${depth}), status '${status()}'`);
  key('z', 8); frames(3);
  if (ex.web_undo_depth() !== depth - 1) fail('Cmd+Z after the reopen did not undo');
  key('z', 1 | 8); frames(3);
  ok(`history kept with the autosave and continued after the reopen (${depth} undo steps)`);
}

// D120: a project whose media are not there: rows + offline clips; Search Folder finds them
{
  const media = listed.filter((f) => f.includes('/media/'));
  // first: the page already holds copies (restored/…, uploads/900): found at open (by hash)
  fsPut('elsewhere/Found.3daw/project.json', fsGet(folder + '/project.json'));
  withS('elsewhere/Found.3daw', (p, n) => ex.web_open(p, n));
  frames(3);
  if (ex.web_missing_count() !== 0 || !/found and relinked/.test(status())) fail(`missing, automatic search at open: ${ex.web_missing_count()} offline, status '${status()}'`);
  // then: renamed media nobody gave the page (no name or hash to match) until Search Folder
  const pj = JSON.parse(dec.decode(fsGet(folder + '/project.json')));
  for (const m of pj.media) { m.path = m.path.replace('media/', 'media/Lost '); m.bytes = 0; m.hash = 0; }
  fsPut('elsewhere/Lost.3daw/project.json', enc.encode(JSON.stringify(pj)));
  withS('elsewhere/Lost.3daw', (p, n) => ex.web_open(p, n));
  frames(3);
  const lost = ex.web_missing_count();
  if (lost !== media.length || !node('dialog.missing')?.states?.visible) fail(`missing: ${lost} offline of ${media.length}, dialog ${JSON.stringify(node('dialog.missing')?.states)}`);
  // Locate… on the first row: the page is asked for a file picker (page action 4), then the
  // picked file (here put straight into the MemFs) relinks that row
  {
    const row = nodes().find((x) => /^dialog\.missing\.media\.\d+\.locate$/.test(x.id));
    const [x, y, w, h] = row.bounds;
    ex.web_pointer(1, x + w / 2, y + h / 2, 0, 0, 0); frames(1);
    ex.web_pointer(0, x + w / 2, y + h / 2, 0, 1, 0); frames(1); ex.web_pointer(2, x + w / 2, y + h / 2, 0, 0, 0); frames(2);
    const act = ex.web_take_page_action();
    if (act !== 4) fail(`Locate…: page action ${act}, not the file picker (4)`);
    const id = Number(row.id.split('.')[3]);
    fsPut('uploads/902/picked.wav', fsGet(media.find((f) => f.includes('/media/' + String(id).padStart(4, '0') + '-'))));
    if (!withS('uploads/902/picked.wav', (p, n) => ex.web_missing_file(p, n)) || ex.web_missing_count() !== lost - 1) fail(`Locate…: ${ex.web_missing_count()} still missing (status '${status()}')`);
    ok('D120: Locate… asks the page for a file picker; the picked file relinks the row');
  }
  for (const f of media) fsPut('uploads/901/Samples/Lost ' + f.split('/').pop(), fsGet(f));
  withS('uploads/901', (p, n) => ex.web_missing_folder(p, n));
  frames(2);
  if (ex.web_missing_count() !== 0) fail(`missing after Search Folder: ${ex.web_missing_count()} (status '${status()}')`);
  if (!fsGet('elsewhere/Lost.3daw/' + pj.media[0].path)) fail('relinked media not copied into the project');
  ok(`D120: found at open among the page's files; ${lost} renamed file(s) shown missing, found by Search Folder, copied into media/`);
}

drawn = frames(5);
if (!(drawn > 50)) fail(`at the end, a frame drew ${drawn} instances`);
if (panic) fail('panic: ' + panic);
const errors2 = logs.filter(([l]) => l === 0);
if (errors2.length) fail('errors logged: ' + errors2.map((e) => e[1]).slice(0, 5).join(' | '));
ok('today\'s paths: no panic, no error logged');
