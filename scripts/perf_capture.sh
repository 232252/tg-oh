#!/bin/bash
# TGOH 性能日志汇总脚本: 解析 hilog 中的 TGOH_PERF JSON, 输出 markdown 表格。
# 用法: bash scripts/perf_capture.sh <hilog文件> [<hilog文件>...]
# 依赖: node (用于 JSON 解析, 环境已有)

set -u

FILES=("$@")
if [ ${#FILES[@]} -eq 0 ]; then
  echo "用法: bash scripts/perf_capture.sh <hilog文件>..." >&2
  exit 1
fi

node - "$@" <<'EOF'
const fs = require('fs');
const files = process.argv.slice(2);
const rows = [];
const re = /TGOH_PERF[:\s]*(.*)/;
for (const f of files) {
  let text = '';
  try { text = fs.readFileSync(f, 'utf8'); } catch (e) { console.error('跳过 ' + f + ': ' + e.message); continue; }
  for (const line of text.split('\n')) {
    const m = line.match(re);
    if (!m) continue;
    let j = null;
    const s = m[1].replace(/^\d+\s*/, '');
    try { j = JSON.parse(s); } catch (e) { continue; }
    if (j.scenario) {
      if (j.frames !== undefined) {
        rows.push({ scenario: j.scenario, windowMs: j.windowMs, frames: j.frames,
          avgFps: j.avgFps, minFps: j.minFps, maxFps: j.maxFps,
          p95Ms: j.p95Ms, p99Ms: j.p99Ms, jank: j.jank, jankRatio: j.jankRatio });
      } else if (j.durationMs !== undefined) {
        rows.push({ scenario: j.scenario, durationMs: j.durationMs });
      }
    }
  }
}
if (rows.length === 0) { console.log('未解析到 TGOH_PERF 记录'); process.exit(0); }
console.log('| 场景 | windowMs | frames | avgFps | minFps | maxFps | p95Ms | p99Ms | jank | jankRatio% |');
console.log('|---|---|---|---|---|---|---|---|---|---|');
for (const r of rows) {
  if (r.durationMs !== undefined) {
    console.log(`| ${r.scenario} | — | — | — | — | — | — | — | — | ${r.durationMs}ms |`);
  } else {
    console.log(`| ${r.scenario} | ${r.windowMs} | ${r.frames} | ${r.avgFps} | ${r.minFps} | ${r.maxFps} | ${r.p95Ms} | ${r.p99Ms} | ${r.jank} | ${r.jankRatio} |`);
  }
}
EOF
