import assert from 'node:assert/strict';
import test from 'node:test';
import { compareReports, validateReport } from './check-ocr-performance.mjs';

function report() {
  return { schemaVersion: 1, machineModel: 'Mac16,1', fixtures: ['digits', 'mixed', 'small', 'long'].map(fixture => ({
    schemaVersion: 1, fixture, width: 100, height: 100, osMajor: 26, osMinor: 3,
    architecture: 'arm64', firstRequestMs: 100, warmMedianMs: 80, warmP95Ms: 90, samples: 6, accurate: true,
  })) };
}
test('unchanged baseline passes and rejects accuracy regressions', () => {
  assert.deepEqual(compareReports(report(), report()), []);
  const current = report(); current.fixtures[0].accurate = false;
  assert.match(compareReports(current, report()).join(), /accuracy/);
});
test('relative tolerance avoids noise but catches large regressions', () => {
  const current = report(); current.fixtures[0].firstRequestMs = 299;
  assert.deepEqual(compareReports(current, report()), []);
  current.fixtures[0].firstRequestMs = 301;
  assert.match(compareReports(current, report()).join(), /regressed/);
});
test('platform mismatch is not an apparent performance failure', () => {
  const other = report(); other.machineModel = 'Mac14,2';
  assert.throws(() => compareReports(report(), other), /different machine/);
  other.machineModel = 'Mac16,1'; other.fixtures[0].osMinor = 4;
  assert.throws(() => compareReports(report(), other), /different machine/);
});
test('nonfinite numbers, oversized samples, and content fields are rejected', () => {
  for (const key of ['firstRequestMs', 'warmMedianMs', 'warmP95Ms']) {
    const input = report(); input.fixtures[0][key] = NaN;
    assert.throws(() => validateReport(input));
  }
  const content = report(); content.fixtures[0].recognizedText = 'private';
  assert.throws(() => validateReport(content));
  const oversized = report(); oversized.fixtures[0].width = 30_000;
  assert.throws(() => validateReport(oversized));
});
