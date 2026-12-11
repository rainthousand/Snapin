// Read-only live checks: only an explicitly supplied synthetic fixture window is captured.
// Never installs/replaces Snapin, changes TCC/Codex settings, copies, pins, or exports.
// Compile scripts/fixtures/AgentCaptureFixture.swift separately as SnapinCaptureFixture.
// node scripts/check-agent-reliability.mjs --fixture-pid PID [--preview] [--wait-for-upgrade] [--initial-version VERSION]
import { spawn, execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { createHash } from 'node:crypto';
import { lstat, realpath, readFile } from 'node:fs/promises';
import { basename, dirname, isAbsolute } from 'node:path';
import { createInterface } from 'node:readline';
import { inflateSync } from 'node:zlib';

const execute = promisify(execFile);
const installedApp = '/Applications/Snapin.app';
const installedHelper = `${installedApp}/Contents/Helpers/snapin-mcp`;
const fixtureExecutableName = 'SnapinCaptureFixture';
const expectedVersion = '1.2.0';
const expectedToolset = '5';
const maximumFrameBytes = 21 * 1024 * 1024;
const maximumPNGBytes = 12 * 1024 * 1024;
const iterations = 5;
const args = process.argv.slice(2);
let fixturePID;
let preview = false;
let waitForUpgrade = false;
let initialVersion = expectedVersion;
let suppliedInitialVersion = false;
for (let index = 0; index < args.length; index += 1) {
  const argument = args[index];
  if (argument === '--fixture-pid' && fixturePID === undefined && /^\d+$/.test(args[index + 1] ?? '')) {
    fixturePID = Number(args[++index]);
  } else if (argument === '--preview' && !preview) preview = true;
  else if (argument === '--wait-for-upgrade' && !waitForUpgrade) waitForUpgrade = true;
  else if (argument === '--initial-version' && !suppliedInitialVersion && /^\d+\.\d+\.\d+$/.test(args[index + 1] ?? '')) {
    initialVersion = args[++index]; suppliedInitialVersion = true;
  } else throw new Error('Usage: --fixture-pid PID [--preview] [--wait-for-upgrade] [--initial-version VERSION]');
}
ensure(!suppliedInitialVersion || waitForUpgrade, '--initial-version requires the upgrade continuation check.');
// A pre-upgrade helper keeps its own catalog metadata even when it relays to the new app.
const initialToolset = ['1.0.0', '1.0.1'].includes(initialVersion) ? '2'
  : initialVersion.startsWith('1.0.') ? '3'
  : initialVersion.startsWith('1.1.') ? '4' : expectedToolset;
ensure(Number.isSafeInteger(fixturePID) && fixturePID > 0 && fixturePID <= 0x7fffffff,
  'A live synthetic fixture PID is required; no frontmost/display fallback is permitted.');

function ensure(condition, message) {
  // Never put actual MCP responses, OCR text, base64, or other-window metadata in errors.
  if (!condition) throw new Error(message);
}
function report(stage, values = {}) { console.log(JSON.stringify({ stage, ...values })); }

async function verifyInstalledSignature() {
  for (const [path, identifier] of [[installedApp, 'local.screenpin.app'],
    [installedHelper, 'local.screenpin.mcp']]) {
    ensure(await realpath(path) === path, 'Installed App/helper path must not be a symlink.');
    try {
      await execute('/usr/bin/codesign', ['--verify', '--strict', path],
        { timeout: 15000, maxBuffer: 65536 });
      const details = await execute('/usr/bin/codesign', ['--display', '--verbose=2', path],
        { timeout: 15000, maxBuffer: 65536 });
      ensure(details.stderr.includes(`Identifier=${identifier}\n`), 'Unexpected installed code identifier.');
      ensure(!details.stderr.includes('Signature=adhoc') && /^Authority=.+$/m.test(details.stderr),
        'The installed App/helper must have a certificate-backed signature.');
    } catch { throw new Error('Installed canonical App/helper signature validation failed.'); }
  }
}

let fixtureExecutable;
async function fixtureMetadata() {
  let command;
  try {
    command = (await execute('/bin/ps', ['-ww', '-p', String(fixturePID), '-o', 'comm='],
      { timeout: 5000, maxBuffer: 8192 })).stdout.trim();
  } catch { throw new Error('The supplied fixture PID is not running.'); }
  ensure(isAbsolute(command) && basename(command) === fixtureExecutableName,
    'The supplied PID must belong to the separately compiled SnapinCaptureFixture binary.');
  const executable = await realpath(command);
  ensure(basename(executable) === fixtureExecutableName, 'Unexpected fixture executable.');
  if (fixtureExecutable !== undefined) ensure(executable === fixtureExecutable, 'Fixture executable changed.');
  fixtureExecutable = executable;
  let metadata;
  try {
    const result = await execute(executable, ['--metadata', String(fixturePID)],
      { timeout: 10000, maxBuffer: 16384 });
    metadata = JSON.parse(result.stdout);
  } catch { throw new Error('Could not locate the synthetic fixture window for the supplied PID.'); }
  ensure(metadata.fixturePID === fixturePID && await realpath(metadata.executablePath) === fixtureExecutable,
    'Fixture PID/executable identity did not match.');
  ensure(typeof metadata.applicationName === 'string' && metadata.applicationName.length > 0
    && Array.isArray(metadata.windows) && metadata.windows.length === 1,
  'The fixture must own exactly one visible synthetic window.');
  const window = metadata.windows[0];
  ensure(Number.isSafeInteger(window.windowID) && window.windowID > 0
    && window.framePoints.width >= 40 && window.framePoints.width <= 2048
    && window.framePoints.height >= 40 && window.framePoints.height <= 2048,
  'Unexpected synthetic fixture window geometry.');
  return metadata;
}

function sameFrame(first, second) {
  return ['x', 'y', 'width', 'height'].every(key => Number.isFinite(first?.[key])
    && Number.isFinite(second?.[key]) && Math.abs(first[key] - second[key]) <= 1);
}

class HelperSession {
  constructor() {
    this.child = spawn(installedHelper, [], { stdio: ['pipe', 'pipe', 'pipe'] });
    this.pending = new Map();
    this.nextID = 0;
    this.buffer = '';
    this.failure = undefined;
    this.closed = new Promise(resolve => this.child.once('close', resolve));
    this.child.stdout.setEncoding('utf8');
    this.child.stdout.on('data', chunk => {
      try {
        this.buffer += chunk;
        ensure(Buffer.byteLength(this.buffer) <= maximumFrameBytes, 'MCP response exceeded the bounded frame limit.');
        for (let end; (end = this.buffer.indexOf('\n')) >= 0;) {
          const line = this.buffer.slice(0, end);
          this.buffer = this.buffer.slice(end + 1);
          const response = JSON.parse(line);
          const waiter = this.pending.get(response.id);
          ensure(waiter !== undefined && response.jsonrpc === '2.0', 'Unexpected MCP response correlation.');
          this.pending.delete(response.id);
          clearTimeout(waiter.timer);
          waiter.resolve(response);
        }
      } catch { this.abort(new Error('Invalid or unexpected MCP response frame.')); }
    });
    // Drain without printing: diagnostics must never leak response content or OCR text.
    this.child.stderr.on('data', () => {});
    this.child.stdin.on('error', () => this.abort(new Error('MCP stdin transport closed.')));
    this.child.on('error', () => this.abort(new Error('Could not launch the installed signed helper.')));
    this.child.on('exit', () => this.abort(new Error('MCP helper exited during verification.')));
  }
  abort(error) {
    this.failure ??= error;
    for (const waiter of this.pending.values()) {
      clearTimeout(waiter.timer);
      waiter.reject(this.failure);
    }
    this.pending.clear();
  }
  request(method, params = {}) {
    if (this.failure) return Promise.reject(this.failure);
    const id = ++this.nextID;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        this.abort(new Error('MCP request timed out; no screenshot success was assumed.'));
        reject(this.failure);
        this.child.kill('SIGKILL');
      }, 90000);
      this.pending.set(id, { resolve, reject, timer });
      this.child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
    });
  }
  notify(method, params) {
    ensure(!this.failure, 'MCP session is not available.');
    this.child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method, params }) + '\n');
  }
  async tool(name, argumentsValue = {}) {
    const response = await this.request('tools/call', { name, arguments: argumentsValue });
    ensure(response.error === undefined && response.result && typeof response.result.isError === 'boolean',
      'MCP tools/call did not return a valid tool response.');
    return response.result;
  }
  async close() {
    this.abort(new Error('Verification finished.'));
    this.child.stdin.end();
    if (this.child.exitCode === null && this.child.signalCode === null) this.child.kill('SIGTERM');
    const kill = setTimeout(() => this.child.kill('SIGKILL'), 2000);
    try { await this.closed; } finally { clearTimeout(kill); }
  }
}

