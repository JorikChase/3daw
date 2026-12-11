// 3DAW audio thread (docs/web/README.md): the AudioWorklet instantiates the same wasm module on
// the same shared memory as the page, gives itself a stack + TLS (web_thread_init), and calls
// web_audio_process → Engine.processCycle every render quantum: the function CoreAudio's IOProc
// calls on the desktop. Never allocates; the graph arrives through the engine's lock-free slot.
class TdawProcessor extends AudioWorkletProcessor {
  constructor(options) {
    super();
    const { module, memory, block, out0, out1, in0, in1 } = options.processorOptions;
    this.memory = memory;
    const now = () => currentTime * 1000;
    const nop = () => 0;
    const str = (p, n) => { const c = new Uint8Array(n); c.set(new Uint8Array(memory.buffer, p, n)); return new TextDecoder().decode(c); };
    try {
      const inst = new WebAssembly.Instance(module, { env: {
        memory,
        web_panic: (p, n) => { const m = str(p, n); console.error('3DAW audio panic:', m); this.port.postMessage({ error: m }); },
        web_log: (l, p, n) => console.log('3DAW audio:', str(p, n)),
        web_now_ms: now,
        web_wall_ms: () => Date.now(),
        clock_gettime_nsec_np: () => BigInt(Math.round(currentTime * 1e9)),
        fopen: nop, fread: nop, fwrite: nop, fclose: nop, mkdir: nop, rename: nop, opendir: nop, readdir: nop, closedir: nop,
      } });
      this.ex = inst.exports;
      this.ex.web_thread_init(block);
      this.port.postMessage({ ready: true });
      this.out0 = out0;
      this.out1 = out1;
      this.in0 = in0;
      this.in1 = in1;
    } catch (e) {
      this.port.postMessage({ error: String(e) });
      this.ex = null;
    }
  }
  process(inputs, outputs) {
    const out = outputs[0];
    if (!this.ex || !out || !out.length) return true;
    const n = out[0].length;
    // live input (microphone / interface via getUserMedia), when connected
    const inp = inputs[0];
    let nin = 0;
    if (inp && inp.length) {
      const buf = this.memory.buffer;
      new Float32Array(buf, this.in0, n).set(inp[0].subarray(0, n));
      if (inp.length > 1) new Float32Array(buf, this.in1, n).set(inp[1].subarray(0, n));
      nin = Math.min(inp.length, 2);
    }
    try {
      this.ex.web_audio_process(n, nin);
    } catch (e) {
      this.port.postMessage({ error: 'audio thread stopped: ' + e });
      this.ex = null;
      return true;
    }
    if ((this.cycles = (this.cycles || 0) + 1) % 375 === 0) this.port.postMessage({ cycles: this.cycles });
    const buf = this.memory.buffer;
    out[0].set(new Float32Array(buf, this.out0, n));
    if (out.length > 1) out[1].set(new Float32Array(buf, this.out1, n));
    return true;
  }
}
registerProcessor('tdaw', TdawProcessor);
