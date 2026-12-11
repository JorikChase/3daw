// 3DAW web platform layer (docs/web/README.md). Everything above the platform — view, layout,
// themes, text atlas, engine, files — is the desktop code compiled to wasm (src/web/main.zig).
// This file only does what a browser must: canvas + WebGPU (the same pipeline as
// src/ui/gpu.zig, the same ui.wgsl), input events, a small file map behind the few libc calls the
// theme store uses, file pickers and downloads, and the AudioWorklet that runs the engine on the
// same shared memory (wasm threads).
'use strict';

const $ = (id) => document.getElementById(id);
const canvas = $('c');
const isMac = /Mac|iPhone|iPad/.test(navigator.platform);

function fatal(msg) {
  $('errmsg').innerHTML = msg;
  $('err').style.display = 'flex';
}

// ------------------------------------------------------------------ browser check
// What 3DAW needs, tested before anything loads, with a message per browser where it can't run.
// Chrome/Edge 113+ have everything. Safari 26: WebGPU on by default. Firefox: WebGPU on by default
// on Windows (141+); on macOS/Linux it may still need dom.webgpu.enabled in about:config.
const ua = navigator.userAgent;
const browser = /Firefox\//.test(ua) ? 'firefox' : /Edg\//.test(ua) ? 'edge' : /Chrome\//.test(ua) ? 'chrome' : /Safari\//.test(ua) ? 'safari' : 'other';
function compat() {
  const miss = [];
  if (!self.crossOriginIsolated || typeof SharedArrayBuffer === 'undefined')
    miss.push(['Cross-origin isolation (shared memory for wasm threads)', 'The server must send <code>Cross-Origin-Opener-Policy: same-origin</code> and <code>Cross-Origin-Embedder-Policy: require-corp</code> (docs/web/README.md; locally <code>python3 scripts/web-serve.py</code>).']);
  try { new WebAssembly.Memory({ initial: 1, maximum: 1, shared: true }); } catch (_) { miss.push(['WebAssembly threads (shared memory)', 'Update the browser.']); }
  // a one-function module using a v128 constant: wasm SIMD (the build uses simd128)
  const simd = new Uint8Array([0, 97, 115, 109, 1, 0, 0, 0, 1, 5, 1, 96, 0, 1, 123, 3, 2, 1, 0, 10, 22, 1, 20, 0, 253, 12, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11]);
  if (!WebAssembly.validate(simd)) miss.push(['WebAssembly SIMD', 'Update the browser (Safari 16.4+, Firefox 89+, Chrome 91+).']);
  if (typeof AudioWorkletNode === 'undefined') miss.push(['AudioWorklet', 'Needs a secure context (https or localhost) and a current browser.']);
  if (!navigator.gpu) miss.push(['WebGPU', browser === 'firefox'
    ? 'Firefox has WebGPU on by default on Windows (141+); on macOS and Linux turn on <code>dom.webgpu.enabled</code> in about:config, or use Chrome / Safari 26.'
    : browser === 'safari' ? 'Safari 26 has WebGPU on by default (macOS 26 / iOS 26). On older Safari use Chrome.' : 'Use Chrome or Edge 113+, Safari 26+, or Firefox with WebGPU.']);
  return miss;
}
// dev: `?report` sends a status line (and a screenshot) to scripts/web-serve.py --report/--shots,
// so other browsers can be checked without automation access.
const reportOn = new URLSearchParams(location.search).has('report');
const errors = [];
self.addEventListener('error', (e) => errors.push(String(e.message || e)));
self.addEventListener('unhandledrejection', (e) => errors.push('rejection: ' + String(e.reason?.message || e.reason)));
function report(extra) {
  if (!reportOn) return;
  const body = JSON.stringify({ ua: navigator.userAgent, browser, isolated: self.crossOriginIsolated, gpu: !!navigator.gpu, errors, err: $('errmsg')?.innerText.slice(0, 400) || '', ...extra });
  fetch('__report', { method: 'PUT', body }).catch(() => {});
}
const missing = compat();
if (missing.length) report({ missing: missing.map((m) => m[0]) });
if (missing.length) {
  fatal('<b>3DAW can\'t run in this browser yet</b><br><br>' + missing.map(([what, how]) => '<b>' + what + '</b>: ' + how).join('<br><br>') +
    '<br><br><span style="color:#8a8a90">Works in Chrome and Edge 113+ and Safari 26. The desktop app runs everything.</span>');
  throw new Error('browser check: ' + missing.map((m) => m[0]).join(', '));
}

// ------------------------------------------------------------------ memory + strings

const memory = new WebAssembly.Memory({ initial: 2048, maximum: 32768, shared: true });
let ex = null; // wasm exports
const u8 = () => new Uint8Array(memory.buffer);
const dec = new TextDecoder();
const enc = new TextEncoder();
function str(ptr, len) {
  const c = new Uint8Array(len);
  c.set(new Uint8Array(memory.buffer, ptr, len));
  return dec.decode(c);
}
function cstr(ptr) {
  const m = u8();
  let e = ptr;
  while (m[e] !== 0) e++;
  return str(ptr, e - ptr);
}
/** Calls f(ptr, len) with `bytes` copied into wasm memory. */
function withBytes(bytes, f) {
  const n = bytes.length;
  const p = ex.web_alloc(n);
  if (!p) throw new Error('out of memory');
  u8().set(bytes, p);
  try { return f(p, n); } finally { ex.web_dealloc(p, n); }
}
const withStr = (s, f) => withBytes(enc.encode(s), f);

// ------------------------------------------------------------------ file map (libc stubs)
// The theme store and workspace presets read and write small files with fopen/fread/fwrite.
// design/* comes from the server (preloaded, or fetched synchronously the first time); anything
// written goes to localStorage so workspaces survive a reload.

