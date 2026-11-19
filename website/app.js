const descriptions = {
  capture: "快捷键唤起，框选、标注、复制，一气呵成。",
  pin: "截完直接贴图，让参考留在眼前，思路不间断。",
  ocr: "框选文字，本机识别后直接复制，粘贴就能继续。",
  agent: "让 Agent 截图、圈出重点，也能交给你接着编辑。",
};
const demo = document.querySelector(".product-demo");
const tabs = [...document.querySelectorAll("[data-mode]")];
function selectMode(button, focus = false) {
  for (const tab of tabs) {
    const selected = tab === button;
    tab.setAttribute("aria-selected", String(selected));
    tab.tabIndex = selected ? 0 : -1;
  }
  demo.dataset.demo = button.dataset.mode;
  document
    .querySelector("#demo-panel")
    .setAttribute("aria-labelledby", button.id);
  document.querySelector("#demo-description").textContent =
    descriptions[button.dataset.mode];
  if (focus) button.focus();
}
tabs.forEach((button, index) => {
  button.addEventListener("click", () => selectMode(button));
  button.addEventListener("keydown", (event) => {
    let next;
    if (event.key === "ArrowRight") next = (index + 1) % tabs.length;
    if (event.key === "ArrowLeft")
      next = (index + tabs.length - 1) % tabs.length;
    if (event.key === "Home") next = 0;
    if (event.key === "End") next = tabs.length - 1;
    if (next !== undefined) {
      event.preventDefault();
      selectMode(tabs[next], true);
    }
  });
});

function validDownload(path) {
  return (
    typeof path === "string" && /^\.\/downloads\/Snapin-[\d.]+\.dmg$/.test(path)
  );
}
function el(tag, className, text) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (text !== undefined) element.textContent = text;
  return element;
}
let latestHash = "";
async function loadReleases() {
  try {
    const response = await fetch("./releases.json", { cache: "no-cache" });
    if (!response.ok) throw new Error("Release information is unavailable");
    const manifest = await response.json();
    const latest = manifest.releases.find(
      (release) => release.version === manifest.latest,
    );
    if (!latest || !validDownload(latest.download))
      throw new Error("Invalid release information");
    for (const node of document.querySelectorAll("[data-latest-version]"))
      node.textContent = `v${latest.version}`;
    for (const link of document.querySelectorAll("[data-download]"))
      link.href = latest.download;
    const systemVersion = latest.minimumOS.replace(/\.0$/, "");
    for (const node of document.querySelectorAll("[data-minimum-os]"))
      node.textContent = `macOS ${systemVersion}+`;
    for (const node of document.querySelectorAll("[data-architecture]"))
      node.textContent = latest.architecture;
    for (const node of document.querySelectorAll("[data-channel]"))
      node.textContent = latest.channel;
    for (const node of document.querySelectorAll("[data-system-requirements]"))
      node.textContent = `适用于 ${latest.architecture} Mac，macOS ${systemVersion} 或更新版本。`;
    if (Number.isSafeInteger(latest.bytes) && latest.bytes > 0) {
      document.querySelector("[data-latest-size]").textContent =
        `${(latest.bytes / 1024 / 1024).toFixed(1)} MB`;
    }
    if (/^[a-f0-9]{64}$/i.test(latest.sha256)) {
      latestHash = latest.sha256;
      document.querySelector("#checksum-value").textContent = latestHash;
      document.querySelector("#copy-checksum").disabled = !navigator.clipboard;
    } else
      document.querySelector("#checksum-value").textContent = "校验值暂不可用";
    const entries = [];
    for (const release of manifest.releases) {
      if (!validDownload(release.download)) continue;
      const article = el("article", "release-entry");
      article.append(
        el("div", "release-date", release.date.replaceAll("-", ".")),
      );
      const content = el("div", "release-content");
      const title = el("h3", "", release.version);
      if (release.version === manifest.latest)
        title.append(el("span", "version-badge", "当前版本"));
      content.append(title);
      const list = el("ul");
      for (const note of release.notes) list.append(el("li", "", note));
      content.append(list);
      const link = el("a", "release-download", "下载 ↓");
      link.href = release.download;
      link.download = "";
      link.setAttribute("aria-label", `下载 Snapin ${release.version}`);
      article.append(content, link);
      entries.push(article);
    }
    if (entries.length)
      document.querySelector("#release-list").replaceChildren(...entries);
  } catch {
    // The static HTML keeps the current download working even if metadata fails.
    document.querySelector("#checksum-value").textContent =
      "校验信息暂不可用，请稍后重试。";
  }
}
loadReleases();
document.querySelector("#copy-checksum").addEventListener("click", async () => {
  if (!latestHash) return;
  const status = document.querySelector("#checksum-status");
  try {
    await navigator.clipboard.writeText(latestHash);
    status.textContent = "SHA-256 校验值已复制";
  } catch {
    status.textContent = "暂时无法复制，可以手动选择校验值。";
  }
});
