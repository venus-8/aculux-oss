#!/usr/bin/env bun
// Per-connection summary of acu-lux logs. Usage: scripts/log-summary.ts [logdir|capture-file] [since HH:MM:SS]  (--help)
// Dir form: server.log + client.log (default ~/tmp/acu-lux). File form: server stdout capture, forwarded client lines prefixed "[client] ".
// Output text is a stable contract (docs grep it); printf rounding is half-even like C.
import { parseArgs } from "node:util";
import { existsSync, statSync, readFileSync } from "node:fs";
import { homedir } from "node:os";

const USAGE = `usage: log-summary.ts [logdir|capture-file] [since HH:MM:SS]
  logdir        directory with server.log + client.log (default ~/tmp/acu-lux)
  capture-file  one server stdout capture; client lines start with "[client] "
  since         only stats lines at or after this time of day (default 00:00:00)`;

const { values, positionals } = parseArgs({ allowPositionals: true, options: { help: { type: "boolean", short: "h" } } });
if (values.help) { console.log(USAGE); process.exit(0); }
const src = positionals[0] ?? `${homedir()}/tmp/acu-lux`;
const since = positionals[1] ?? "00:00:00";

function readLines(path: string): string[] {
  let text = "";
  try { text = readFileSync(path, "utf8"); } catch {}
  const l = text.split("\n");
  if (l[l.length - 1] === "") l.pop();
  return l;
}

let srv: string[], cli: string[];
if (existsSync(src) && statSync(src).isDirectory()) {
  srv = readLines(`${src}/server.log`); cli = readLines(`${src}/client.log`);
} else {
  if (!existsSync(src) || !statSync(src).isFile()) { console.error(`no such log dir or file: ${src}`); process.exit(1); }
  srv = []; cli = [];
  for (const line of readLines(src)) line.startsWith("[client] ") ? cli.push(line.slice(9)) : srv.push(line);
}

function getnum(line: string, key: string): number | null {
  const m = line.match(new RegExp(`(^|[^A-Za-z0-9_])${key} ([0-9.]+)`));
  return m ? parseFloat(m[2]) || 0 : null;
}
function getpair(line: string, key: string): number | null {
  const m = line.match(new RegExp(`(^|[^A-Za-z0-9_])${key} ([0-9.]+)/[0-9.]+`));
  return m ? parseFloat(m[2]) || 0 : null;
}
function pct(a: number[], p: number): number {
  const n = a.length;
  if (n === 0) return 0;
  const s = [...a].sort((x, y) => x - y);
  return s[Math.min(Math.floor(n * p), n - 1)];
}
// C printf %.Nf: exact binary ties (x.5 / x.25 / x.75) round half-even; toFixed rounds them up.
function f(x: number, w: number, d: number): string {
  const k = d === 0 ? 2 : 4;
  let s: string;
  if (Number.isInteger(x * k) && (x * k) % 2 !== 0) {
    const scale = 10 ** d;
    let q = Math.floor(x * scale);
    if (q % 2 !== 0) q += 1;
    s = (q / scale).toFixed(d);
  } else s = x.toFixed(d);
  return s.padStart(w);
}
const fields = (l: string) => l.split(/[ \t]+/).filter((x) => x !== "");
const sum = (a: number[]) => a.reduce((x, y) => x + y, 0);

console.log("== server, per connection");
{
  type S = { start: string; peer: string; enc: number[]; lat: number[]; snd: number[] };
  const ss: S[] = [];
  let cur: S | null = null;
  for (const line of srv) {
    const t = line.slice(0, 12);
    if (line.includes("client connected:")) {
      const peer = line.replace(/.*client connected: /, "").replace(/, codec .*/, "");
      cur = { start: t, peer, enc: [], lat: [], snd: [] };
      ss.push(cur);
      continue;
    }
    if (line.includes("client disconnected:")) { cur = null; continue; }
    if (!cur || !line.includes("stats:") || t < since) continue;
    const e = getnum(line, "encoded");
    let lat = getpair(line, "vt"); if (lat === null) lat = getpair(line, "encode");
    const snd = getpair(line, "send");
    if (e === null || lat === null) continue;
    cur.enc.push(e); cur.lat.push(lat);
    if (snd !== null) cur.snd.push(snd);
  }
  for (const s of ss) {
    const m = s.enc.length; if (!m) continue;
    const slow = s.lat.filter((v) => v > 100).length;
    let line = `${s.start} ${s.peer.padEnd(52)} ${String(m).padStart(4)}s  encoded ${f(sum(s.enc) / m, 5, 1)} fps  vt/encode avg ${f(sum(s.lat) / m, 5, 1)} p95 ${f(pct(s.lat, 0.95), 5, 1)} ms  >100ms ${String(slow).padStart(3)}s`;
    if (s.snd.length) line += `  send avg ${f(sum(s.snd) / s.snd.length, 5, 1)} ms`;
    console.log(line);
  }
}

console.log("== client, per connection (seconds with frames only)");
{
  type C = { start: string; peer: string; rv: number[]; sh: number[]; dc: number[]; ag: number[] };
  const cs: C[] = [];
  let cur: C | null = null;
  for (const line of cli) {
    if (line.startsWith("--- client") && line.includes(" connected ")) {
      const fl = fields(line);
      cur = { start: fl[fl.length - 2], peer: fl[2], rv: [], sh: [], dc: [], ag: [] };
      cs.push(cur);
      continue;
    }
    if (line.startsWith("--- client") && line.includes(" disconnected ")) { cur = null; continue; }
    const t = line.slice(0, 12);
    if (!cur || !line.includes("stats:") || t < since) continue;
    const r = getnum(line, "recv"); if (r === null || r === 0) continue;
    cur.rv.push(r); cur.sh.push(getnum(line, "shown") ?? 0);
    const d = getpair(line, "decode"); if (d !== null) cur.dc.push(d);
    const a = getpair(line, "age"); if (a !== null) cur.ag.push(a);
  }
  for (const c of cs) {
    const m = c.rv.length; if (!m) continue;
    console.log(`${c.start} UTC ${c.peer.padEnd(45)} ${String(m).padStart(4)}s  recv ${f(sum(c.rv) / m, 5, 1)} fps  shown ${f(sum(c.sh) / m, 5, 1)}  decode ${f(sum(c.dc) / Math.max(c.dc.length, 1), 4, 1)} ms  age avg ${f(sum(c.ag) / Math.max(c.ag.length, 1), 4, 0)} p50 ${f(pct(c.ag, 0.5), 4, 0)} p95 ${f(pct(c.ag, 0.95), 4, 0)} ms`);
  }
}