const vfs = new Map();
const handles = new Map();
let nextHandle = 1;
function vfsGet(path) {
  path = path.replace(/^\.?\//, '');
  if (vfs.has(path)) return vfs.get(path);
  const ls = localStorage.getItem('3daw:' + path);
  if (ls !== null) { const b = enc.encode(ls); vfs.set(path, b); return b; }
  if (path.startsWith('design/')) {
    try {
      const x = new XMLHttpRequest();
      x.open('GET', path, false);
      x.send();
      if (x.status === 200) { const b = enc.encode(x.responseText); vfs.set(path, b); return b; }
    } catch (_) { /* missing */ }
    vfs.set(path, null);
  }
  return null;
}
const libc = {
  fopen(pathPtr, modePtr) {
    const path = cstr(pathPtr).replace(/^\.?\//, '');
    const mode = cstr(modePtr);
    if (mode[0] === 'r') {
      const d = vfsGet(path);
      if (!d) return 0;
      handles.set(nextHandle, { path, data: d, pos: 0, write: false });
    } else {
      handles.set(nextHandle, { path, chunks: [], pos: 0, write: true });
    }
    return nextHandle++;
  },
  fread(ptr, size, n, h) {
    const f = handles.get(h);
    if (!f || f.write) return 0;
    const want = size * n;
    const got = Math.min(want, f.data.length - f.pos);
    if (got <= 0) return 0;
    u8().set(f.data.subarray(f.pos, f.pos + got), ptr);
    f.pos += got;
    return Math.floor(got / size);
  },
  fwrite(ptr, size, n, h) {
    const f = handles.get(h);
    if (!f || !f.write) return 0;
    const b = new Uint8Array(size * n);
    b.set(new Uint8Array(memory.buffer, ptr, size * n));
    f.chunks.push(b);
    return n;
  },
  fclose(h) {
    const f = handles.get(h);
    handles.delete(h);
    if (f && f.write) {
      const len = f.chunks.reduce((a, c) => a + c.length, 0);
      const all = new Uint8Array(len);
      let o = 0;
      for (const c of f.chunks) { all.set(c, o); o += c.length; }
      vfs.set(f.path, all);
      if (len < 256 * 1024) try { localStorage.setItem('3daw:' + f.path, dec.decode(all)); } catch (_) { /* quota */ }
    }
    return 0;
  },
  mkdir() { return 0; },
  rename(a, b) {
    const pa = cstr(a).replace(/^\.?\//, ''), pb = cstr(b).replace(/^\.?\//, '');
    const d = vfs.get(pa);
    if (!d) return -1;
    vfs.set(pb, d);
    vfs.delete(pa);
    const ls = localStorage.getItem('3daw:' + pa);
    if (ls !== null) { localStorage.setItem('3daw:' + pb, ls); localStorage.removeItem('3daw:' + pa); }
    return 0;
  },
  opendir() { return 0; }, // no directory listing on the web (theme/preset lists show built-ins)
  readdir() { return 0; },
  closedir() { return 0; },
};

function envImports() {
  return {
    memory,
    web_panic(p, n) { const m = str(p, n); console.error('3DAW panic:', m); fatal('<b>3DAW stopped</b><br>' + m.replace(/</g, '&lt;')); },
    web_log(level, p, n) { const m = str(p, n); (level === 0 ? console.error : level === 1 ? console.warn : console.log)('3DAW:', m); },
    web_now_ms() { return performance.now(); },
    web_wall_ms() { return Date.now(); },
    clock_gettime_nsec_np() { return BigInt(Math.round(performance.now() * 1e6)); },
    ...libc,
  };
}

// ------------------------------------------------------------------ WebGPU renderer
// Mirrors src/ui/gpu.zig: one pipeline, one instanced triangle-strip draw; R8 glyph atlas;
// 256×N ramp texture; summary/spectrum/plot storage buffers (grown on demand).

/** queue.writeBuffer / writeTexture from wasm memory; browsers that refuse a
 *  SharedArrayBuffer-backed source get a copy (one-time detection). */
let sabOk = true;
function gpuWrite(q, buffer, off, ptr, len) {
  if (sabOk) {
    try { q.writeBuffer(buffer, off, memory.buffer, ptr, len); return; } catch (e) { sabOk = false; console.warn('WebGPU: copying uploads (no shared sources):', e.message); }
  }
  const c = new Uint8Array(len);
  c.set(new Uint8Array(memory.buffer, ptr, len));
  q.writeBuffer(buffer, off, c);
}
function gpuTex(q, dst, ptr, len, layout, size) {
  try { if (sabOk) { q.writeTexture(dst, new Uint8Array(memory.buffer, ptr, len), layout, size); return; } } catch (e) { sabOk = false; }
  const c = new Uint8Array(len);
  c.set(new Uint8Array(memory.buffer, ptr, len));
  q.writeTexture(dst, c, layout, size);
}

class Gpu {
  async init() {
    const adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' });
    if (!adapter) throw new Error('no WebGPU adapter');
    this.device = await adapter.requestDevice();
    this.device.addEventListener('uncapturederror', (e) => console.error('WebGPU:', e.error.message));
    this.ctx = canvas.getContext('webgpu');
    this.format = navigator.gpu.getPreferredCanvasFormat();
    // COPY_SRC: Liquid Glass (R22) copies the pixels behind it into its backdrop
    this.ctx.configure({ device: this.device, format: this.format, alphaMode: 'opaque', usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC });
    const d = this.device;
    this.isize = ex.web_instance_size();
    this.ibufCap = 1 << 16;
    this.ibuf = d.createBuffer({ size: this.ibufCap * this.isize, usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST });
    this.ubo = d.createBuffer({ size: 32, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
    const aw = ex.web_atlas_w(), ah = ex.web_atlas_h();
    this.atlas = d.createTexture({ size: [aw, ah], format: 'r8unorm', usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST });
    gpuTex(d.queue, { texture: this.atlas }, ex.web_atlas_ptr(), aw * ah, { bytesPerRow: aw, rowsPerImage: ah }, [aw, ah]);
    this.uploadRamps();
    this.sampler = d.createSampler({ magFilter: 'linear', minFilter: 'linear', addressModeU: 'clamp-to-edge', addressModeV: 'clamp-to-edge' });
    const st = (binding) => ({ binding, visibility: GPUShaderStage.FRAGMENT, buffer: { type: 'read-only-storage' } });
    this.bgl = d.createBindGroupLayout({ entries: [
      { binding: 0, visibility: GPUShaderStage.VERTEX | GPUShaderStage.FRAGMENT, buffer: { type: 'uniform', minBindingSize: 32 } },
      { binding: 1, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: 'float' } },
      { binding: 2, visibility: GPUShaderStage.FRAGMENT, sampler: { type: 'filtering' } },
      st(3), st(4),
      { binding: 5, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: 'unfilterable-float' } },
      st(6),
      // R22 Liquid Glass: 7 backdrop, 8 backdrop blurred (half res), 9 glass LUT
      { binding: 7, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: 'float' } },
      { binding: 8, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: 'float' } },
      st(9),
    ] });
    this.initGlass();
    const code = str(ex.web_wgsl_ptr(), ex.web_wgsl_len());
    const module = d.createShaderModule({ code, label: 'ui.wgsl' });
    const info = await module.getCompilationInfo();
    for (const m of info.messages) if (m.type === 'error') console.error('ui.wgsl:', m.lineNum, m.message);
    const fmts = ['float32x4', 'float32x4', 'float32x4', 'unorm8x4', 'uint32', 'float32', 'float32'];
    const offs = [0, 16, 32, 48, 52, 56, 60];
    this.pipeline = d.createRenderPipeline({
      label: 'ui',
      layout: d.createPipelineLayout({ bindGroupLayouts: [this.bgl] }),
      vertex: { module, entryPoint: 'vs', buffers: [{ arrayStride: this.isize, stepMode: 'instance', attributes: fmts.map((f, i) => ({ format: f, offset: offs[i], shaderLocation: i })) }] },
      fragment: { module, entryPoint: 'fs', targets: [{ format: this.format, blend: { color: { operation: 'add', srcFactor: 'one', dstFactor: 'one-minus-src-alpha' }, alpha: { operation: 'add', srcFactor: 'one', dstFactor: 'one-minus-src-alpha' } } }] },
      primitive: { topology: 'triangle-strip', frontFace: 'ccw', cullMode: 'none' },
    });
    this.summCap = 0; this.specCap = 0; this.plotCap = 0;
    this.ensure(1 << 16, 1 << 19, 1 << 16);
  }
  /** R22 Liquid Glass: LUT, stand-in textures, the blur / blit pipelines (src/ui/glass.wgsl). */
  initGlass() {
    const d = this.device;
    const n = ex.web_glass_lut_len();
    this.glassLut = d.createBuffer({ size: n * 16, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST });
    gpuWrite(d.queue, this.glassLut, 0, ex.web_glass_lut_ptr(), n * 16);
    this.glassDummy = d.createTexture({ size: [1, 1], format: this.format, usage: GPUTextureUsage.TEXTURE_BINDING });
    this.passBgl = d.createBindGroupLayout({ entries: [
      { binding: 0, visibility: GPUShaderStage.FRAGMENT, texture: { sampleType: 'float' } },
      { binding: 1, visibility: GPUShaderStage.FRAGMENT, sampler: { type: 'filtering' } },
      { binding: 2, visibility: GPUShaderStage.FRAGMENT, buffer: { type: 'uniform', minBindingSize: 32 } },
    ] });
    const module = d.createShaderModule({ code: str(ex.web_glass_wgsl_ptr(), ex.web_glass_wgsl_len()), label: 'glass.wgsl' });
    const layout = d.createPipelineLayout({ bindGroupLayouts: [this.passBgl] });
    const pipe = (entry) => d.createRenderPipeline({ label: entry, layout, vertex: { module, entryPoint: 'tri' },
      fragment: { module, entryPoint: entry, targets: [{ format: this.format }] }, primitive: { topology: 'triangle-list' } });
    this.blitPipe = pipe('blit');
    this.blurPipe = pipe('blur');
    this.blurUbo = [0, 1].map(() => d.createBuffer({ size: 32, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST }));
    this.glassW = 0; this.glassH = 0;
  }
  /** Scene + half-res blur targets for a w×h frame (and the bind groups that use them). */
  glassTargets(w, h) {
    if (this.glassW === w && this.glassH === h && this.scene) return;
    const d = this.device;
    for (const t of [this.scene, this.halfA, this.halfB]) if (t) t.destroy();
    const tex = (tw, th) => d.createTexture({ size: [Math.max(1, tw), Math.max(1, th)], format: this.format,
      usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING });
    this.scene = d.createTexture({ size: [Math.max(1, w), Math.max(1, h)], format: this.format,
      usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST }); this.halfA = tex((w + 1) >> 1, (h + 1) >> 1); this.halfB = tex((w + 1) >> 1, (h + 1) >> 1);
    const pg = (src, ubo) => d.createBindGroup({ layout: this.passBgl, entries: [
      { binding: 0, resource: src.createView() }, { binding: 1, resource: this.sampler }, { binding: 2, resource: { buffer: ubo } }] });
    this.blurGroups = [pg(this.scene, this.blurUbo[0]), pg(this.halfA, this.blurUbo[1])];
    this.glassW = w; this.glassH = h;
    this.glassBind = null; // rebuilt with the new views
  }
  uiGroup(backdrop, blurred) {
    return this.device.createBindGroup({ layout: this.bgl, entries: [
      { binding: 0, resource: { buffer: this.ubo } },
      { binding: 1, resource: this.atlas.createView() },
      { binding: 2, resource: this.sampler },
      { binding: 3, resource: { buffer: this.summ } },
      { binding: 4, resource: { buffer: this.spec } },
      { binding: 5, resource: this.ramp.createView() },
      { binding: 6, resource: { buffer: this.plot } },
      { binding: 7, resource: backdrop.createView() },
      { binding: 8, resource: blurred.createView() },
      { binding: 9, resource: { buffer: this.glassLut } },
    ] });
  }
  uploadRamps() {
    const rows = ex.web_ramp_count();
    if (this.ramp && this.rampRows === rows) { /* reuse */ } else {
      this.ramp = this.device.createTexture({ size: [256, rows], format: 'rgba8unorm', usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST });
      this.rampRows = rows;
      this.bind = null;
    }
    gpuTex(this.device.queue, { texture: this.ramp }, ex.web_ramps_ptr(), 256 * rows * 4, { bytesPerRow: 256 * 4, rowsPerImage: rows }, [256, rows]);
  }
  storage(words) { return this.device.createBuffer({ size: words * 4, usage: GPUBufferUsage.STORAGE | GPUBufferUsage.COPY_DST | GPUBufferUsage.COPY_SRC }); }
  /** Grows the summary / spectrum / plot buffers (copying old contents) and rebinds. */
  ensure(summ, spec, plot) {
    const d = this.device;
    let changed = !this.bind;
    const enc = d.createCommandEncoder();
    if (summ > this.summCap) {
      const n = Math.max(summ, this.summCap * 2), b = this.storage(n);
      if (this.summ) enc.copyBufferToBuffer(this.summ, 0, b, 0, this.summCap * 4);
      this.summ = b; this.summCap = n; changed = true;
    }
    if (spec > this.specCap) {
      const n = Math.max(spec, this.specCap * 2), b = this.storage(n);
      if (this.spec) enc.copyBufferToBuffer(this.spec, 0, b, 0, this.specCap * 4);
      this.spec = b; this.specCap = n; changed = true;
    }
    if (plot > this.plotCap) {
      const n = Math.max(plot, this.plotCap * 2);
      this.plot = this.storage(n); this.plotCap = n; changed = true;
    }
    d.queue.submit([enc.finish()]);
    if (changed) {
      this.bind = this.uiGroup(this.glassDummy, this.glassDummy);
      this.glassBind = null;
    }
  }
  /** Summary slices queued by the wasm side this frame (src/web/main.zig syncSummaries). */
  uploads() {
    const n = ex.web_uploads_len();
    if (!n) return;
    const v = new Uint32Array(memory.buffer, ex.web_uploads_ptr(), n * 6);
    let needS = 0, needP = 0;
    for (let i = 0; i < n; i++) { needS = Math.max(needS, v[i * 6] + v[i * 6 + 2]); needP = Math.max(needP, v[i * 6 + 3] + v[i * 6 + 5]); }
    this.ensure(needS, needP, 0);
    const q = this.device.queue;
    for (let i = 0; i < n; i++) {
      const [sat, sptr, slen, pat, pptr, plen] = v.subarray(i * 6, i * 6 + 6);
      if (slen) gpuWrite(q, this.summ, sat * 4, sptr, slen * 4);
      if (plen) gpuWrite(q, this.spec, pat * 4, pptr, plen * 4);
    }
    ex.web_uploads_done();
  }
  draw(n, w, h, target) {
    const d = this.device, q = d.queue;
    if (n > this.ibufCap) {
      this.ibufCap = Math.min(Math.max(n, this.ibufCap * 2), ex.web_max_instances());
      this.ibuf = d.createBuffer({ size: this.ibufCap * this.isize, usage: GPUBufferUsage.VERTEX | GPUBufferUsage.COPY_DST });
    }
    n = Math.min(n, this.ibufCap);
    const plotLen = ex.web_plot_len();
    if (plotLen > this.plotCap) this.ensure(0, 0, plotLen);
    if (plotLen) gpuWrite(q, this.plot, 0, ex.web_plot_ptr(), plotLen * 4);
    const rr = new Float32Array(memory.buffer, ex.web_ramp_rows_ptr(), 2);
    // [7]: R22 backdrop blur σ in px (the frostiest glass profile at this pixel ratio)
    const spread = ex.web_glass_sigma_pt() * (window.devicePixelRatio || 1) / 2.83;
    q.writeBuffer(this.ubo, 0, new Float32Array([w, h, rr[0], rr[1], 0, 0, 1, 2.83 * spread]));
    if (n) gpuWrite(q, this.ibuf, 0, ex.web_instances(), n * this.isize);
    const c = new Float32Array(memory.buffer, ex.web_clear_ptr(), 4);
    const enc = d.createCommandEncoder();
    const frameTex = target ? null : this.ctx.getCurrentTexture();
    const view = target || frameTex.createView();
    const clear = { r: c[0], g: c[1], b: c[2], a: 1 };
    const uiPass = (tv, load, group, first, count, sc) => {
      const pass = enc.beginRenderPass({ colorAttachments: [{ view: tv, loadOp: load ? 'load' : 'clear', storeOp: 'store', clearValue: clear }] });
      pass.setPipeline(this.pipeline);
      pass.setBindGroup(0, group);
      if (sc) pass.setScissorRect(sc[0], sc[1], sc[2] - sc[0], sc[3] - sc[1]);
      if (count) { pass.setVertexBuffer(0, this.ibuf, 0, (first + count) * this.isize); pass.draw(4, count, 0, first); }
      pass.end();
    };
    // R22: the first glass instance splits the frame (same passes as src/ui/gpu.zig encodeGlass)
    const kinds = n ? new Uint32Array(memory.buffer, ex.web_instances(), n * (this.isize / 4)) : null;
    let gi = -1;
    for (let i = 0; i < n; i++) if ((kinds[i * 16 + 13] & 255) === 14) { gi = i; break; }
    if (gi < 0) {
      uiPass(view, false, this.bind, 0, n, null);
    } else {
      this.glassTargets(w, h);
      if (!this.glassBind) this.glassBind = this.uiGroup(this.scene, this.halfB);
      const inst = new Float32Array(memory.buffer, ex.web_instances(), n * (this.isize / 4));
      // one reach rect per glass instance (≤ 16, else their union), as src/ui/gpu.zig glassRegions
      const reachOf = (i0, i1, extra) => {
        let x0 = 1e9, y0 = 1e9, x1 = -1e9, y1 = -1e9;
        for (let i = i0; i < i1; i++) {
          if ((kinds[i * 16 + 13] & 255) !== 14) continue;
          const o = i * 16, ppt = Math.max(inst[o + 6], 0.25), m = (56 + 3 * ex.web_glass_sigma_pt()) * ppt + extra;
          x0 = Math.min(x0, inst[o] - m); y0 = Math.min(y0, inst[o + 1] - m);
          x1 = Math.max(x1, inst[o] + inst[o + 2] + m); y1 = Math.max(y1, inst[o + 1] + inst[o + 3] + m);
        }
        const r = [Math.max(0, Math.floor(x0)), Math.max(0, Math.floor(y0)), Math.min(w, Math.ceil(x1)), Math.min(h, Math.ceil(y1))];
        return (r[2] > r[0] && r[3] > r[1]) ? r : null;
      };
      const isGlass = (i) => (kinds[i * 16 + 13] & 255) === 14;
      // the reach of the glass in [g0, g1): one rect per instance (≤ 16, else their union)
      const regions = (g0, g1, extra) => {
        const glassIdx = [];
        for (let i = g0; i < g1; i++) if (isGlass(i)) glassIdx.push(i);
        if (glassIdx.length > 16) { const u = reachOf(g0, g1, extra); return u ? [u] : []; }
        return glassIdx.map((i) => reachOf(i, i + 1, extra)).filter((r) => r);
      };
      const hw = (w + 1) >> 1, hh = (h + 1) >> 1;
      const half = (r) => [r[0] >> 1, r[1] >> 1, Math.min((r[2] + 1) >> 1, hw), Math.min((r[3] + 1) >> 1, hh)];
      q.writeBuffer(this.blurUbo[0], 0, new Float32Array([1, 0, hw, hh, spread, 0, 0, 0]));
      q.writeBuffer(this.blurUbo[1], 0, new Float32Array([0, 1, hw, hh, spread, 0, 0, 0]));
      const blur = (tex, group, rs) => {
        const p = enc.beginRenderPass({ colorAttachments: [{ view: tex.createView(), loadOp: 'clear', storeOp: 'store' }] });
        p.setPipeline(this.blurPipe); p.setBindGroup(0, group);
        for (const r0 of rs) { const r = half(r0); if (r[2] > r[0] && r[3] > r[1]) { p.setScissorRect(r[0], r[1], r[2] - r[0], r[3] - r[1]); p.draw(3); } }
        p.end();
      };
      // D109: glass in runs (as src/ui/gpu.zig encodeGlass): each run of consecutive glass
      // instances refracts everything drawn before it, earlier glass included
      let start = 0, run = gi, first = true;
      while (run < n) {
        let re = run;
        while (re < n && isGlass(re)) re++;
        const sc = regions(run, re, 0), scs = regions(run, re, 2 * 3.3 * spread * 2);
        uiPass(view, !first, this.bind, start, run - start, null);
        if (frameTex) {
          for (const r of scs) enc.copyTextureToTexture({ texture: frameTex, origin: [r[0], r[1]] }, { texture: this.scene, origin: [r[0], r[1]] }, [r[2] - r[0], r[3] - r[1]]);
        } else {
          // an offscreen target (snapshot): draw the scene once more inside the run's reach
          const u = reachOf(run, re, 2 * 3.3 * spread * 2) || [0, 0, w, h];
          uiPass(this.scene.createView(), false, this.bind, 0, run, u);
        }
        blur(this.halfA, this.blurGroups[0], scs);
        blur(this.halfB, this.blurGroups[1], sc);
        uiPass(view, true, this.glassBind, run, re - run, null);
        first = false; start = re; run = re;
        while (run < n && !isGlass(run)) run++;
      }
      if (start < n) uiPass(view, true, this.bind, start, n - start, null);
    }
    q.submit([enc.finish()]);
  }
}

/** The current frame rendered offscreen and read back as a PNG blob (docs screenshots, tests). */
async function snapshot() {
  const w = canvas.width, h = canvas.height, d = gpu.device;
  const tex = d.createTexture({ size: [w, h], format: gpu.format, usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC });
  const n = ex.web_frame();
  gpu.uploads();
  gpu.draw(n, w, h, tex.createView());
  const bpr = Math.ceil(w * 4 / 256) * 256;
  const buf = d.createBuffer({ size: bpr * h, usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ });
  const enc = d.createCommandEncoder();
  enc.copyTextureToBuffer({ texture: tex }, { buffer: buf, bytesPerRow: bpr }, [w, h]);
  d.queue.submit([enc.finish()]);
  await buf.mapAsync(GPUMapMode.READ);
  const src = new Uint8Array(buf.getMappedRange());
  const img = new ImageData(w, h);
  const bgra = gpu.format.startsWith('bgra');
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const i = y * bpr + x * 4, o = (y * w + x) * 4;
    img.data[o] = src[i + (bgra ? 2 : 0)]; img.data[o + 1] = src[i + 1]; img.data[o + 2] = src[i + (bgra ? 0 : 2)]; img.data[o + 3] = 255;
  }
  buf.unmap(); buf.destroy(); tex.destroy();
  const oc = new OffscreenCanvas(w, h);
  oc.getContext('2d').putImageData(img, 0, 0);
  return oc.convertToBlob({ type: 'image/png' });
}

