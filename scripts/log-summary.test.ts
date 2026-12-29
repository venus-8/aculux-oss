// Hermetic tests for scripts/log-summary.ts: fixtures are written to a temp dir, nothing outside it is read.
import { test, expect, beforeAll, afterAll } from "bun:test";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const script = join(import.meta.dir, "log-summary.ts");
const serverLines = [
  "08:00:00.000 client connected: peer fe80::1.5000, local interface en1 (wifi), codec hevc, reason: auto",
  "08:00:01.000 stats: captured 10 fps, encoded 10 fps, skipped 0, 1.0 Mbit/s, vt 10.0/20.0 ms avg/max, send 1.0/2.0 ms avg/max",
  "08:00:02.000 stats: captured 20 fps, encoded 20 fps, skipped 0, 1.0 Mbit/s, vt 30.0/40.0 ms avg/max, send 3.0/4.0 ms avg/max",
  "08:00:03.000 client disconnected: peer fe80::1.5000",
];
const clientLines = [
  "--- client fe80::2.6000 connected 2026-11-05 05:00:00 +0000",
  "08:00:01.000 stats: recv 30 fps, decoded 30 fps, shown 28 fps, 1.0 Mbit/s, decode 10.0/12.0 ms avg/max, age 100/200 ms avg/max",
  "08:00:02.000 stats: recv 0 fps, decoded 0 fps, shown 0 fps, 0.0 Mbit/s, decode 0.0/0.0 ms avg/max, age 0/0 ms avg/max",
  "08:00:03.000 stats: recv 20 fps, decoded 20 fps, shown 20 fps, 1.0 Mbit/s, decode 20.0/22.0 ms avg/max, age 300/400 ms avg/max",
  "--- client fe80::2.6000 disconnected 2026-11-05 05:00:04 +0000",
];

let dir: string;
beforeAll(() => {
  dir = mkdtempSync(join(tmpdir(), "logsum-test-"));
  writeFileSync(join(dir, "server.log"), serverLines.join("\n") + "\n");
  writeFileSync(join(dir, "client.log"), clientLines.join("\n") + "\n");
  writeFileSync(join(dir, "capture.log"), [...serverLines, ...clientLines.map((l) => "[client] " + l)].join("\n") + "\n");
});
afterAll(() => rmSync(dir, { recursive: true, force: true }));

const run = (...args: string[]) => Bun.spawnSync([script, ...args]).stdout.toString();

const expected = [
  "== server, per connection",
  // avg encoded 15.0, vt avg 20.0, p95 index min(int(2*.95),1)=1 -> 30.0, send avg 2.0
  "08:00:00.000 peer fe80::1.5000, local interface en1 (wifi)" + " ".repeat(52 - "peer fe80::1.5000, local interface en1 (wifi)".length) + "    2s  encoded  15.0 fps  vt/encode avg  20.0 p95  30.0 ms  >100ms   0s  send avg   2.0 ms",
  "== client, per connection (seconds with frames only)",
  // recv-0 second skipped; age avg 200, p50 index 1 -> 300, p95 -> 300
  "05:00:00 UTC fe80::2.6000" + " ".repeat(45 - "fe80::2.6000".length) + "    2s  recv  25.0 fps  shown  24.0  decode 15.0 ms  age avg  200 p50  300 p95  300 ms",
].join("\n") + "\n";

test("dir form: one server connection, one client connection, percentile", () => {
  expect(run(dir)).toBe(expected);
});

test("file form: [client] prefix splits into the client log", () => {
  expect(run(join(dir, "capture.log"))).toBe(expected);
});

test("since filters stats lines", () => {
  const out = run(dir, "08:00:02.000");
  expect(out).not.toContain("encoded  15.0");
  expect(out).toContain("encoded  20.0");
});

test("missing source exits 1", () => {
  expect(Bun.spawnSync([script, join(dir, "nope")]).exitCode).toBe(1);
});
