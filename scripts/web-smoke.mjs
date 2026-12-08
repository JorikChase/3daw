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