function requireSuccess(result, operation) {
  const code = result.structuredContent?.error?.code;
  const safeCode = typeof code === 'string' && /^[A-Z_]{1,40}$/.test(code) ? ` (${code})` : '';
  ensure(result.isError === false, `${operation} failed${safeCode}; no image success was assumed.`);
  return result.structuredContent;
}

const crcTable = Array.from({ length: 256 }, (_, value) => {
  for (let bit = 0; bit < 8; bit += 1) value = (value & 1) ? 0xedb88320 ^ (value >>> 1) : value >>> 1;
  return value >>> 0;
});
function crc32(bytes) {
  let crc = 0xffffffff;
  for (const byte of bytes) crc = crcTable[(crc ^ byte) & 255] ^ (crc >>> 8);
  return (crc ^ 0xffffffff) >>> 0;
}
function checkPNG(bytes, width, height) {
  ensure(bytes.length >= 45 && bytes.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10])),
    'Native image is not a complete PNG.');
  let position = 8;
  let header;
  let ended = false;
  const imageData = [];
  while (position < bytes.length) {
    ensure(position + 12 <= bytes.length, 'Truncated PNG chunk.');
    const length = bytes.readUInt32BE(position);
    ensure(length <= maximumPNGBytes && position + 12 + length <= bytes.length, 'Invalid PNG chunk size.');
    const type = bytes.toString('ascii', position + 4, position + 8);
    const data = bytes.subarray(position + 8, position + 8 + length);
    ensure(crc32(bytes.subarray(position + 4, position + 8 + length)) === bytes.readUInt32BE(position + 8 + length),
      'PNG chunk CRC does not match.');
    if (type === 'IHDR') {
      ensure(position === 8 && length === 13 && header === undefined, 'Invalid PNG header.');
      header = data;
      ensure(data.readUInt32BE(0) === width && data.readUInt32BE(4) === height,
        'PNG dimensions differ from structured metadata.');
    } else if (type === 'IDAT') imageData.push(data);
    else if (type === 'IEND') {
      ensure(length === 0 && position + 12 === bytes.length, 'PNG has unexpected trailing content.');
      ended = true;
    }
    position += length + 12;
  }
  ensure(header && ended && imageData.length > 0, 'PNG is missing required image chunks.');
  const channels = { 0: 1, 2: 3, 4: 2, 6: 4 }[header[9]];
  ensure(channels && [8, 16].includes(header[8]) && header[10] === 0 && header[11] === 0 && header[12] === 0,
    'Unexpected native PNG pixel encoding.');
  const rowBytes = width * channels * header[8] / 8 + 1;
  const expectedBytes = rowBytes * height;
  const decoded = inflateSync(Buffer.concat(imageData), { maxOutputLength: expectedBytes });
  ensure(decoded.length === expectedBytes, 'PNG image data did not decode to the expected pixel count.');
  for (let row = 0; row < height; row += 1) ensure(decoded[row * rowBytes] <= 4, 'Invalid PNG pixel row.');
}