// ------------------------------------------------------------------ boot

let gpu = null;
let audio = null;
let size = { w: 0, h: 0, s: 1 };
let ready = false;

async function boot() {
  const [module, reg, med, tokens] = await Promise.all([
    WebAssembly.compileStreaming(fetch('3daw.wasm')),
    fetch('fonts/Inter-Regular.ttf').then((r) => r.arrayBuffer()),
    fetch('fonts/Inter-Medium.ttf').then((r) => r.arrayBuffer()),
    fetch('design/tokens.json').then((r) => (r.ok ? r.arrayBuffer() : null)),
  ]);
  if (tokens) vfs.set('design/tokens.json', new Uint8Array(tokens));
  const inst = await WebAssembly.instantiate(module, { env: envImports() });
  ex = inst.exports;
  // test / debugging hooks (the MCP tree, file ingest without a picker, save/export)
  window.tdaw = {
    /** R22: show the Liquid Glass demo (a panel, a toggle, a slider bubble) over the UI. */
    glassDemo(on = true) { ex.web_glass_demo(on ? 1 : 0); },
    ex, memory, vfs,
    tree: () => JSON.parse(str(ex.web_tree(), ex.web_tree_len())),
    ingest: (files, at) => ingest(files.map((f) => ({ file: f, rel: f.webkitRelativePath || f.name })), at),
    ingestRel: (pairs, at) => ingest(pairs, at),
    save: () => doSave(), export: () => doExport(), exportMp3: (kbps) => doExportMp3(kbps),
    lastDownload: null,
    audio: () => audio,
    snapshot,
    /** Dev only: PUT the frame to the local server's --shots folder (scripts/web-serve.py). */
    shot: async (name) => { const b = await snapshot(); const r = await fetch('__shots/' + name, { method: 'PUT', body: b }); return r.status; },
    keyNames: () => str(ex.web_key_names(), ex.web_key_names_len()).split(','),
    autosave: () => autosave(), listProjects: () => listProjects(), restore: (id) => restore(id),
    /** Tests: a test tone as the audio input (instead of the microphone). */
    testInput: (freq = 440) => { const o = audio.ac.createOscillator(); o.frequency.value = freq; const g = audio.ac.createGain(); g.gain.value = 0.5; o.connect(g); o.start(); return connectInput(g); },
    /** Tests: MIDI bytes as if from input port 0 ("Test Keys"). */
    midiIn: (bytes, port = 0) => { withStr('Test Keys', (p, n) => ex.web_midi_port(port, p, n)); withBytes(new Uint8Array(bytes), (p, n) => ex.web_midi_in(port, p, n)); },
  };

  const ac = new AudioContext({ latencyHint: 'interactive' });
  measure();
  const r = new Uint8Array(reg), m = new Uint8Array(med);
  const rp = ex.web_alloc(r.length), mp = ex.web_alloc(m.length);
  u8().set(r, rp); u8().set(m, mp);
  const ok = ex.web_init(size.w, size.h, size.s, ac.sampleRate, rp, r.length, mp, m.length);
  ex.web_dealloc(rp, r.length); ex.web_dealloc(mp, m.length);
  if (!ok) { fatal('3DAW failed to start (see the console).'); return; }

  gpu = new Gpu();
  await gpu.init();
  ready = true;
  installInput();
  startAudio(ac, module).catch((e) => console.error('audio:', e));
  requestAnimationFrame(frame);
  const q = new URLSearchParams(location.search);
  if (q.has('demo')) {
    const { demoFiles } = await import('./demo.js');
    await ingest(await demoFiles());
  } else if (!q.has('fresh')) {
    await restoreLast();
  }
  setInterval(() => autosave().catch((e) => console.warn('autosave:', e)), 3000);
  import('./tour.js').then((t) => t.maybeStartTour()).catch((e) => console.warn('tour:', e));
  if (reportOn) setTimeout(async () => {
    let shot = 0;
    try { shot = await fetch('__shots/browser-' + browser + '.png', { method: 'PUT', body: await snapshot() }).then((r) => r.status); } catch (e) { errors.push('snapshot: ' + e.message); }
    report({ loaded: true, frames, audio: audio ? { state: audio.ac.state, rate: audio.ac.sampleRate, worklet: !!audio.ready, cycles: audio.cycles || 0 } : null, shot, sab: sabOk, tracks: JSON.parse(str(ex.web_tree(), ex.web_tree_len())).nodes.filter((n) => n.role === 'track').length });
  }, 6000);
  window.addEventListener('pagehide', () => { autosave().catch(() => {}); });
}

