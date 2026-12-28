// Bakes src/tui/assets/mark.bin, the strokes drawn by src/tui/widgets/horizon.zig, from the line of
// tau studio (web/lib/line.ts), so that both show the same mark. Only needed when that line changes:
//   node tools/bake_mark.mjs <tau-studio>/web/lib/line.ts
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const source = process.argv[2];
if (!source) { console.error("usage: node tools/bake_mark.mjs <path to line.ts>"); process.exit(1); }
const { motion, pose, lit, OUTLINES } = await import(pathToFileURL(path.resolve(source)));

const FPS = 6;
/** Seconds after which each state comes back to its start. The order is the one of `horizon.State`. */
const EVERY = { rest: 7, think: 5.2, read: 6, run: 3, write: 6, ask: 3.6, done: 7, failed: 6 };
const LIGHT = { rest: 7, think: 5.2, read: 3.6, run: 3 };

const soft = (v) => { const x = Math.max(0, Math.min(1, v)); return x * x * x * (x * (6 * x - 15) + 10); };
function options(state, t) {
  const u = (t / 6) % 1;
  return {
    pen: state === "write" ? [-0.2 + 1.4 * soft(u * 2 - 1), -0.2 + 1.4 * soft(u * 2)] : null,
    open: state === "ask" ? [0.4, 0.05 + 0.02 * Math.sin((t / 3.6) * 6.28)] : null,
  };
}

/** The rim of the ball and the middle of the line, as strokes on a field 100 wide: [ink, x, y, x, y, ...]. */
function strokes(p, o) {
  const S = p.slip * 4.6, crack = p.slip * 1.6, fault = 3, broken = p.slip > 0.05, out = [];
  const cut = (x, y) => (broken ? [x + (y > fault ? S : -S), y + (y > fault ? crack : -crack)] : [x, y]);
  const near = (x, y) => { let d = 9e9; for (let i = 0; i < p.a.length; i += 4) d = Math.min(d, Math.hypot(p.a[i] - x, p.a[i + 1] - y)); return d < 3.2; };
  let run = null, old = 0;
  const end = () => { if (run && run.length > 4) out.push(run); run = null; };
  for (let i = 0; i <= 180; i++) {
    const a = (i / 180) * Math.PI * 2, x = Math.cos(a) * p.disc, y = Math.sin(a) * p.disc, side = broken ? (y > fault ? 1 : -1) : 0;
    if (side !== old) end();
    old = side;
    if (near(x, y)) end(); else (run ??= [1]).push(...cut(x, y));
  }
  end();
  for (const q of [p.a, p.b]) {
    let hue = 0, at = 0;
    for (let i = 0; i + 4 < q.length; i += 4) {
      const u = q[i + 3], y0 = q[i + 1], y1 = q[i + 5], side = broken ? (y0 > fault ? 1 : -1) : 0;
      const hidden = (o.pen && (u < o.pen[0] || u > o.pen[1])) || (o.open && Math.abs(u - o.open[0]) < o.open[1]);
      if (hidden || (broken && y0 > fault !== y1 > fault)) { end(); continue; }
      const v = lit(p, u) > 0.4 || o.pen ? 2 : 1;
      if (v !== hue || side !== at) end();
      hue = v; at = side;
      (run ??= [v, ...cut(q[i], y0)]).push(...cut(q[i + 4], y1));
    }
    end();
  }
  return out;
}

/** Drops the points a straight line does without (Douglas and Peucker), but keeps steps under 127 units. */
function thin(pts, tol = 1.5) {
  const keep = new Set([0, pts.length - 1]);
  (function split(a, b) {
    if (b - a < 2) return;
    const [x0, y0] = pts[a], [x1, y1] = pts[b], len = Math.hypot(x1 - x0, y1 - y0) || 1;
    let far = -1, best = tol;
    for (let i = a + 1; i < b; i++) {
      const d = len === 1 ? Math.hypot(pts[i][0] - x0, pts[i][1] - y0) : Math.abs((x1 - x0) * (y0 - pts[i][1]) - (x0 - pts[i][0]) * (y1 - y0)) / len;
      if (d > best) { best = d; far = i; }
    }
    if (far < 0 && Math.max(Math.abs(x1 - x0), Math.abs(y1 - y0)) > 120) far = (a + b) >> 1;
    if (far > 0) { keep.add(far); split(a, far); split(far, b); }
  })(0, pts.length - 1);
  return pts.filter((_, i) => keep.has(i));
}

const bytes = [...Buffer.from("TMK1"), FPS, Object.keys(EVERY).length];
const i16 = (v) => bytes.push(v & 255, (v >> 8) & 255);
for (const [state, every] of Object.entries(EVERY)) {
  const n = Math.round(every * FPS);
  bytes.push(n);
  for (let i = 0; i < n; i++) {
    const t = (i / n) * every, m = motion("tau", state);
    m.t = t;
    m.light = (t / (LIGHT[state] ?? 7)) % 1;
    const list = strokes(pose(m), options(state, t));
    bytes.push(list.length);
    for (const q of list) {
      const pts = [];
      for (let j = 1; j < q.length; j += 2) pts.push([Math.round(q[j] * 10), Math.round(q[j + 1] * 10)]);
      const kept = thin(pts);
      if (kept.length > 255) throw new Error("a stroke is too long");
      bytes.push(q[0], kept.length);
      i16(kept[0][0]); i16(kept[0][1]);
      for (let j = 1; j < kept.length; j++) for (const k of [0, 1]) {
        const d = kept[j][k] - kept[j - 1][k];
        if (Math.abs(d) > 127) throw new Error("a step is too long");
        bytes.push(d & 255);
      }
    }
  }
}
// Points of the tail, that the dust in the shade of the ball keeps away from.
const line = OUTLINES.tau, tail = [...line.before, ...line.after].filter((_, i) => i % 4 === 0);
bytes.push(tail.length);
for (const [x, y] of tail) { i16(Math.round(x * 10)); i16(Math.round(y * 10)); }

const out = new URL("../src/tui/assets/mark.bin", import.meta.url);
fs.writeFileSync(out, Buffer.from(bytes));
console.log(`${out.pathname}: ${bytes.length} bytes`);
