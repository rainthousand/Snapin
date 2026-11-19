#!/usr/bin/env node
// Synthetic OCR only. No screen capture, clipboard, user history, or recognized text in reports.
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const fixtures = ['digits', 'mixed', 'small', 'long'];
export function validateReport(report) {
  if (!report || report.schemaVersion !== 1 || !/^(Mac|MacBook|iMac)[A-Za-z0-9,]+$/.test(report.machineModel)
    || !Array.isArray(report.fixtures) || report.fixtures.length !== fixtures.length) throw Error('Invalid benchmark schema');
  const keys = ['schemaVersion', 'fixture', 'width', 'height', 'osMajor', 'osMinor', 'architecture',
    'firstRequestMs', 'warmMedianMs', 'warmP95Ms', 'samples', 'accurate'].sort().join(',');
  for (const [index, sample] of report.fixtures.entries()) {
    if (Object.keys(sample).sort().join(',') !== keys || sample.schemaVersion !== 1
      || sample.fixture !== fixtures[index] || !['arm64', 'x86_64'].includes(sample.architecture)
      || typeof sample.accurate !== 'boolean' || sample.samples !== 6
      || ![sample.width, sample.height, sample.osMajor, sample.osMinor].every(x => Number.isInteger(x) && x >= 0)
      || sample.width * sample.height > 2_000_000 || sample.width === 0 || sample.height === 0
      || ![sample.firstRequestMs, sample.warmMedianMs, sample.warmP95Ms].every(x => Number.isFinite(x) && x >= 0 && x < 120_000)
      || sample.warmMedianMs > sample.warmP95Ms) throw Error('Invalid benchmark sample');
  }
  return report;
}

export function compareReports(current, baseline) {
  validateReport(current);
  if (baseline) validateReport(baseline);
  const failures = [];
  if (baseline && (current.machineModel !== baseline.machineModel
    || current.fixtures.some((sample, index) => ['architecture', 'osMajor', 'osMinor', 'width', 'height']
      .some(key => sample[key] !== baseline.fixtures[index][key])))) {
    throw Error('Baseline is from a different machine model, OS, architecture, or fixture size; record a separate baseline');
  }
  for (const [index, sample] of current.fixtures.entries()) {
    if (!sample.accurate) failures.push(`${sample.fixture}: accuracy failed`);
    // Broad absolute safety limits are not promises for all Macs. Same-machine relative
    // comparison catches smaller regressions without fragile millisecond-only test asserts.
    const ceiling = sample.fixture === 'long' ? 12_000 : 6_000;
    for (const metric of ['firstRequestMs', 'warmP95Ms']) {
      if (sample[metric] > ceiling) failures.push(`${sample.fixture}: ${metric} exceeded absolute ceiling`);
      if (baseline && sample[metric] > baseline.fixtures[index][metric] * 1.5 + 150) {
        failures.push(`${sample.fixture}: ${metric} regressed >50% +150ms`);
      }
    }
  }
  return failures;
}

function main() {
  const args = process.argv.slice(2);
  const options = {};
  for (let index = 0; index < args.length; index += 2) {
    if (!['--record', '--baseline', '--report'].includes(args[index]) || !args[index + 1]
      || options[args[index]]) throw Error('Usage: check-ocr-performance.mjs [--baseline file] [--record new-file] [--report new-file]');
    options[args[index]] = resolve(args[index + 1]);
  }
  if (options['--record'] && options['--baseline']) throw Error('Record and compare are separate operations');
  const baseline = options['--baseline'] ? validateReport(JSON.parse(readFileSync(options['--baseline'], 'utf8'))) : undefined;
  const project = resolve(dirname(fileURLToPath(import.meta.url)), '..');
  const temporary = mkdtempSync(join(tmpdir(), 'snapin-synthetic-ocr-'));
  chmodSync(temporary, 0o700);
  try {
    const model = spawnSync('/usr/sbin/sysctl', ['-n', 'hw.model'], { encoding: 'utf8' });
    if (model.status !== 0) throw Error('macOS machine model unavailable');
    const report = { schemaVersion: 1, machineModel: model.stdout.trim(), fixtures: [] };
    for (const [index, fixture] of fixtures.entries()) {
      const output = join(temporary, `${fixture}.json`);
      const result = spawnSync('swift', ['test', ...(index ? ['--skip-build'] : []), '--filter',
        'OCRPerformanceBaselineTests/testProcessColdAndWarmBaseline'], {
        cwd: project, env: { ...process.env, SNAPIN_OCR_BENCHMARK_FIXTURE: fixture, SNAPIN_OCR_BENCHMARK_REPORT: output },
        encoding: 'utf8', timeout: 150_000, maxBuffer: 2_000_000,
      });
      if (result.status !== 0) throw Error(`Synthetic ${fixture} benchmark failed. ${result.error?.message ?? ''}\n${(result.stdout + result.stderr).slice(-5000)}`);
      const sample = JSON.parse(readFileSync(output, 'utf8'));
      report.fixtures.push(sample);
      process.stdout.write(`${fixture}: first=${sample.firstRequestMs.toFixed(1)}ms warmP95=${sample.warmP95Ms.toFixed(1)}ms accurate=${sample.accurate}\n`);
    }
    const failures = compareReports(report, baseline);
    // An explicit destination is required; no automatic benchmark history in app data.
    for (const destination of [options['--record'], options['--report']].filter(Boolean)) {
      writeFileSync(destination, JSON.stringify(report, null, 2) + '\n', { mode: 0o600, flag: 'wx' });
    }
    if (failures.length) throw Error(failures.join('\n'));
    process.stdout.write(baseline ? 'Same-platform OCR performance gate passed.\n' : 'Synthetic OCR absolute gate passed (no relative baseline).\n');
  } finally {
    // Exact private directory created by this invocation only.
    rmSync(temporary, { recursive: true, force: true });
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(); } catch (error) { process.stderr.write(`${error.message}\n`); process.exitCode = 1; }
}