// ------------------------------------------------------------------ persistence (IndexedDB)
// Every project is autosaved (3 s after a change) into IndexedDB: its project.json and media,
// media written once (they never change under the same name). "Recent" lists them; a reload
// reopens the last one. Same files as Save, so a restored project is the saved project.

let db = null;
let current = null; // { id, folder }
function idb() {
  if (db) return Promise.resolve(db);
  return new Promise((res, rej) => {
    const r = indexedDB.open('3daw', 1);
    r.onupgradeneeded = () => {
      r.result.createObjectStore('projects', { keyPath: 'id' });
      r.result.createObjectStore('files');
    };
    r.onsuccess = () => { db = r.result; res(db); };
    r.onerror = () => rej(r.error);
  });
}
function tx(stores, mode, f) {
  return idb().then((d) => new Promise((res, rej) => {
    const t = d.transaction(stores, mode);
    const out = f(t);
    t.oncomplete = () => res(out instanceof IDBRequest ? out.result : out);
    t.onerror = () => rej(t.error);
    t.onabort = () => rej(t.error);
  }));
}
const reqP = (r) => new Promise((res, rej) => { r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error); });

function folderNow() { return str(ex.web_folder(), ex.web_folder_len()); }
function displayName(folder) { return folder.split('/').pop().replace(/\.3daw$/, ''); }