function checkImage(result) {
  const artifact = requireSuccess(result, 'capture/edit');
  const images = result.content?.filter(item => item.type === 'image') ?? [];
  const image = artifact.image;
  ensure(images.length === 1 && images[0].mimeType === 'image/png' && image?.mimeType === 'image/png',
    'A successful capture must include exactly one native MCP PNG image.');
  ensure(typeof images[0].data === 'string' && images[0].data.length <= Math.ceil(maximumPNGBytes / 3) * 4,
    'Invalid native image payload size.');
  const bytes = Buffer.from(images[0].data, 'base64');
  ensure(bytes.length > 0 && bytes.length <= maximumPNGBytes && bytes.toString('base64') === images[0].data,
    'Invalid native PNG base64 encoding.');
  ensure(image.base64Data === undefined && image.byteLength === bytes.length,
    'Structured image metadata duplicates or misreports native image data.');
  ensure(Number.isInteger(image.widthPixels) && Number.isInteger(image.heightPixels)
    && image.widthPixels > 0 && image.heightPixels > 0 && image.widthPixels <= 1024 && image.heightPixels <= 1024,
  'Unexpected capture dimensions.');
  const sha256 = createHash('sha256').update(bytes).digest('hex');
  ensure(sha256 === image.sha256, 'Native PNG SHA256 differs from structured metadata.');
  checkPNG(bytes, image.widthPixels, image.heightPixels);
  ensure(artifact.untrustedVisualContent === true && artifact.editingAvailable === true
    && typeof artifact.captureID === 'string', 'Expected a temporary editable synthetic capture.');
  return { artifact, bytes, summary: { width: image.widthPixels, height: image.heightPixels,
    bytes: bytes.length, sha256 } };
}

