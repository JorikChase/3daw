// `?demo`: builds a small Ableton set in the browser (synthesised drums, bass, pad as WAVs in
// Samples/ + a Demo.als that references them) and opens it through the same path as
// "Open folder…" → src/io/als.zig. For screenshots, testers and smoke tests; no downloads.
async function wav(render, secs) {
  const sr = 48000, oc = new OfflineAudioContext(1, Math.round(sr * secs), sr);
  render(oc);
  const buf = await oc.startRendering();
  const n = buf.length, dv = new DataView(new ArrayBuffer(44 + n * 2));
  const w4 = (o, s) => { for (let i = 0; i < 4; i++) dv.setUint8(o + i, s.charCodeAt(i)); };
  w4(0, 'RIFF'); dv.setUint32(4, 36 + n * 2, true); w4(8, 'WAVE'); w4(12, 'fmt '); dv.setUint32(16, 16, true); dv.setUint16(20, 1, true); dv.setUint16(22, 1, true);
  dv.setUint32(24, sr, true); dv.setUint32(28, sr * 2, true); dv.setUint16(32, 2, true); dv.setUint16(34, 16, true); w4(36, 'data'); dv.setUint32(40, n * 2, true);
  const d = buf.getChannelData(0);
  for (let i = 0; i < n; i++) dv.setInt16(44 + i * 2, Math.max(-1, Math.min(1, d[i])) * 32767, true);
  return new Uint8Array(dv.buffer);
}

export async function demoFiles() {
  const bpm = 124, beat = 60 / bpm, len = 16 * beat;
  const drums = await wav((oc) => {
    for (let b = 0; b < 16; b++) {
      const t = b * beat;
      const o = oc.createOscillator(); o.frequency.setValueAtTime(150, t); o.frequency.exponentialRampToValueAtTime(40, t + 0.2);
      const g = oc.createGain(); g.gain.setValueAtTime(0.9, t); g.gain.exponentialRampToValueAtTime(0.001, t + 0.35);
      o.connect(g); g.connect(oc.destination); o.start(t); o.stop(t + 0.4);
      const nb = oc.createBuffer(1, 4800, 48000), nd = nb.getChannelData(0);
      for (let i = 0; i < nd.length; i++) nd[i] = (Math.random() * 2 - 1) * Math.exp(-i / 600);
      const s = oc.createBufferSource(); s.buffer = nb; const hg = oc.createGain(); hg.gain.value = 0.25;
      s.connect(hg); hg.connect(oc.destination); s.start(t + beat / 2);
    }
  }, len);
  const bass = await wav((oc) => {
    [41, 41, 44, 39].forEach((m, i) => { for (let k = 0; k < 4; k++) {
      const t = (i * 4 + k) * beat;
      const o = oc.createOscillator(); o.type = 'sawtooth'; o.frequency.value = 440 * 2 ** ((m - 69) / 12);
      const f = oc.createBiquadFilter(); f.frequency.setValueAtTime(1200, t); f.frequency.exponentialRampToValueAtTime(200, t + 0.4);
      const g = oc.createGain(); g.gain.setValueAtTime(0.5, t); g.gain.exponentialRampToValueAtTime(0.01, t + 0.45);
      o.connect(f); f.connect(g); g.connect(oc.destination); o.start(t); o.stop(t + 0.48);
    } });
  }, len);
  const pad = await wav((oc) => {
    [57, 60, 64].forEach((m) => {
      const o = oc.createOscillator(); o.type = 'triangle'; o.frequency.value = 440 * 2 ** ((m - 69) / 12);
      const g = oc.createGain(); g.gain.setValueAtTime(0, 0); g.gain.linearRampToValueAtTime(0.2, 2); g.gain.linearRampToValueAtTime(0.05, len);
      o.connect(g); g.connect(oc.destination); o.start();
    });
  }, len);
  const frames = Math.round(len * 48000);
  const clip = (id, t, name, rel, color) => `<AudioClip Id="${id}" Time="${t}"><CurrentStart Value="${t}"/><CurrentEnd Value="${t + 16}"/><Loop><LoopStart Value="0"/><LoopEnd Value="16"/><StartRelative Value="0"/><LoopOn Value="false"/></Loop><Name Value="${name}"/><Color Value="${color}"/><IsWarped Value="true"/><SampleRef><FileRef><RelativePath Value="${rel}"/><Path Value=""/></FileRef><DefaultDuration Value="${frames}"/><DefaultSampleRate Value="48000"/></SampleRef><WarpMarkers><WarpMarker Id="0" SecTime="0" BeatTime="0"/><WarpMarker Id="1" SecTime="${len.toFixed(6)}" BeatTime="16"/></WarpMarkers></AudioClip>`;
  const track = (id, name, color, clips) => `<AudioTrack Id="${id}"><Name><EffectiveName Value="${name}"/></Name><Color Value="${color}"/><DeviceChain><Mixer><Volume><Manual Value="0.8"/></Volume></Mixer><MainSequencer><Sample><ArrangerAutomation><Events>${clips}</Events></ArrangerAutomation></Sample></MainSequencer></DeviceChain></AudioTrack>`;
  const xml = '<?xml version="1.0" encoding="UTF-8"?><Ableton MajorVersion="5" MinorVersion="12.0_12203" Creator="3DAW web demo"><LiveSet><Tracks>' +
    track(2, 'Drums', 17, clip(0, 0, 'Beat', 'Samples/drums.wav', 17) + clip(1, 16, 'Beat', 'Samples/drums.wav', 17) + clip(2, 48, 'Beat', 'Samples/drums.wav', 17)) +
    track(3, 'Bass', 24, clip(0, 16, 'Bassline', 'Samples/bass.wav', 24) + clip(1, 32, 'Bassline', 'Samples/bass.wav', 24) + clip(2, 48, 'Bassline', 'Samples/bass.wav', 24)) +
    track(4, 'Pad', 9, clip(0, 0, 'Chords', 'Samples/pad.wav', 9) + clip(1, 32, 'Chords', 'Samples/pad.wav', 9)) +
    `</Tracks><MainTrack><DeviceChain><Mixer><Tempo><Manual Value="${bpm}"/></Tempo><TimeSignature><Manual Value="201"/></TimeSignature></Mixer></DeviceChain></MainTrack></LiveSet></Ableton>`;
  return [
    { file: new File([new TextEncoder().encode(xml)], 'Demo.als'), rel: 'Demo Project/Demo.als' },
    { file: new File([drums], 'drums.wav'), rel: 'Demo Project/Samples/drums.wav' },
    { file: new File([bass], 'bass.wav'), rel: 'Demo Project/Samples/bass.wav' },
    { file: new File([pad], 'pad.wav'), rel: 'Demo Project/Samples/pad.wav' },
  ];
}