let saving = false;
async function autosave() {
  if (!ready || saving) return;
  const folder = folderNow();
  if (!current || current.folder !== folder) current = { id: crypto.randomUUID(), folder };
  if (!ex.web_autosave()) return;
  saving = true;
  try {
    const list = str(ex.web_autosave_files(), ex.web_autosave_files_len()).split('\n').filter(Boolean).map((l) => l.split('\t'));
    const base = folder.replace(/^\//, '');
    const rec = (await tx(['projects'], 'readonly', (t) => t.objectStore('projects').get(current.id))) || { id: current.id, files: {} };
    const files = {};
    const writes = [];
    for (const [path, size] of list) {
      const rel = path.slice(base.length + 1);
      files[rel] = Number(size);
      // media and sealed history segments never change under the same name: written once
      const media = rel.startsWith('media/') || /^history\/seg-\d+\.seg$/.test(rel);
      if (media && rec.files[rel] === Number(size)) continue; // already stored
      const n = Number(size);
      const p = withStr(path, (pp, pn) => ex.web_fs_get(pp, pn));
      const bytes = new Uint8Array(n);
      if (p) bytes.set(new Uint8Array(memory.buffer, p, n));
      writes.push([current.id + '/' + rel, bytes]);
    }
    await tx(['projects', 'files'], 'readwrite', (t) => {
      const fs = t.objectStore('files');
      for (const [k, v] of writes) fs.put(v, k);
      for (const rel of Object.keys(rec.files)) if (!(rel in files)) fs.delete(current.id + '/' + rel);
      t.objectStore('projects').put({ id: current.id, name: displayName(folder), folder, updated: Date.now(), files });
    });
    localStorage.setItem('3daw:last', current.id);
  } finally { saving = false; }
}

async function listProjects() {
  const all = await tx(['projects'], 'readonly', (t) => t.objectStore('projects').getAll());
  return (all || []).sort((a, b) => b.updated - a.updated);
}

async function restore(id) {
  const rec = await tx(['projects'], 'readonly', (t) => t.objectStore('projects').get(id));
  if (!rec) return false;
  const folder = 'restored/' + id.slice(0, 8) + '/' + rec.folder.split('/').pop();
  const store = (await idb()).transaction(['files'], 'readonly').objectStore('files');
  const entries = await Promise.all(Object.keys(rec.files).map(async (rel) => [rel, await reqP(store.get(id + '/' + rel))]));
  for (const [rel, bytes] of entries) if (bytes) withStr(folder + '/' + rel, (pp, pn) => withBytes(bytes, (dp, dn) => ex.web_fs_put(pp, pn, dp, dn)));
  if (!withStr(folder, (p, n) => ex.web_open(p, n))) return false;
  current = { id, folder: folderNow() };
  localStorage.setItem('3daw:last', id);
  say(0, 'Restored ' + rec.name + ' (autosaved ' + new Date(rec.updated).toLocaleString() + ')');
  return true;
}

async function restoreLast() {
  const id = localStorage.getItem('3daw:last');
  if (!id) return;
  try { await restore(id); } catch (e) { console.warn('restore:', e); }
}

async function removeProject(id) {
  const rec = await tx(['projects'], 'readonly', (t) => t.objectStore('projects').get(id));
  await tx(['projects', 'files'], 'readwrite', (t) => {
    for (const rel of Object.keys(rec?.files || {})) t.objectStore('files').delete(id + '/' + rel);
    t.objectStore('projects').delete(id);
  });
  if (localStorage.getItem('3daw:last') === id) localStorage.removeItem('3daw:last');
}

async function showRecent() {
  const el = $('recent');
  if (el.style.display === 'block') { el.style.display = 'none'; return; }
  const list = await listProjects();
  el.innerHTML = '';
  if (!list.length) el.innerHTML = '<div class="empty">No projects yet: they are kept here automatically as you work.</div>';
  for (const p of list) {
    const row = document.createElement('div');
    row.className = 'row';
    const name = document.createElement('span');
    name.className = 'name';
    name.textContent = p.name + (current?.id === p.id ? '  (open)' : '');
    const when = document.createElement('span');
    when.className = 'dim';
    when.textContent = new Date(p.updated).toLocaleString();
    const x = document.createElement('span');
    x.className = 'x';
    x.textContent = '×';
    x.title = 'Remove from this browser';
    x.onclick = async (e) => { e.stopPropagation(); await removeProject(p.id); el.style.display = 'none'; showRecent(); };
    row.onclick = async () => { el.style.display = 'none'; await autosave().catch(() => {}); await restore(p.id); };
    row.append(name, when, x);
    el.append(row);
  }
  el.style.display = 'block';
}

function measure() {
  const rect = canvas.getBoundingClientRect();
  const s = window.devicePixelRatio || 1;
  const w = Math.max(1, rect.width), h = Math.max(1, rect.height);
  if (w === size.w && h === size.h && s === size.s) return false;
  size = { w, h, s };
  canvas.width = Math.round(w * s);
  canvas.height = Math.round(h * s);
  return true;
}

const cursors = ['default', 'ew-resize', 'ns-resize', 'pointer', 'grab', 'grabbing'];
let lastCursor = -1;

let frames = 0;
function frame() {
  frames++;
  if (measure()) ex.web_resize(size.w, size.h, size.s);
  const n = ex.web_frame();
  gpu.uploads();
  gpu.draw(n, canvas.width, canvas.height);
  const cur = ex.web_cursor();
  if (cur !== lastCursor) { canvas.style.cursor = cursors[cur] || 'default'; lastCursor = cur; }
  outputs();
  requestAnimationFrame(frame);
}

/** Clipboard text and downloads the wasm side produced. */
function outputs() {
  if (ex.web_download_len()) takeDownload();
  const act = ex.web_take_page_action();
  if (act === 1) $('fileOpen').click(); else if (act === 2) $('dirOpen').click();
  else if (act === 4) $('missingFile').click(); // D120 Locate… / Replace…
  else if (act === 5) $('missingDir').click(); // D120 Search Folder…
  else if (act === 6) $('patternOpen').click(); // D94 Import patterns
  if (act === 3 || ex.web_wants_input()) connectInput();
  if (ex.web_wants_midi()) connectMidi();
  const cl = ex.web_clipboard_len();
  if (cl) { const t = str(ex.web_clipboard_ptr(), cl); ex.web_clipboard_done(); navigator.clipboard?.writeText(t).catch(() => {}); }
}

function takeDownload() {
  const n = ex.web_download_len();
  if (!n) return;
  const data = new Uint8Array(n);
  data.set(new Uint8Array(memory.buffer, ex.web_download_ptr(), n));
  const name = str(ex.web_download_name(), ex.web_download_name_len());
  const mime = str(ex.web_download_mime(), ex.web_download_mime_len());
  ex.web_download_done();
  window.tdaw.lastDownload = { name, mime, size: n, bytes: data };
  const url = URL.createObjectURL(new Blob([data], { type: mime }));
  const a = document.createElement('a');
  a.href = url; a.download = name;
  document.body.appendChild(a); a.click(); a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 30000);
}

