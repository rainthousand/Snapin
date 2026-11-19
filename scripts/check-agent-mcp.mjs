// End-to-end checks against the installed, signed helper. --preview explicitly tests a temporary PNG.
// node scripts/check-agent-mcp.mjs [--capture] [--preview]
import { spawn } from 'node:child_process';
import { readFile, stat } from 'node:fs/promises';
import { dirname } from 'node:path';
import assert from 'node:assert/strict';
const executable = '/Applications/Snapin.app/Contents/Helpers/snapin-mcp';
const child = spawn(executable, [], { stdio: ['pipe', 'pipe', 'pipe'] });
let buffer = '', nextID = 0;
const pending = new Map();
child.stdout.setEncoding('utf8');
child.stdout.on('data', chunk => {
  buffer += chunk;
  for (let end; (end = buffer.indexOf('\n')) >= 0;) {
    const response = JSON.parse(buffer.slice(0, end)); buffer = buffer.slice(end + 1);
    const waiter = pending.get(response.id);
    if (waiter) { pending.delete(response.id); clearTimeout(waiter.timer); waiter.resolve(response); }
  }
});
child.stderr.on('data', chunk => process.stderr.write(chunk));
child.on('error', error => { for (const waiter of pending.values()) waiter.reject(error); });
function request(method, params = {}) {
  const id = ++nextID;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`${method} timed out`)), 90000);
    pending.set(id, { resolve, reject, timer });
    child.stdin.write(JSON.stringify({ jsonrpc: '2.0', id, method, params }) + '\n');
  });
}
async function tool(name, args = {}) {
  const response = await request('tools/call', { name, arguments: args });
  assert.equal(response.error, undefined, JSON.stringify(response.error));
  return response.result;
}
function checkImage(result) {
  assert.equal(result.isError, false, JSON.stringify(result.structuredContent));
  const image = result.content.find(item => item.type === 'image');
  assert.ok(image, 'native MCP image content missing');
  const bytes = Buffer.from(image.data, 'base64');
  assert.equal(bytes.subarray(1, 4).toString(), 'PNG');
  assert.equal(result.structuredContent.image.base64Data, undefined, 'duplicate base64');
  assert.ok(result.structuredContent.image.widthPixels <= 1024);
  return { width: result.structuredContent.image.widthPixels,
    height: result.structuredContent.image.heightPixels, bytes: bytes.length };
}
try {
  const initialized = await request('initialize', {
    protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'snapin-smoke', version: '1' }
  });
  assert.equal(initialized.result.serverInfo.name, 'snapin-mcp');
  child.stdin.write(JSON.stringify({ jsonrpc: '2.0', method: 'notifications/initialized' }) + '\n');
  const catalog = await request('tools/list');
  assert.deepEqual(catalog.result.tools.map(x => x.name).sort(),
    ['capture', 'deliver_capture', 'edit_capture', 'get_last_capture', 'list_capture_targets', 'process_capture', 'screen_status']);
  const status = await tool('screen_status');
  assert.equal(status.isError, false, JSON.stringify(status));
  console.log('status:', JSON.stringify(status.structuredContent));
  if (process.argv.includes('--workflows')) {
    const started = performance.now();
    const capture = await tool('capture', { target: { type: 'frontmost_window' },
      purpose: 'Verify Snapin crop, annotation and composition pipeline', maximum_dimension: 1024,
      include_ocr: true });
    checkImage(capture);
    const original = capture.structuredContent;
    const w = original.image.widthPixels, h = original.image.heightPixels;
    for (const block of original.ocr.blocks) {
      const r = block.boundingBoxPixels;
      assert.ok(r.x >= -1 && r.y >= -1 && r.x + r.width <= w + 1 && r.y + r.height <= h + 1);
    }
    const edited = await tool('edit_capture', { capture_id: original.captureID, expected_revision: 0,
      operations: [
        { action: 'add', annotation: { id: 'step', kind: 'number', text: '1', rect: { x: 4, y: 4, width: 28, height: 28 } } },
        { action: 'add', annotation: { id: 'spot', kind: 'spotlight', rect: { x: 2, y: 2, width: Math.min(w - 4, 120), height: Math.min(h - 4, 80) } } }
      ] });
    checkImage(edited);
    const crop = await tool('process_capture', { action: 'crop', capture_ids: [original.captureID],
      rect: { x: 0, y: 0, width: Math.min(w, 100), height: Math.min(h, 80) } });
    checkImage(crop);
    assert.notEqual(crop.structuredContent.captureID, original.captureID);
    assert.ok(crop.structuredContent.image.widthPixels >= Math.min(w, 100));
    const compare = await tool('process_capture', { action: 'compare', capture_ids: [original.captureID, original.captureID] });
    checkImage(compare);
    assert.equal(compare.structuredContent.comparison.changedFraction, 0);
    const combined = await tool('process_capture', { action: 'combine',
      capture_ids: [compare.structuredContent.captureID, compare.structuredContent.captureID], layout: 'vertical', gap: 16 });
    assert.equal(combined.isError, false, JSON.stringify(combined.structuredContent));
    assert.equal(combined.structuredContent.image.heightPixels, h * 2 + 16);
    const combinedEdit = await tool('edit_capture', { capture_id: combined.structuredContent.captureID,
      expected_revision: 0, operations: [{ action: 'add', annotation: { id: 'frame', kind: 'rect', rect: { x: 1, y: 1, width: 20, height: 20 } } }] });
    assert.equal(combinedEdit.isError, false, JSON.stringify(combinedEdit.structuredContent));
    assert.equal(combinedEdit.structuredContent.image.heightPixels, h * 2 + 16);
    const expiredDelivery = await tool('deliver_capture', { capture_id: 'missing-smoke-capture', action: 'copy' });
    assert.equal(expiredDelivery.isError, true);
    assert.equal(expiredDelivery.structuredContent.error.code, 'EXPIRED');
    console.log('workflows: PASS (OCR boxes, number/spotlight, native crop, compare, combine/edit dimensions, expired delivery; no clipboard/file output), ms=' + Math.round(performance.now() - started));
  }
  if (process.argv.includes('--edit')) {
    const capture = await tool('capture', { target: { type: 'frontmost_window' },
      purpose: 'Verify Snapin MCP editing lifecycle', maximum_dimension: 1024 });
    checkImage(capture);
    const original = capture.structuredContent;
    assert.equal(original.editingAvailable, true);
    const annotation = { id: 'smoke-focus', kind: 'rect', color: '#FF3B30', line_width: 3,
      rect: { x: 5, y: 5, width: Math.min(100, original.image.widthPixels - 10), height: Math.min(60, original.image.heightPixels - 10) } };
    let revision = 0;
    for (const command of [
      { operations: [{ action: 'add', annotation }] },
      { operations: [{ action: 'update', annotation: { ...annotation, color: '#000000' } }] },
      { action: 'undo' }, { action: 'redo' },
      { operations: [{ action: 'delete', id: annotation.id }] }
    ]) {
      const result = await tool('edit_capture', { capture_id: original.captureID, expected_revision: revision, ...command });
      checkImage(result);
      revision += 1;
      assert.equal(result.structuredContent.captureID, original.captureID);
      assert.equal(result.structuredContent.revision, revision);
      assert.equal(result.structuredContent.image.widthPixels, original.image.widthPixels);
      assert.equal(result.structuredContent.ocr, undefined);
      assert.equal(result.structuredContent.image.localPreviewPath, undefined);
    }
    const stale = await tool('edit_capture', { capture_id: original.captureID, expected_revision: 0, action: 'undo' });
    assert.equal(stale.isError, true);
    console.log('edit: PASS (add/update/undo/redo/delete, stable dimensions/ID, stale revision denied)');
  }
  if (process.argv.includes('--preview')) {
    const result = await tool('capture', { target: { type: 'frontmost_window' },
      purpose: 'Verify Snapin temporary preview output', maximum_dimension: 1024, preview_file: true });
    checkImage(result);
    const path = result.structuredContent.image.localPreviewPath;
    assert.ok(path?.startsWith('/'), 'preview must have a real absolute path');
    assert.equal((await stat(path)).mode & 0o777, 0o600);
    assert.equal((await stat(dirname(path))).mode & 0o777, 0o700);
    assert.equal((await readFile(path)).equals(Buffer.from(result.content.find(x => x.type === 'image').data, 'base64')), true);
    console.log('preview: PASS (native image equals private temporary PNG)');
  }
  if (process.argv.includes('--capture')) {
    const targets = await tool('list_capture_targets');
    assert.equal(targets.isError, false, JSON.stringify(targets));
    const displays = targets.structuredContent.targets.filter(t => t.kind === 'display');
    const windows = targets.structuredContent.targets.filter(t => t.kind === 'window');
    console.log('targets:', JSON.stringify({ displays: displays.length, windows: windows.length }));
    assert.ok(displays.length > 0);
    for (const type of ['current_display', 'frontmost_window']) {
      const start = performance.now();
      const result = await tool('capture', { target: { type }, purpose: 'Snapin MCP integration test', maximum_dimension: 1024 });
      console.log(type + ':', JSON.stringify({ ...checkImage(result), milliseconds: Math.round(performance.now() - start) }));
    }
    for (const display of displays) {
      const frame = display.framePoints;
      const result = await tool('capture', { target: {
        type: 'region', display_token: display.token, coordinate_space: 'screen_points',
        rect: { x: frame.x + 20, y: frame.y + 20, width: Math.min(320, frame.width - 40), height: Math.min(160, frame.height - 40) }
      }, purpose: 'Verify display coordinates', maximum_dimension: 1024, include_ocr: true });
      console.log('region:', JSON.stringify({ ...checkImage(result), ocrBlocks: result.structuredContent.ocr.blocks.length }));
    }
    const invalid = await tool('capture', { target: { type: 'target', token: 'invalid' }, purpose: 'Verify stale target errors' });
    assert.equal(invalid.isError, true);
    const last = await tool('get_last_capture');
    assert.equal(last.isError, false);
    console.log('last_capture:', last.content.some(x => x.type === 'image') ? 'available' : 'empty');
  } else if (status.structuredContent.broker === 'consent_required') {
    const denied = await tool('capture', { purpose: 'Verify disabled setting' });
    assert.equal(denied.structuredContent.error.code, 'CONSENT_REQUIRED');
    console.log('disabled gate: PASS');
  }
  console.log('PASS: installed MCP smoke checks');
} finally {
  for (const waiter of pending.values()) clearTimeout(waiter.timer);
  child.stdin.end(); child.kill();
}
