import { createReadStream } from 'node:fs';
import { realpath, stat } from 'node:fs/promises';
import http from 'node:http';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(fileURLToPath(new URL('../dist/', import.meta.url)));
const host = '127.0.0.1';
const port = 4175;
const types = { '.html': 'text/html; charset=utf-8', '.css': 'text/css; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.json': 'application/json; charset=utf-8', '.png': 'image/png', '.svg': 'image/svg+xml', '.dmg': 'application/x-apple-diskimage' };

function reply(response, status, message, method) {
  const body = `${message}\n`;
  response.writeHead(status, { 'Content-Type': 'text/plain; charset=utf-8', 'Content-Length': Buffer.byteLength(body), 'X-Content-Type-Options': 'nosniff', 'Cache-Control': 'no-store' });
  response.end(method === 'HEAD' ? undefined : body);
}

try { await stat(path.join(root, 'index.html')); }
catch { console.error('请先在 website 目录执行 npm run build。'); process.exit(1); }
const resolvedRoot = await realpath(root);

const server = http.createServer(async (request, response) => {
  if (!['GET', 'HEAD'].includes(request.method)) {
    response.setHeader('Allow', 'GET, HEAD');
    return reply(response, 405, 'Method not allowed', request.method);
  }
  try {
    // Decode before validation; never serve symlinks or paths outside the build.
    const pathname = decodeURIComponent((request.url ?? '/').split('?')[0]);
    if (!pathname.startsWith('/') || pathname.includes('\0') || pathname.includes('\\') || pathname.split('/').some(part => part === '..' || part.startsWith('.'))) {
      return reply(response, 403, 'Forbidden', request.method);
    }
    const relative = pathname === '/' ? 'index.html' : pathname.slice(1);
    const file = path.resolve(root, relative);
    if (!file.startsWith(`${root}${path.sep}`)) return reply(response, 403, 'Forbidden', request.method);
    const resolved = await realpath(file);
    if (!resolved.startsWith(`${resolvedRoot}${path.sep}`)) return reply(response, 403, 'Forbidden', request.method);
    const info = await stat(resolved);
    if (!info.isFile()) return reply(response, 404, 'Not found', request.method);
    const extension = path.extname(resolved).toLowerCase();
    const headers = {
      'Content-Type': types[extension] ?? 'application/octet-stream',
      'Content-Length': info.size,
      'X-Content-Type-Options': 'nosniff',
      'Referrer-Policy': 'same-origin',
      'Cache-Control': 'no-store',
      'Accept-Ranges': 'bytes'
    };
    if (extension === '.dmg') headers['Content-Disposition'] = `attachment; filename="${path.basename(resolved)}"`;
    let start = 0;
    let end = info.size - 1;
    let status = 200;
    if (request.headers.range) {
      const range = /^bytes=(\d*)-(\d*)$/.exec(request.headers.range);
      if (!range || (!range[1] && !range[2])) {
        response.setHeader('Content-Range', `bytes */${info.size}`);
        return reply(response, 416, 'Range not satisfiable', request.method);
      }
      if (!range[1]) start = Math.max(0, info.size - Number(range[2]));
      else start = Number(range[1]);
      if (range[1] && range[2]) end = Math.min(end, Number(range[2]));
      if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || start > end || start >= info.size) {
        response.setHeader('Content-Range', `bytes */${info.size}`);
        return reply(response, 416, 'Range not satisfiable', request.method);
      }
      status = 206;
      headers['Content-Range'] = `bytes ${start}-${end}/${info.size}`;
      headers['Content-Length'] = end - start + 1;
    }
    response.writeHead(status, headers);
    if (request.method === 'HEAD') return response.end();
    const stream = createReadStream(resolved, { start, end });
    stream.on('error', () => response.destroy());
    response.on('close', () => stream.destroy());
    stream.pipe(response);
  } catch (error) {
    reply(response, error instanceof URIError ? 400 : error.code === 'ENOENT' || error.code === 'ENOTDIR' ? 404 : 500, 'Not found', request.method);
  }
});
server.on('error', error => { console.error(`预览启动失败：${error.message}`); process.exitCode = 1; });
server.listen(port, host, () => console.log(`Snapin 本地预览：http://${host}:${port}（仅本机访问）`));