// ------------------------------------------------------------------ audio (AudioWorklet)

async function startAudio(ac, module) {
  await ac.audioWorklet.addModule('worklet.js');
  const block = ex.web_thread_alloc();
  const node = new AudioWorkletNode(ac, 'tdaw', {
    numberOfOutputs: 1, outputChannelCount: [2],
    numberOfInputs: 1, channelCount: 2, channelCountMode: 'explicit',
    processorOptions: { module, memory, block, out0: ex.web_audio_out(0), out1: ex.web_audio_out(1), in0: ex.web_audio_in(0), in1: ex.web_audio_in(1) },
  });
  node.port.onmessage = (e) => { if (e.data?.error) { console.error('3DAW audio:', e.data.error); say(2, 'Audio: ' + e.data.error); } if (e.data?.cycles) audio.cycles = e.data.cycles; if (e.data?.ready) audio.ready = true; };
  node.connect(ac.destination);
  audio = { ac, node };
  const btn = $('audio');
  const sync = () => { const on = ac.state === 'running'; btn.textContent = on ? 'Audio on' : 'Audio off'; btn.classList.toggle('on', on); };
  ac.onstatechange = sync;
  sync();
  btn.onclick = () => (ac.state === 'running' ? ac.suspend() : ac.resume());
  const mon = $('monitor');
  mon.onclick = () => { const on = !mon.classList.contains('on'); mon.classList.toggle('on', on); mon.textContent = on ? 'Monitor on' : 'Monitor off'; ex.web_set_monitor(on ? 1 : 0); };
  $('midi').onclick = () => connectMidi(true);
  // the recorder's disk work and take polling also run while the tab is hidden (rAF stops)
  setInterval(() => { if (document.hidden) ex.web_tick(); }, 100);
  const resume = () => { if (ac.state !== 'running') ac.resume(); };
  canvas.addEventListener('pointerdown', resume, { once: true });
  window.addEventListener('keydown', resume, { once: true });
}

function say(sev, text) { withStr(text, (p, n) => ex.web_say(sev, p, n)); }

// ------------------------------------------------------------------ live input (recording)
// Connected when a track is armed (or Record is pressed): the browser asks for the microphone
// once. Raw signal: no echo cancellation, noise suppression or auto gain.
let input = null;
async function connectInput(source) {
  if (!audio || (input && !source)) return;
  if (input === 'pending') return;
  try {
    let node = source;
    if (!node) {
      input = 'pending';
      const stream = await navigator.mediaDevices.getUserMedia({ audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false, channelCount: 2 } });
      node = audio.ac.createMediaStreamSource(stream);
      const t = stream.getAudioTracks()[0];
      say(0, 'Input: ' + (t?.label || 'microphone') + ' (armed audio tracks record it)');
    }
    if (input && input.disconnect) input.disconnect();
    node.connect(audio.node);
    input = node;
  } catch (e) {
    input = null;
    say(2, 'No audio input: ' + (e.message || e) + ' (allow the microphone for this site to record)');
  }
}