async function checkStatus(session, stage) {
  const value = requireSuccess(await session.tool('screen_status'), 'screen_status');
  const appVersion = stage === 'initial_status' ? initialVersion : expectedVersion;
  // The original stdio helper survives; enrichment correctly reports its original version.
  // Actual image requests are delegated to the newly verified installed helper after replacement.
  ensure(value.appVersion === appVersion && value.helperVersion === initialVersion
    && value.toolsetVersion === initialToolset && value.protocolVersion === 1,
  'Unexpected App/helper version, toolset or Agent protocol.');
  ensure(value.permission === 'granted' && value.broker === 'ready',
    'Screen recording permission and the user-enabled Agent broker must already be ready.');
  report(stage, { app_version: value.appVersion, helper_version: value.helperVersion,
    toolset: value.toolsetVersion, permission: value.permission, broker: value.broker,
    stdio_helper_pid: session.child.pid });
}

async function fixtureToken(session) {
  const metadata = await fixtureMetadata();
  const targets = requireSuccess(await session.tool('list_capture_targets',
    { kinds: ['window'], include_titles: false }), 'list_capture_targets');
  ensure(Array.isArray(targets.targets), 'Missing window target list.');
  ensure(targets.targets.every(target => target.kind === 'window'
    && (target.name === undefined || target.name === null)), 'Window titles were unexpectedly returned.');
  const matching = targets.targets.filter(target => target.applicationName === metadata.applicationName
    && sameFrame(target.framePoints, metadata.windows[0].framePoints));
  ensure(matching.length === 1 && typeof matching[0].token === 'string',
    'The explicit fixture PID did not map to exactly one window token; refusing other-window capture.');
  return { token: matching[0].token, metadata };
}

