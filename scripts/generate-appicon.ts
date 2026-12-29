#!/usr/bin/env bun
// Generate an iconset (input of `iconutil -c icns`) from the 1024x1024 RGBA master with sips.
// Usage: scripts/generate-appicon.ts [--master <png>] <outdir>   (--master defaults to Resources/AppIcon.png; outdir is required; --help)
import { parseArgs } from "node:util";
import { existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { $ } from "bun";

const USAGE = "usage: generate-appicon.ts [--master <png>] <outdir>\noutdir is required: Resources/AppIconClient.iconset or Resources/AppIconServer.iconset";
let parsed;
try {
  parsed = parseArgs({ allowPositionals: true, options: { master: { type: "string" }, help: { type: "boolean", short: "h" } } });
} catch {
  console.error(USAGE);
  process.exit(2);
}
if (parsed.values.help) { console.log(USAGE); process.exit(0); }

const repo = resolve(import.meta.dir, "..");
const master = parsed.values.master ?? join(repo, "Resources/AppIcon.png");
const out = parsed.positionals[0];
if (!out) { console.error(USAGE); process.exit(2); }
if (!existsSync(master)) { console.error(`no master: ${master}`); process.exit(1); }

const tmp = mkdtempSync(join(tmpdir(), "appicon-"));
try {
  mkdirSync(out, { recursive: true });
  const base = join(tmp, "master.png");
  await $`sips -s format png -z 1024 1024 ${master} --out ${base}`.quiet();
  // size in points, scale -> pixels = size * scale
  for (const size of [16, 32, 128, 256, 512]) {
    for (const scale of [1, 2]) {
      const px = size * scale;
      await $`sips -z ${px} ${px} ${base} --out ${join(out, `icon_${size}x${size}${scale === 2 ? "@2x" : ""}.png`)}`.quiet();
    }
  }
} finally {
  rmSync(tmp, { recursive: true, force: true });
}
console.log(`iconset -> ${out} (10 slots)`);
