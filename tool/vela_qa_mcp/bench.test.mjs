import test from 'node:test';
import assert from 'node:assert/strict';
import { score, summarize } from './bench_score.mjs';

test('A/B score treats absent, mismatched and missing business evidence as failures', () => {
  const partial = { status: 'PASS', steps: [207, 401, 500].map(actual => ({ actual, ok: true })) };
  assert.equal(score('B04', partial).status, 'FAIL');
  partial.steps.push({ actual: 207, ok: true });
  assert.equal(score('B04', partial).status, 'FAIL');
  partial.stopped = true;
  assert.equal(score('B04', partial).status, 'PASS');
  partial.steps[2].actual = 401;
  assert.equal(score('B04', partial).fn, 1);
  partial.steps.at(-1).actual = 401;
  assert.equal(score('B04', partial).fp, 1);
  assert.equal(score('B04', partial).status, 'FAIL');
});

test('a trace with a missing hit and a spurious generation jump cannot pass on total count', () => {
  const verdict = score('B05', { timeline: [], anomalies: Array.from({ length: 6 },
    () => ({ code: 'playback_error', atMs: 300 })), coverage: {}, status: 'FAIL' },
    { start: 100, samples: 0 });
  assert.equal(verdict.status, 'FAIL');
  assert.equal(verdict.fn, 6);
  assert.equal(verdict.fp, 1);
});

test('A/B medians retain slower samples and suppress speedup on incomplete pairs', () => {
  const rows = [10, 30, 20].flatMap(ms => ['A', 'B'].map(arm => ({
    task: 'B01', arm, status: 'PASS', ms: ms + Number(arm === 'B') * 2, calls: 5,
  })));
  const [summary] = summarize(rows);
  assert.equal(summary.timeSavedPct, -10);
  assert.equal(summary.callsSavedPct, 0);
  assert.deepEqual(summary.B.ms, { min: 12, max: 32, total: 66, median: 22 });
  rows[3].status = 'BLOCKED';
  assert.equal(summarize(rows)[0].timeSavedPct, null);
  assert.equal(summarize(rows.slice(0, 2))[0].comparable, false);
});

for (const [toolCount, inventoryChars] of [[10, 4065], [10, 4066], [11, 4065]]) {
  for (const inventory of [true, false]) {
    test('B01 inventory ' + [toolCount, inventoryChars, inventory].join('/'), () => {
      const exact = toolCount === 10 && inventoryChars === 4065;
      const result = score('B01', {
        status: 'PASS', toolCount, inventoryChars, node: process.version, pwsh: '7.4',
        checks: { node: true, pwsh: true, sqlite: true, inventory, mcp: true },
      });
      assert.equal(result.status, exact && inventory ? 'PASS' : 'FAIL');
      assert.equal(result.checks.inventory, inventory);
      assert.equal(result.checks.inventoryExact, exact);
    });
  }
}
