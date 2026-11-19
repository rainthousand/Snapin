import { createHash } from 'node:crypto';
import { createReadStream } from 'node:fs';
import { constants, copyFile, lstat, mkdir, mkdtemp, readFile, realpath, rename, rm, rmdir, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const siteRoot = fileURLToPath(new URL('../', import.meta.url));
const projectRoot = path.resolve(siteRoot, '..');
const outputRoot = path.join(siteRoot, 'dist');
const marker = '.snapin-site-output';
const versionPattern = /^\d+\.\d+\.\d+$/;
const checkOnly = process.argv.includes('--check');
const assetSources = { 'styles.css': path.join(siteRoot, 'styles.css'), 'app.js': path.join(siteRoot, 'app.js'), 'assets/app-icon.png': path.join(projectRoot, 'Resources', 'AppIcon.png') };

function requireValue(condition, message) {
  if (!condition) throw new Error(message);
}

async function digest(file) {
  const hash = createHash('sha256');
  for await (const chunk of createReadStream(file)) hash.update(chunk);
  return hash.digest('hex');
}

function publicRelease(release) {
  const { version, build, date, minimumOS, architecture, channel, notes } = release;
  return { version, build, date, minimumOS, architecture, channel, notes,
    download: `./downloads/Snapin-${version}.dmg` };
}

function escapeHTML(value) {
  return String(value).replace(/[&<>"']/g, character => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[character]);
}

async function renderHTML(directory, latest, releases) {
  let html = await readFile(path.join(siteRoot, 'index.html'), 'utf8');
  let downloads = 0;
  html = html.replace(/<a\b[^>]*>/gi, tag => {
    if (!/\sdata-download(?:\s|=|>)/i.test(tag)) return tag;
    requireValue(/\bhref\s*=\s*(["'])[^"']*\1/i.test(tag), 'data-download 链接缺少 href。');
    downloads += 1;
    return tag.replace(/\bhref\s*=\s*(["'])[^"']*\1/i, `href="${escapeHTML(latest.download)}"`);
  });
  requireValue(downloads > 0, '页面缺少 data-download 下载链接。');
  const minimumOS = latest.minimumOS.replace(/\.0$/, '');
  const fields = {
    'data-latest-version': `v${latest.version}`,
    'data-minimum-os': `macOS ${minimumOS}+`,
    'data-architecture': latest.architecture,
    'data-channel': latest.channel,
    'data-system-requirements': `适用于 ${latest.architecture} Mac，macOS ${minimumOS} 或更新版本。`
  };
  for (const [attribute, text] of Object.entries(fields)) {
    // These explicit markers belong to plain-text elements in the source template.
    // Refuse missing/nested content instead of accidentally rewriting unrelated UI.
    const expression = new RegExp(`(<([a-z][\\w:-]*)\\b[^>]*\\s${attribute}(?=\\s|=|>)[^>]*>)[^<]*(<\\/\\2\\s*>)`, 'gi');
    let replaced = 0;
    html = html.replace(expression, (_match, opening, _tag, closing) => {
      replaced += 1;
      return `${opening}${escapeHTML(text)}${closing}`;
    });
    requireValue(replaced > 0, `页面缺少纯文本 ${attribute} 标记。`);
  }
  const history = releases.map(release => `<article class="release-entry"><div class="release-date">${escapeHTML(release.date.replaceAll('-', '.'))}</div><div class="release-content"><h3>${escapeHTML(release.version)}${release.version === latest.version ? ' <span class="version-badge">当前版本</span>' : ''}</h3><ul>${release.notes.map(note => `<li>${escapeHTML(note)}</li>`).join('')}</ul></div><a class="release-download" href="${escapeHTML(release.download)}" aria-label="下载 Snapin ${escapeHTML(release.version)}" download>下载 ↓</a></article>`).join('\n');
  const historyRegion = /<!-- releases:start -->[\s\S]*?<!-- releases:end -->/;
  requireValue(historyRegion.test(html), '页面缺少版本记录区域。');
  html = html.replace(historyRegion, () => `<!-- releases:start -->\n${history}\n<!-- releases:end -->`);
  for (const file of Object.keys(assetSources)) {
    const revision = (await digest(path.join(directory, file))).slice(0, 12);
    const escaped = file.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const expression = new RegExp(`(["'])\\./${escaped}\\1`, 'g');
    requireValue(expression.test(html), `页面缺少静态资源引用：${file}`);
    expression.lastIndex = 0;
    html = html.replace(expression, `"./${file}?v=${revision}"`);
  }
  return html;
}

async function loadManifest() {
  const manifest = JSON.parse(await readFile(path.join(siteRoot, 'releases.json'), 'utf8'));
  requireValue(manifest.product === 'Snapin', 'product 必须是 Snapin。');
  requireValue(Array.isArray(manifest.releases) && manifest.releases.length > 0, '请至少配置一个版本。');
  const versions = new Set();
  for (const release of manifest.releases) {
    requireValue(versionPattern.test(release.version), 'version 应为 x.y.z。');
    requireValue(!versions.has(release.version), `版本重复：${release.version}`);
    versions.add(release.version);
    requireValue(Number.isSafeInteger(release.build) && release.build > 0, `${release.version} 的 build 无效。`);
    requireValue(/^\d{4}-\d{2}-\d{2}$/.test(release.date) && !Number.isNaN(Date.parse(release.date)), `${release.version} 的日期无效。`);
    requireValue(/^\d+\.\d+(?:\.\d+)?$/.test(release.minimumOS), `${release.version} 的最低系统版本无效。`);
    requireValue(release.architecture === 'Apple Silicon', `${release.version} 尚未配置其他芯片的安装包。`);
    requireValue(typeof release.channel === 'string' && release.channel.length > 0, `${release.version} 缺少发布渠道。`);
    requireValue(Array.isArray(release.notes) && release.notes.length > 0 && release.notes.every(note => typeof note === 'string' && note.trim().length > 0), `${release.version} 缺少更新内容。`);
    requireValue(release.artifact === `../dist/Snapin-${release.version}/Snapin.dmg`, `${release.version} 的安装包必须来自项目对应版本的 dist 目录。`);
    const source = path.resolve(siteRoot, release.artifact);
    requireValue((await lstat(source)).isFile(), `安装包不是普通文件：${release.version}`);
    requireValue(await realpath(source) === source, `安装包路径不能包含符号链接：${release.version}`);
  }
  requireValue(versions.has(manifest.latest), 'latest 必须指向清单里的版本。');
  return manifest;
}

async function verifyOutput(manifest, directory = outputRoot) {
  const publicManifest = JSON.parse(await readFile(path.join(directory, 'releases.json'), 'utf8'));
  const latest = JSON.parse(await readFile(path.join(directory, 'latest.json'), 'utf8'));
  requireValue(publicManifest.product === manifest.product && publicManifest.latest === manifest.latest, '公开版本清单与源清单不一致。请重新构建。');
  requireValue(publicManifest.releases.length === manifest.releases.length, '公开版本清单数量不一致。');
  for (const release of manifest.releases) {
    const published = publicManifest.releases.find(item => item.version === release.version);
    requireValue(published && !('artifact' in published), '公开清单不得包含本机安装包路径。');
    for (const [key, value] of Object.entries(publicRelease(release))) {
      requireValue(JSON.stringify(published[key]) === JSON.stringify(value), `${release.version} 的公开 ${key} 与源清单不一致。`);
    }
    const file = path.join(directory, 'downloads', `Snapin-${release.version}.dmg`);
    const info = await stat(file);
    requireValue(info.size === published.bytes && published.bytes > 0, `${release.version} 的包大小不一致。`);
    requireValue(await digest(file) === published.sha256, `${release.version} 的下载文件校验不通过。`);
    requireValue(await digest(path.resolve(siteRoot, release.artifact)) === published.sha256, `${release.version} 的下载文件与原安装包不一致。`);
  }
  const expectedLatest = { product: manifest.product, ...publicManifest.releases.find(item => item.version === manifest.latest) };
  requireValue(JSON.stringify(latest) === JSON.stringify(expectedLatest), 'latest.json 与当前版本不一致。');
  for (const file of ['index.html', 'styles.css', 'app.js', 'assets/app-icon.png']) {
    requireValue((await stat(path.join(directory, file))).size > 0, `缺少页面文件：${file}`);
  }
  for (const [file, source] of Object.entries(assetSources)) {
    requireValue(await digest(path.join(directory, file)) === await digest(source), `静态资源与源码不一致：${file}。请重新构建。`);
  }
  requireValue(await readFile(path.join(directory, 'index.html'), 'utf8') === await renderHTML(directory, expectedLatest, publicManifest.releases), '页面的下载、版本信息或资源哈希与当前清单不一致。请重新构建。');
  console.log(`校验通过：${publicManifest.releases.length} 个安装包，当前版本 ${manifest.latest}。`);
}

async function build() {
  const manifest = await loadManifest();
  if (checkOnly) return verifyOutput(manifest);
  // A staged allowlist prevents histories, credentials, or application support files
  // from entering the website. Only these web files and named release DMGs are copied.
  const staging = await mkdtemp(path.join(siteRoot, '.build-'));
  let previous;
  try {
    await mkdir(path.join(staging, 'assets'));
    await mkdir(path.join(staging, 'downloads'));
    for (const [file, source] of Object.entries(assetSources)) {
      await copyFile(source, path.join(staging, file), constants.COPYFILE_EXCL);
    }
    const releases = [];
    for (const release of manifest.releases) {
      const destination = path.join(staging, 'downloads', `Snapin-${release.version}.dmg`);
      await copyFile(path.resolve(siteRoot, release.artifact), destination, constants.COPYFILE_EXCL);
      const info = await stat(destination);
      releases.push({ ...publicRelease(release), bytes: info.size, sha256: await digest(destination) });
    }
    const published = { product: manifest.product, latest: manifest.latest, releases };
    const latest = { product: manifest.product, ...releases.find(item => item.version === manifest.latest) };
    await writeFile(path.join(staging, 'index.html'), await renderHTML(staging, latest, releases), { flag: 'wx' });
    await writeFile(path.join(staging, 'releases.json'), `${JSON.stringify(published, null, 2)}\n`);
    await writeFile(path.join(staging, 'latest.json'), `${JSON.stringify(latest, null, 2)}\n`);
    await writeFile(path.join(staging, marker), 'Generated by Snapin website/scripts/build.mjs\n');
    await verifyOutput(manifest, staging);
    try {
      await stat(outputRoot);
      requireValue((await lstat(outputRoot)).isDirectory(), 'website/dist 必须是普通目录。');
      requireValue((await readFile(path.join(outputRoot, marker), 'utf8')).startsWith('Generated by Snapin'), 'website/dist 不是此脚本生成的目录，已停止替换。');
      previous = await mkdtemp(path.join(siteRoot, '.previous-'));
      // mkdtemp reserves a unique location; remove its empty directory before rename.
      await rmdir(previous);
      await rename(outputRoot, previous);
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
    }
    await rename(staging, outputRoot);
    if (previous) await rm(previous, { recursive: true });
    console.log(`本地网站已构建：${outputRoot}。未执行任何部署。`);
  } catch (error) {
    await rm(staging, { recursive: true, force: true });
    if (previous) {
      try { await stat(outputRoot); }
      catch (lookupError) { if (lookupError.code === 'ENOENT') await rename(previous, outputRoot); }
    }
    throw error;
  }
}

build().catch(error => { console.error(`构建失败：${error.message}`); process.exitCode = 1; });