async function waitForContinue(session) {
  const helperPID = session.child.pid;
  const originalFile = await lstat(installedHelper, { bigint: true });
  report('WAIT_FOR_UPGRADE', { stdio_helper_pid: helperPID,
    instruction: 'Keep this process running; replace Snapin externally, then write CONTINUE on stdin.' });
  const input = createInterface({ input: process.stdin, terminal: false });
  await new Promise((resolve, reject) => {
    let settled = false;
    const timer = setTimeout(() => {
      settled = true;
      input.close();
      reject(new Error('Upgrade continuation timed out.'));
    }, 300000);
    input.once('line', line => {
      settled = true;
      clearTimeout(timer);
      input.close();
      if (line === 'CONTINUE') resolve();
      else reject(new Error('Expected the exact continuation line CONTINUE.'));
    });
    input.once('close', () => {
      clearTimeout(timer);
      if (!settled) reject(new Error('stdin closed before CONTINUE.'));
    });
  });
  ensure(!session.failure && session.child.pid === helperPID, 'The original MCP stdio session did not survive.');
  await verifyInstalledSignature();
  const replacementFile = await lstat(installedHelper, { bigint: true });
  ensure(originalFile.dev !== replacementFile.dev || originalFile.ino !== replacementFile.ino,
    'The installed helper inode did not change; upgrade handoff has not actually been exercised.');
  await checkStatus(session, 'post_upgrade_status');
}

async function checkPrivatePreview(value) {
  const path = value.artifact.image.localPreviewPath;
  ensure(typeof path === 'string' && isAbsolute(path), 'Explicit preview did not return an absolute temporary path.');
  const [file, directory] = await Promise.all([lstat(path), lstat(dirname(path))]);
  ensure(file.isFile() && !file.isSymbolicLink() && (file.mode & 0o777) === 0o600
    && directory.isDirectory() && !directory.isSymbolicLink() && (directory.mode & 0o777) === 0o700,
  'Temporary preview must be a private 600 file in a 700 directory.');
  if (process.getuid) ensure(file.uid === process.getuid() && directory.uid === process.getuid(),
    'Temporary preview belongs to another local user.');
  ensure((await readFile(path)).equals(value.bytes), 'Temporary preview differs from native MCP PNG.');
  report('preview', { path });
}