// ------------------------------------------------------------------ Web MIDI
let midi = null;
async function connectMidi(user) {
  if (midi) { if (user) say(0, 'MIDI inputs: ' + ([...midi.inputs.values()].map((i) => i.name).join(', ') || 'none')); return; }
  if (!navigator.requestMIDIAccess) { if (user) say(1, 'This browser has no Web MIDI (Chrome, Edge and Firefox do; Safari does not)'); midi = 'none'; return; }
  midi = 'pending';
  try {
    const access = await navigator.requestMIDIAccess({ sysex: false });
    const ports = [];
    const wire = () => {
      for (const inp of access.inputs.values()) {
        let i = ports.indexOf(inp.id);
        if (i < 0) { if (ports.length >= 16) continue; ports.push(inp.id); i = ports.length - 1; }
        withStr(inp.name || ('MIDI ' + (i + 1)), (p, n) => ex.web_midi_port(i, p, n));
        inp.onmidimessage = (ev) => withBytes(ev.data, (p, n) => ex.web_midi_in(i, p, n));
      }
    };
    wire();
    access.onstatechange = wire;
    midi = access;
    say(0, 'MIDI inputs: ' + ([...access.inputs.values()].map((i) => i.name).join(', ') || 'none connected'));
  } catch (e) {
    midi = null;
    say(2, 'Web MIDI not available: ' + (e.message || e));
  }
}

// ------------------------------------------------------------------ input

function mods(e) {
  let m = 0;
  if (e.shiftKey) m |= 1;
  if (e.altKey) m |= 2;
  if (isMac ? e.metaKey : e.ctrlKey) m |= 8; // cmd
  if (isMac && e.ctrlKey) m |= 4;
  return m;
}

let keyIndex = null;
const named = { Space: 'space', Delete: 'delete', Backspace: 'backspace', Escape: 'escape', Enter: 'enter', NumpadEnter: 'enter', Home: 'home',
  ArrowLeft: 'left', ArrowRight: 'right', ArrowUp: 'up', ArrowDown: 'down', Equal: 'equal', NumpadAdd: 'equal', Minus: 'minus', NumpadSubtract: 'minus',
  Tab: 'tab', Slash: 'slash', F1: 'f1', F2: 'f2', F3: 'f3', F4: 'f4', F5: 'f5', F6: 'f6', F7: 'f7', F8: 'f8', F9: 'f9', F10: 'f10', F11: 'f11', F12: 'f12' };
function keyOf(code) {
  let n = named[code];
  if (!n && code.startsWith('Key')) n = code.slice(3).toLowerCase();
  if (!n && code.startsWith('Digit')) n = 'digit' + code.slice(5);
  const i = keyIndex.get(n);
  return i === undefined ? keyIndex.get('other') : i;
}

function installInput() {
  keyIndex = new Map(str(ex.web_key_names(), ex.web_key_names_len()).split(',').map((k, i) => [k, i]));
  const pos = (e) => { const r = canvas.getBoundingClientRect(); return [e.clientX - r.left, e.clientY - r.top]; };
  let last = { t: 0, x: 0, y: 0, n: 0 };
  canvas.addEventListener('pointerdown', (e) => {
    canvas.focus();
    canvas.setPointerCapture(e.pointerId);
    const [x, y] = pos(e);
    const near = performance.now() - last.t < 400 && Math.abs(x - last.x) < 5 && Math.abs(y - last.y) < 5;
    last = { t: performance.now(), x, y, n: near ? last.n + 1 : 1 };
    ex.web_pointer(0, x, y, mods(e), last.n, e.button === 2 ? 2 : 0);
    e.preventDefault();
  });
  canvas.addEventListener('pointermove', (e) => { const [x, y] = pos(e); ex.web_pointer(1, x, y, mods(e), 0, 0); });
  canvas.addEventListener('pointerup', (e) => { const [x, y] = pos(e); ex.web_pointer(2, x, y, mods(e), 0, 0); });
  canvas.addEventListener('contextmenu', (e) => e.preventDefault());
  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    const [x, y] = pos(e);
    if (e.ctrlKey) { ex.web_magnify(x, y, -e.deltaY * 0.01); return; } // trackpad pinch arrives as ctrl+wheel
    const k = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? 400 : 1;
    ex.web_scroll(x, y, e.deltaX * k, e.deltaY * k, mods(e));
  }, { passive: false });

  window.addEventListener('keydown', (e) => {
    if (e.target instanceof HTMLInputElement) return;
    const m = mods(e);
    const cmd = (m & 8) !== 0;
    // web-only file commands (the desktop has these in its menu bar)
    if (cmd && e.code === 'KeyO') { e.preventDefault(); $('fileOpen').click(); return; }
    if (cmd && e.code === 'KeyS') { e.preventDefault(); doSave(); return; }
    if (cmd && e.shiftKey && e.code === 'KeyE') { e.preventDefault(); doExport(); return; }
    if (cmd && (e.code === 'KeyQ' || e.code === 'KeyW')) return; // browser
    // D115 keys as in Live: ⌘R renames, ⇧⌘R opens the render dialog (not the browser's reload:
    // the project is autosaved anyway); F1–F8 toggle the activators of tracks 1–8
    ex.web_key(keyOf(e.code), m);
    if (!cmd && !(m & 4) && e.key.length >= 1 && [...e.key].length === 1) withStr(e.key, (p, n) => ex.web_text(p, n));
    if (cmd || ['Tab', 'Space', 'Backspace', 'ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Slash', 'Quote', 'F1', 'F2', 'F3', 'F4', 'F5', 'F6', 'F7', 'F8', 'F12'].includes(e.code)) e.preventDefault();
  });
  window.addEventListener('paste', (e) => { const t = e.clipboardData?.getData('text/plain'); if (t) withStr(t, (p, n) => ex.web_text(p, n)); });

  // drag and drop: audio files land where dropped (track + time), projects / sets open
  const dropEl = $('drop');
  window.addEventListener('dragover', (e) => { e.preventDefault(); dropEl.style.display = 'block'; });
  window.addEventListener('dragleave', (e) => { if (!e.relatedTarget) dropEl.style.display = 'none'; });
  window.addEventListener('drop', async (e) => {
    e.preventDefault();
    dropEl.style.display = 'none';
    const [x, y] = pos(e);
    const items = [...(e.dataTransfer.items || [])].map((i) => i.webkitGetAsEntry?.()).filter(Boolean);
    const files = [];
    for (const it of items) await walk(it, '', files);
    await ingest(files, { x, y });
  });

  $('open').onclick = () => $('fileOpen').click();
  $('recentBtn').onclick = showRecent;
  document.addEventListener('pointerdown', (e) => { if (!e.target.closest('#recent') && e.target.id !== 'recentBtn') $('recent').style.display = 'none'; });
  $('openDir').onclick = () => $('dirOpen').click();
  $('save').onclick = doSave;
  $('export').onclick = doExport;
  $('fileOpen').onchange = async (e) => { await ingest([...e.target.files].map((f) => ({ file: f, rel: f.name }))); e.target.value = ''; };
  $('missingFile').onchange = async (e) => { const f = e.target.files[0]; e.target.value = ''; if (f) await missingFile(f); };
  $('missingDir').onchange = async (e) => { const fs = [...e.target.files]; e.target.value = ''; if (fs.length) await missingFolder(fs.map((f) => ({ file: f, rel: f.webkitRelativePath || f.name }))); };
  $('patternOpen').onchange = async (e) => {
    const fs = [...e.target.files]; e.target.value = '';
    const dir = 'uploads/' + ex.web_next_upload_dir();
    const paths = [];
    for (const f of fs) { const p = dir + '/' + f.name; const b = new Uint8Array(await f.arrayBuffer()); withStr(p, (pp, pn) => withBytes(b, (dp, dn) => ex.web_fs_put(pp, pn, dp, dn))); paths.push(p); }
    withStr(paths.join('\n'), (p, n) => ex.web_pattern_import(p, n));
  };
  $('dirOpen').onchange = async (e) => { await ingest([...e.target.files].map((f) => ({ file: f, rel: f.webkitRelativePath || f.name }))); e.target.value = ''; };
  // "?" = the in-app shortcuts overlay (same as ⌘? / Ctrl+?: Shift + cmd + slash); Tour replays the tour
  $('help').onclick = () => { ex.web_key(keyIndex.get('slash'), 1 | 8); canvas.focus(); };
  $('tourBtn').onclick = () => import('./tour.js').then((t) => t.startTour());
  const info = $('info');
  info.title = str(ex.web_desktop_only(), ex.web_desktop_only_len());
  info.onclick = () => say(0, info.title);
}

