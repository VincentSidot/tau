#!/usr/bin/env node
// Bakes the sounds of `tau chat` from those of tau-studio, which is where they are composed.
// The films of the terminal have cuts of their own: they are read from films.zig, so that what
// is heard lands on what is seen. Nothing is played.
//
//   node tools/bake_sounds.mjs <tau-studio checkout> [folder for wav files, to listen]
//
// Writes src/cli/sounds/<name>.snd at 24 kHz, see sound_codec.zig.
// Run it again whenever the sounds or the length of the shots change.
import fs from "node:fs";
import path from "node:path";
import { createRequire, stripTypeScriptTypes } from "node:module";

const [studio, listen] = process.argv.slice(2);
if (!studio) { console.error("usage: node tools/bake_sounds.mjs <tau-studio checkout> [wav folder]"); process.exit(2); }
const lib = path.resolve(studio, "web/lib"), root = path.resolve(import.meta.dirname, ".."), dest = path.join(root, "src/cli/sounds");
const { render } = await import(path.join(lib, "voice/render.ts")), { voice } = await import(path.join(lib, "voice/index.ts"));
const FRAME = 0.08, TEAR = 0.115;

// The shots, as films.zig has them.
const zig = fs.readFileSync(path.join(root, "src/tui/widgets/films.zig"), "utf8");
const cutsOf = (name) => {
  const line = zig.match(new RegExp(`\\.${name} => &\\.\\{(.*)\\},\\n`));
  if (!line) throw new Error(`no film ${name} in films.zig`);
  let t = 0;
  return [0, ...[...line[1].matchAll(/\.frames = (\d+)/g)].map((m) => (t += +m[1]))].map((n) => n * FRAME);
};
/** `marks`: where each part of the sound begins, then the end. `tear`: the parts whose picture tears. */
const brief = (kind, marks, { cues = [], tear = [1, 2], out = 0.32 } = {}) => ({
  kind, cues, out, seed: 1, end: marks.at(-1), glitches: [],
  beats: marks.slice(0, -1).map((at, i) => ({ at, end: marks[i + 1], tear: tear.includes(i) ? TEAR : 0, slip: 0 })),
});
const films = {
  // The opening of the terminal has fewer shots than the one of the studio: what has no picture of
  // its own (the eye, the lines) becomes the rise into the cut that follows it.
  opening() {
    const [, stream, sun, wall, , tau, ready, , end] = cutsOf("opening"), eye = sun + 4 * FRAME, lines = tau + 3 * FRAME;
    return brief("wake", [0, stream / 2, sun, eye, eye, wall, tau, lines, ready, end], { cues: [stream, sun - FRAME], tear: [2, 5, 6, 8], out: 0.4 });
  },
  model() { const [, word, rest, , end] = cutsOf("model"); return brief("model", [0, word, rest, end]); },
  split() { const [, go, word, rest, end] = cutsOf("split"); return brief("crew", [0, word, rest, end], { cues: [0, 1, 2].map((i) => go + i * 2 * FRAME) }); },
  done() { const [, word, rest, , end] = cutsOf("done"); return brief("done", [0, word, rest, end], { cues: [1, 2, 3, 4, 5].map((i) => (i * word) / 6), out: 0.48 }); },
  picture() { const [, word, rest, end] = cutsOf("picture"); return brief("imagine", [0, word, rest, end]); },
};
/** The small ones: how loud against the films, and what the synth of the studio is asked. */
const small = {
  ask: [1, (s) => s.scene("ask")], halt: [1, (s) => s.glitch()],
  send: [0.55, (s) => s.send()], space: [0.4, (s) => s.space("chat")], land: [0.55, (s) => s.land(true)], refuse: [0.55, (s) => s.refuse()],
  press: [0.35, (s) => s.press()], tick: [0.4, (s) => s.tick(0.5)],
};

const out = {};
for (const [name, make] of Object.entries(films)) { const x = render(make(), voice); out[name] = [x.l, x.r]; }

// The small ones need the audio graph of a browser, which works them out offline.
const { chromium } = createRequire(path.join(path.resolve(studio), "package.json"))("@playwright/test");
const browser = await chromium.launch(), page = await browser.newPage();
await page.addScriptTag({ type: "module", content: `${stripTypeScriptTypes(fs.readFileSync(path.join(lib, "synth.ts"), "utf8"))}\nwindow.synth = createSynth;` });
await page.waitForFunction("window.synth");
for (const [name, [vol, play]] of Object.entries(small)) {
  const got = await page.evaluate(async ([src, vol]) => {
    let a = 7; const dice = () => { a = (a * 16807) % 2147483647; return a / 2147483647; };
    const c = new OfflineAudioContext(1, 48000 * 2, 48000), s = window.synth(c, c.destination, dice);
    // Not at the very start: the compressor needs a moment of silence.
    void c.suspend(0.5).then(() => { (0, eval)(src)(s); void c.resume(); });
    const d = (await c.startRendering()).getChannelData(0).slice(24000); let end = d.length; while (end && Math.abs(d[end - 1]) < 0.001) end--;
    return Array.from(d.slice(0, end), (v) => v * vol);
  }, [play.toString(), vol]);
  out[name] = [Float32Array.from(got)];
}
await browser.close();