let session;
try {
  await verifyInstalledSignature();
  await fixtureMetadata();
  session = new HelperSession();
  const initialized = await session.request('initialize', { protocolVersion: '2025-06-18', capabilities: {},
    clientInfo: { name: 'snapin-synthetic-reliability', version: '1' } });
  ensure(initialized.error === undefined && initialized.result?.serverInfo?.name === 'snapin-mcp'
    && initialized.result.serverInfo.version === initialVersion, 'MCP initialization version mismatch.');
  session.notify('notifications/initialized');
  await checkStatus(session, 'initial_status');
  if (waitForUpgrade) await waitForContinue(session);

  const invalid = await session.tool('capture', { target: { type: 'target', token: 'synthetic-invalid-target' },
    purpose: 'Verify invalid target recovery without capturing other windows', maximum_dimension: 1024 });
  ensure(invalid.isError === true && invalid.structuredContent?.error?.code === 'EXPIRED'
    && !invalid.content?.some(item => item.type === 'image'), 'Invalid target was not rejected as an error.');
  report('invalid_target_rejected');

  let original;
  const elapsed = [];
  for (let index = 0; index < iterations; index += 1) {
    const { token, metadata } = await fixtureToken(session); // Never reuse short-lived target tokens.
    const started = performance.now();
    const result = await session.tool('capture', { target: { type: 'target', token },
      purpose: 'Verify only the synthetic Snapin fixture window', maximum_dimension: 1024,
      include_ocr: index === 2, preview_file: preview && index === 0, include_cursor: false });
    const checked = checkImage(result);
    ensure(checked.artifact.target?.kind === 'window'
      && checked.artifact.target.applicationName === metadata.applicationName
      && sameFrame(checked.artifact.screenFramePoints, metadata.windows[0].framePoints),
    'Capture response does not identify the supplied fixture window.');
    if (index === 2) {
      ensure(typeof checked.artifact.ocr?.text === 'string'
        && checked.artifact.ocr.text.replace(/\s+/gu, '').includes('921878'),
      'Synthetic OCR digits did not match; no recognized text was logged.');
    } else ensure(checked.artifact.ocr === undefined, 'OCR ran without being requested.');
    // Only three editable captures are retained; edit the newest, not an evicted first image.
    original = checked;
    if (index === 0 && preview) await checkPrivatePreview(checked);
    if (!preview || index !== 0) ensure(checked.artifact.image.localPreviewPath === undefined,
      'A preview file was created without explicit opt-in.');
    const milliseconds = Math.round(performance.now() - started);
    elapsed.push(milliseconds);
    report('fixture_capture', { iteration: index + 1, ...checked.summary, milliseconds,
      ocr_verified: index === 2 });
  }

  let revision = original.artifact.revision ?? 0;
  const annotation = { id: 'synthetic-reliability-frame', kind: 'rect', color: '#FF3B30', line_width: 4,
    rect: { x: 20, y: 20, width: Math.min(260, original.summary.width - 40),
      height: Math.min(140, original.summary.height - 40) } };
  for (const [action, changes, expectedAnnotations] of [
    ['add', { operations: [{ action: 'add', annotation }] }, 1],
    ['undo', { action: 'undo' }, 0], ['redo', { action: 'redo' }, 1],
  ]) {
    const result = checkImage(await session.tool('edit_capture', { capture_id: original.artifact.captureID,
      expected_revision: revision, ...changes }));
    revision += 1;
    ensure(result.artifact.captureID === original.artifact.captureID && result.artifact.revision === revision
      && result.summary.width === original.summary.width && result.summary.height === original.summary.height,
    'Editing changed the capture identity/dimensions or did not advance revision.');
    ensure((result.artifact.annotations ?? []).length === expectedAnnotations
      && (expectedAnnotations === 0 || result.artifact.annotations[0].id === annotation.id),
    'Editable add/undo/redo did not preserve the expected annotation state.');
    ensure(result.artifact.image.localPreviewPath === undefined, 'Editing unexpectedly wrote a preview.');
    report('fixture_edit', { action, revision, ...result.summary });
  }
  if (Number(initialToolset) >= 4) {
    const { token } = await fixtureToken(session);
    const params = { target: { type: 'target', token }, maximum_dimension: 1024,
      purpose: 'Verify bounded OCR text wait in the synthetic window' };
    const hit = checkImage(await session.tool('capture', { ...params,
      wait_for_text: { query: '921878', match: 'exact', timeout_ms: 10000 } }));
    ensure(hit.artifact.matchedTextBlocks?.some(block => block.text === '921878'
      && block.boundingBoxPixels.width > 0) && hit.artifact.ocr === undefined,
    'Matching frame did not include line bounds or leaked unrequested full OCR.');
    const miss = await session.tool('capture', { ...params,
      wait_for_text: { query: 'synthetic-absent-5231', timeout_ms: 1000 } });
    ensure(miss.isError && miss.structuredContent?.error?.details?.reason === 'text_wait_timeout'
      && !miss.content?.some(item => item.type === 'image'), 'Text wait timeout returned a frame.');
    report('wait_for_text', { matched: true, bounded_missing: true });
  }
  // Existing helper catalogs remain unchanged across upgrades. Only a freshly connected
  // toolset 3 helper can advertise and validate the new smart-capture arguments/tools.
  let smartVerified = false;
  if (Number(initialToolset) >= 3) {
    const { token } = await fixtureToken(session);
    const started = performance.now();
    const textResult = await session.tool('capture', { target: { type: 'target', token },
      purpose: 'Verify synthetic text-only capture after bounded visual quietness',
      maximum_dimension: 1024, text_only: true,
      wait_for_stable: { quiet_ms: 250, timeout_ms: 3000 } });
    const text = requireSuccess(textResult, 'text-only stable capture');
    ensure(text.imageOmitted === true && text.editingAvailable === true && text.untrustedVisualContent === true
      && !textResult.content?.some(item => item.type === 'image')
      && text.image?.base64Data === undefined && text.image?.localPreviewPath === undefined
      && text.image?.resourceURI === undefined
      && text.ocr?.text?.replace(/\s+/gu, '').includes('921878'),
    'Text-only capture omitted pixels incorrectly or did not retain a correct OCR artifact.');
    const matchResult = await session.tool('find_text', { capture_id: text.captureID,
      expected_revision: text.revision, query: '921878', match: 'exact' });
    const match = requireSuccess(matchResult, 'find_text');
    ensure(match.captureID === text.captureID && match.untrustedVisualContent === true
      && match.coordinateSpace === 'returned_image_pixels_top_left'
      && match.boundsKind === 'recognized_line' && match.totalMatches >= 1
      && Array.isArray(match.matches) && match.matches.length >= 1
      && match.matches.every(block => block.text === '921878'),
    'Text matching did not return explicit untrusted recognized-line bounds.');
    const box = match.matches[0].boundingBoxPixels;
    ensure(box && ['x', 'y', 'width', 'height'].every(key => Number.isFinite(box[key]))
      && box.x >= 0 && box.y >= 0 && box.width > 0 && box.height > 0
      && box.x + box.width <= text.image.widthPixels + 1
      && box.y + box.height <= text.image.heightPixels + 1,
    'Text match bounds did not fit returned-image pixels.');
    const cropped = checkImage(await session.tool('process_capture', { action: 'crop',
      capture_ids: [text.captureID], rect: box }));
    ensure(cropped.artifact.captureID !== text.captureID,
      'A text-only capture did not retain pixels for an independent later crop.');
    smartVerified = true;
    report('smart_capture', { text_only: true, visual_quietness: true,
      find_text: true, retained_pixel_crop: true,
      milliseconds: Math.round(performance.now() - started) });

    const cancellationTarget = await fixtureToken(session);
    const cancellationID = session.nextID + 1;
    const pending = session.request('tools/call', { name: 'capture', arguments: {
      target: { type: 'target', token: cancellationTarget.token },
      purpose: 'Verify cancellation on synthetic fixture only', maximum_dimension: 1024,
      ...(Number(initialToolset) >= 4 ? { wait_for_text: { query: 'synthetic-absent-5231', timeout_ms: 8000 } }
        : { wait_for_stable: { quiet_ms: 3000, timeout_ms: 8000 } }) } });
    await new Promise(resolve => setTimeout(resolve, 250));
    const pingStarted = performance.now();
    const ping = await session.request('ping');
    ensure(ping.error === undefined && performance.now() - pingStarted < 2000,
      'MCP stdin was not responsive while capture was waiting.');
    session.notify('notifications/cancelled', { requestId: cancellationID });
    const cancelled = await pending;
    ensure(cancelled.result?.isError === true
      && cancelled.result.structuredContent?.error?.code === 'CANCELLED'
      && !cancelled.result.content?.some(item => item.type === 'image'),
    'Cancelled capture reported success or returned an image.');
    // Socket disconnect propagation polls at 50ms; leave a bounded cleanup interval before
    // a new, explicit fixture capture. Never replay the cancelled operation itself.
    await new Promise(resolve => setTimeout(resolve, 250));
    const recoveryTarget = await fixtureToken(session);
    checkImage(await session.tool('capture', { target: { type: 'target', token: recoveryTarget.token },
      purpose: 'Verify a new fixture capture after cancellation', maximum_dimension: 1024 }));
    report('cancel_capture', { ping_responsive: true, cancelled_without_image: true,
      next_explicit_capture: true });
  }
  report('PASS', { captures: iterations, ocr_checks: 1, editing: 'add/undo/redo',
    smart_capture: smartVerified,
    stdio_helper_pid: session.child.pid, upgrade_continuation: waitForUpgrade,
    capture_milliseconds: elapsed, clipboard_history_export: 'not accessed' });
} catch (error) {
  // All locally generated failure messages are data-free; do not print a response/object.
  console.error(`FAIL: ${error instanceof Error ? error.message : 'Verification failed.'}`);
  process.exitCode = 1;
} finally {
  if (session) await session.close();
}