function walk(entry, prefix, out) {
  return new Promise((resolve) => {
    if (entry.isFile) entry.file((f) => { out.push({ file: f, rel: prefix + f.name }); resolve(); }, () => resolve());
    else if (entry.isDirectory) {
      const r = entry.createReader();
      const all = [];
      const next = () => r.readEntries(async (es) => {
        if (!es.length) { for (const c of all) await walk(c, prefix + entry.name + '/', out); resolve(); return; }
        all.push(...es); next();
      }, () => resolve());
      next();
    } else resolve();
  });
}

const audioExt = /\.(wav|wave)$/i;
const decodeExt = /\.(mp3|m4a|aac|ogg|oga|opus|flac|aif|aiff|webm)$/i;
const keepExt = /\.(json|als|zip|wav|wave|aif|aiff|mp3|m4a|aac|ogg|oga|opus|flac|mid|midi|clap|vst3)$/i;

/** Puts picked/dropped files into the wasm MemFs, then opens a project/set or imports audio. */
async function ingest(files, at) {
  if (!files.length) return;
  const dir = 'uploads/' + ex.web_next_upload_dir();
  const put = (rel, bytes) => withStr(dir + '/' + rel, (pp, pn) => withBytes(bytes, (dp, dn) => ex.web_fs_put(pp, pn, dp, dn)));
  let project = null, set = null, zipf = null;
  const audioPaths = [];
  for (const { file, rel } of files) {
    if (!keepExt.test(rel) && !rel.endsWith('project.json')) continue;
    let bytes = new Uint8Array(await file.arrayBuffer());
    let name = rel;
    if (decodeExt.test(rel) && !/\.aiff?$/i.test(rel) && !(set || files.some((f) => /\.als$/i.test(f.rel)))) {
      try { bytes = encodeWav(await audio.ac.decodeAudioData(bytes.buffer.slice(0))); name = rel.replace(decodeExt, '.wav'); } catch (err) { say(2, `Could not decode ${rel}: ${err.message}`); continue; }
    }
    put(name, bytes);
    const full = dir + '/' + name;
    if (/(^|\/)project\.json$/.test(name)) { const d = full.slice(0, -'/project.json'.length); if (!project || d.length < project.length) project = d; }
    else if (/\.als$/i.test(name)) { if (!set || full.length < set.length) set = full; }
    else if (/\.zip$/i.test(name)) zipf = full;
    else if (audioExt.test(name) || /\.(mid|midi)$/i.test(name)) audioPaths.push(full);
  }
  const open = project || set || zipf;
  if (open) { withStr(open, (p, n) => ex.web_open(p, n)); return; }
  if (!audioPaths.length) { say(1, 'Nothing to open: pick a .3daw folder/zip, an .als, or audio files'); return; }
  const x = at ? at.x : -1, y = at ? at.y : -1;
  withStr(audioPaths.join('\n'), (p, n) => (at ? ex.web_drop(x, y, p, n) : ex.web_import(p, n)));
}

/** Float32 WAV (what the desktop's decoder writes for mp3/m4a/ogg before import). */
function encodeWav(buf) {
  const ch = buf.numberOfChannels, n = buf.length, sr = buf.sampleRate;
  const data = new ArrayBuffer(44 + n * ch * 4);
  const v = new DataView(data);
  const w4 = (o, s) => { for (let i = 0; i < 4; i++) v.setUint8(o + i, s.charCodeAt(i)); };
  w4(0, 'RIFF'); v.setUint32(4, 36 + n * ch * 4, true); w4(8, 'WAVE');
  w4(12, 'fmt '); v.setUint32(16, 16, true); v.setUint16(20, 3, true); v.setUint16(22, ch, true);
  v.setUint32(24, sr, true); v.setUint32(28, sr * ch * 4, true); v.setUint16(32, ch * 4, true); v.setUint16(34, 32, true);
  w4(36, 'data'); v.setUint32(40, n * ch * 4, true);
  const out = new Float32Array(data, 44);
  const chans = [...Array(ch)].map((_, c) => buf.getChannelData(c));
  for (let i = 0; i < n; i++) for (let c = 0; c < ch; c++) out[i * ch + c] = chans[c][i];
  return new Uint8Array(data);
}

/** D120: bytes of an audio file as the wasm reads them (WAV kept; mp3/m4a/ogg/flac decoded). */
async function audioBytes(file, rel) {
  let bytes = new Uint8Array(await file.arrayBuffer());
  if (decodeExt.test(rel) && !/\.aiff?$/i.test(rel)) {
    bytes = encodeWav(await audio.ac.decodeAudioData(bytes.buffer.slice(0)));
    rel = rel.replace(decodeExt, '.wav');
  }
  return { bytes, rel };
}

/** Locate… / Replace…: the picked file into the MemFs, then the wasm relinks the row. */
async function missingFile(file) {
  const dir = 'uploads/' + ex.web_next_upload_dir();
  try {
    const { bytes, rel } = await audioBytes(file, file.name);
    const p = dir + '/' + rel;
    withStr(p, (pp, pn) => withBytes(bytes, (dp, dn) => ex.web_fs_put(pp, pn, dp, dn)));
    withStr(p, (pp, pn) => ex.web_missing_file(pp, pn));
  } catch (err) { say(2, `Could not read ${file.name}: ${err.message || err}`); }
}

/** Search Folder…: the folder's audio files into the MemFs, then the wasm searches them. */
async function missingFolder(files) {
  const dir = 'uploads/' + ex.web_next_upload_dir();
  for (const { file, rel } of files) {
    if (!/\.(wav|wave|aif|aiff|mp3|m4a|aac|ogg|oga|opus|flac)$/i.test(rel)) continue;
    try {
      const a = await audioBytes(file, rel);
      withStr(dir + '/' + a.rel, (pp, pn) => withBytes(a.bytes, (dp, dn) => ex.web_fs_put(pp, pn, dp, dn)));
    } catch (err) { console.warn('missing: skipped', rel, err); }
  }
  withStr(dir, (p, n) => ex.web_missing_folder(p, n));
}

function doSave() { if (ready && ex.web_save()) takeDownload(); }
function doExport() { if (ready && ex.web_export_wav()) takeDownload(); }
// MP3 (our own encoder in the wasm): kbps 128–320, CBR.
function doExportMp3(kbps) { if (ready && ex.web_export_mp3(kbps || 320)) takeDownload(); }

boot().catch((e) => { console.error(e); errors.push(String(e.message || e)); setTimeout(() => report({ loaded: false }), 100); fatal('3DAW failed to start: ' + String(e.message || e).replace(/</g, '&lt;')); });