/** Half the rate: what is above 11 kHz is taken out first. */
const M = 31, H = Array.from({ length: 2 * M + 1 }, (_, i) => { const k = i - M, w = 0.42 + 0.5 * Math.cos((Math.PI * k) / M) + 0.08 * Math.cos((2 * Math.PI * k) / M), f = 0.46; return w * (k ? Math.sin(Math.PI * f * k) / (Math.PI * k) : f); });
const half = (x) => Float32Array.from({ length: Math.ceil(x.length / 2) }, (_, i) => H.reduce((v, h, k) => v + (x[2 * i + k - M] ?? 0) * h, 0));

const STEPS = Array.from(zigTable("steps")), TURN = Array.from(zigTable("turns"));
/** The tables of the decoder, so that the two can never disagree. */
function zigTable(name) { return fs.readFileSync(path.join(root, "src/cli/sound_codec.zig"), "utf8").match(new RegExp(`const ${name} = [^{]*\\{([^}]*)\\}`))[1].split(",").map((s) => s.trim()).filter(Boolean).map(Number); }
function code(s, x) {
  const step = STEPS[s.i]; let d = x - s.v, n = 0; if (d < 0) { n = 8; d = -d; }
  let q = step >> 3; for (const [bit, w] of [[4, step], [2, step >> 1], [1, step >> 2]]) if (d >= w) { n |= bit; d -= w; q += w; }
  s.v = Math.max(-32768, Math.min(32767, s.v + (n & 8 ? -q : q))); s.i = Math.max(0, Math.min(STEPS.length - 1, s.i + TURN[n & 7]));
  return n;
}
function wav(file, sides, n) {
  const k = sides.length, w = Buffer.alloc(44 + n * 2 * k);
  w.write("RIFF", 0); w.writeUInt32LE(36 + n * 2 * k, 4); w.write("WAVEfmt ", 8); w.writeUInt32LE(16, 16); w.writeUInt16LE(1, 20); w.writeUInt16LE(k, 22); w.writeUInt32LE(24000, 24); w.writeUInt32LE(48000 * k, 28); w.writeUInt16LE(2 * k, 32); w.writeUInt16LE(16, 34); w.write("data", 36); w.writeUInt32LE(n * 2 * k, 40);
  for (let i = 0; i < n; i++) sides.forEach((s, j) => w.writeInt16LE(s[i], 44 + (i * k + j) * 2));
  fs.writeFileSync(file, w);
}
fs.mkdirSync(dest, { recursive: true }); if (listen) fs.mkdirSync(listen, { recursive: true });
let all = 0;
for (const [name, sides] of Object.entries(out)) {
  const x = sides.map(half), n = x[0].length, states = x.map(() => ({ v: 0, i: 0 })), back = x.map(() => new Int16Array(n)), long = sides.length === 2, bytes = Buffer.alloc(1 + n * (long ? 1 : 2));
  let signal = 0, noise = 0, peak = 0; bytes[0] = long ? 2 : 1;
  for (let i = 0; i < n; i++) x.forEach((c, k) => {
    const v = Math.round(Math.max(-1, Math.min(1, c[i])) * 32767);
    if (long) { const nib = code(states[k], v); bytes[1 + i] |= k ? nib << 4 : nib; back[k][i] = states[k].v; } else { bytes.writeInt16LE(v, 1 + 2 * i); back[k][i] = v; }
    signal += v * v; noise += (v - back[k][i]) ** 2; peak = Math.max(peak, Math.abs(v));
  });
  fs.writeFileSync(path.join(dest, `${name}.snd`), bytes); all += bytes.length;
  const power = (l) => l.reduce((a, s) => a + s.reduce((b, v) => b + v * v, 0) / s.length, 0);
  console.log(name.padEnd(9), `${(n / 24000).toFixed(2)} s`.padEnd(8), `${bytes.length} bytes`.padEnd(14), `peak ${(20 * Math.log10(peak / 32767)).toFixed(1)} dB`.padEnd(15), (noise ? `coding noise ${(10 * Math.log10(noise / signal)).toFixed(1)} dB` : "not coded").padEnd(24), `lost above 11 kHz ${((1 - power(x) / power(sides)) * 100).toFixed(2)} %`);
  if (listen) wav(path.join(listen, `${name}.wav`), back, n);
}
console.log(`${all} bytes in all`);
