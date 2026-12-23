// Local, deterministic fixtures. No filesystem, process, or monitoring integration.
const $ = (s) => document.querySelector(s),
  root = document.documentElement;
const pages = ["现在", "应用", "目录", "空间地图", "磁盘", "历史分析"];
const paths = {
  now: "M3 17a10 10 0 1 1 18 0L19 19H5ZM12 14l5-6M6 12h1m10 0h1M12 5v1",
  apps: "m12 3 10 5-10 5L2 8zM2 12l10 5 10-5M2 16l10 5 10-5",
  folder: "M2 6q0-2 2-2h6l2 3h8q2 0 2 2v9q0 2-2 2H4q-2 0-2-2zM2 10h20",
  map: "M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z",
  disk: "M3 14l2-9h14l2 9v5H3zM3 14h18m-4 2.5h1",
  history: "M3 3v17h18M6 15l4-5 4 2 6-7",
  motion: "M2 7h6l5 5h8M2 12h4M2 17h6l5-5M17 8l4 4-4 4",
  sun: "M17 12a5 5 0 1 1-10 0 5 5 0 0 1 10 0M12 1v2m0 18v2M1 12h2m18 0h2M4 4l2 2m12 12 2 2M4 20l2-2M18 6l2-2",
  moon: "M21 14A9 9 0 1 1 10 3a8 8 0 0 0 11 11Z",
  pause: "M8 5v14M16 5v14",
  play: "M6 4v16l13-8z",
  arrow: "m9 6 6 6-6 6",
  down: "M12 4v16m-6-6 6 6 6-6",
  up: "M12 20V4m-6 6 6-6 6 6",
  alert: "M12 3 2 21h20ZM12 10v4m0 3v.1",
  close: "M5 5l14 14M19 5 5 19",
  info: "M21 12a9 9 0 1 1-18 0 9 9 0 1 1 18 0M12 11v5m0-9v.5",
  check: "M4 12l5 5L20 6",
};
const icon = (name, size = 17) =>
  `<svg width="${size}" height="${size}" viewBox="0 0 24 24" stroke="currentColor" stroke-width="${name === "pause" ? 3 : 1.75}" fill="none" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${paths[name]}"/></svg>`;
const img = (name) =>
  name === "disk"
    ? icon("disk", 23)
    : `<img src="../../Sources/FindDiskKillerApp/Resources/${name}.png" alt="">`;
const btn = (a, label, c = "control", attrs = "") =>
  `<button data-do="${a}" class="${c}" ${attrs}>${label}</button>`;
const unit = (n, u) => `${n}<span class="unit">${u}</span>`;
const detail = (label, value) => `<div class="spread"><span>${label}</span><b>${value}</b></div>`;
const segments = (a, titles, current, disabled = false) =>
  `<div class="segments">${titles.map((t, i) => btn(a + i, t, "", `aria-pressed="${i === current}" ${disabled ? "disabled" : ""}`)).join("")}</div>`;
const meter = (pct, color = "var(--write)") =>
  `<span class="meter"><i style="width:${pct}%;background:${color}"></i></span>`;
let page = 0,
  paused = false,
  range = 0,
  frozenRange = 0,
  sort = 1,
  ascending = false,
  query = "",
  scope = 0,
  period = 0,
  metric = 0,
  refreshState = 0;
let loading = false;
const shownRange = () => (page === 0 && paused ? frozenRange : range);
const ranges = ["1 分钟", "15 分钟", "1 小时"],
  periods = ["7 天", "30 天", "1 年"];
const labels = ["应用", "当前写入", "当前读取", "CPU", "累计写入"];
const apps = [
  ["Xcode", 21.4, 5.3, 36.4, 676, "xcode"],
  ["Docker", 4.6, 1.8, 12.5, 194, "docker"],
  ["Google Chrome", 2.8, 0.6, 8.2, 110, "chrome"],
  ["Codex", 1.3, 0.3, 4.7, 65, "codex-openai"],
  ["macOS 与存储层", 0.9, 0.2, 2.1, 46, "disk"],
  ["Python", 0.6, 0.2, 5.4, 30, "python"],
  ["Bun", 0, 0, 0.4, 14, "bun"],
];
const volumes = [
  ["Macintosh HD", 71.4, "1 TB"],
  ["Workspace", 42.8, "2 TB"],
];
const navIcons = ["now", "apps", "folder", "map", "disk", "history"];
$("nav").innerHTML = pages
  .map(
    (t, i) =>
      (["<p>实时监测</p>", "", "", "<p>存储与分析</p>"][i] || "") +
      btn("page" + i, icon(navIcons[i]) + t, ""),
  )
  .join("");
function tools() {
  const dark = root.dataset.theme === "dark";
  $(".tools").innerHTML =
    btn(
      "loading",
      icon("apps") + (loading ? "显示示例结果" : "预览加载态"),
      "",
      'aria-pressed="' + loading + '"',
    ) +
    btn("theme", icon(dark ? "sun" : "moon") + (dark ? "浅色外观" : "深色外观"), "") +
    btn("motion", icon("motion") + (root.classList.contains("reduce") ? "恢复动效" : "减少动态效果"), "") +
    btn("about", icon("info") + "关于预览", "");
}
function header(status = "", controls = "") {
  $("header").innerHTML = `<h1>${pages[page]}</h1>${status}<div class="actions">${controls}</div>`;
}
function modal(title, body) {
  const d = $("dialog");
  d.innerHTML = `<div class="spread"><h2 id="dialogTitle">${title}</h2>${btn("close", icon("close"), "control", 'aria-label="关闭"')}</div><div class="modalBody">${body}</div>`;
  d.showModal();
}
const write = [
  5, 6, 5, 4, 6, 8, 7, 9, 16, 11, 7, 6, 6, 5, 5, 6, 12, 23, 14, 9, 9, 7, 5, 4, 5, 6, 7, 5, 7, 8, 11, 20, 17,
  14, 19, 32, 28, 21, 24, 17, 14, 16, 22, 28, 24, 27, 34, 32, 36.2, 29, 25, 24, 29, 27, 28, 31, 29, 31, 33,
  30, 35,
];
const read = [
  3, 3, 2, 2, 3, 4, 3, 6, 7, 9, 5, 4, 3, 4, 3, 3, 4, 6, 5, 4, 4, 3, 2, 1, 3, 3, 4, 3, 4, 4, 8, 10, 7, 5, 5, 4,
  6, 5, 4, 5, 5, 5, 6, 8, 7, 6, 5, 7, 9, 7, 6, 7, 9, 11, 7, 6, 7, 9, 10, 8, 9,
];
function series(r) {
  if (!r) return [write, read];
  return [write, read].map((s, k) =>
    s.map((v, i) =>
      i === 60 ? v : Math.round(s[(i * (r + 1)) % 61] * (k ? 1.1 : 1) + 2 * Math.sin(i / 4) ** 2),
    ),
  );
}
function plot(
  a,
  b,
  axis,
  title = "物理设备吞吐",
  primary = "写入",
  secondary = "读取",
  units = "MB/s",
  maximum = 40,
) {
  const y = (v) => 100 - (100 * v) / maximum;
  const line = (s) => s.map((v, i) => `${i ? "L" : "M"}${(i * 600) / (s.length - 1)} ${y(v)}`).join(" ");
  const grid = [0, 25, 50, 75, 100];
  const threshold = title === "物理设备吞吐";
  return `<div class="plot"><div class="plotHead"><h3>${title}</h3><span class="subtle">${units}</span><span class="key right"><i></i>${primary}</span><span class="key"><i class="dash"></i>${secondary}</span>${threshold ? '<span class="key"><i class="reference"></i>参考线 20</span>' : ""}</div>
<div class="graph" role="slider" aria-label="查看样本" aria-valuemin="0" aria-valuemax="${a.length - 1}" aria-valuenow="${a.length - 1}" tabindex="0">
<svg viewBox="0 0 600 100" preserveAspectRatio="none" aria-hidden="true"><defs><linearGradient id="fill${title}" x1="0" y1="0" x2="0" y2="1"><stop stop-color="var(--write)" stop-opacity=".27"/><stop offset="100%" stop-color="var(--write)" stop-opacity=".02"/></linearGradient></defs>
${grid.map((v) => `<path d="M0 ${v}H600M${v * 6} 0v100" stroke="var(--edge)" stroke-width=".8" vector-effect="non-scaling-stroke"/>`).join("")}
${threshold ? '<path d="M0 50H600" stroke="var(--warn)" stroke-width="1" opacity=".68" stroke-dasharray="4 5" vector-effect="non-scaling-stroke"/>' : ""}
<path d="${line(a)}V100H0Z" fill="url(#fill${title})"/>
<path d="${line(b)}" fill="none" stroke="var(--read)" stroke-width="1.6" stroke-dasharray="4 3" vector-effect="non-scaling-stroke"/>
<path d="${line(a)}" fill="none" stroke="var(--write)" stroke-linejoin="round" stroke-width="2.1" vector-effect="non-scaling-stroke"/></svg>
${grid.map((v) => `<span class="tick" style="top:${v}%">${((100 - v) * maximum) / 100}</span>`).join("")}<span class="end" style="left:100%;top:${y(a.at(-1))}%"></span><div class="cursor" hidden><i></i><div class="tip"></div></div></div>
<div class="spread xaxis">${axis.map((t) => `<span>${t}</span>`).join("")}</div></div>`;
}
function inspect(a, b, label, unit = "MB/s", names = ["写入", "读取"]) {
  const graph = $("dialog[open] .graph") || $("main .graph"),
    mark = graph.querySelector(".cursor"),
    tip = graph.querySelector(".tip");
  let pinned = false,
    i = a.length - 1;
  const ymax = Number(graph.querySelector(".tick").textContent);
  function show(index) {
    if (!mark.hidden && index === i && pinned === mark.classList.contains("pinned")) return;
    mark.classList.toggle("pinned", pinned);
    i = Math.max(0, Math.min(a.length - 1, index));
    mark.hidden = false;
    mark.style.left = (i * 100) / (a.length - 1) + "%";
    mark.firstElementChild.style.top = 100 - (a[i] * 100) / ymax + "%";
    tip.classList.toggle("flip", i > (a.length - 1) / 2);
    tip.innerHTML = `<b>${label(i)}</b>${pinned ? " · 已固定" : ""}<br><span class="write">${names[0]}　${a[i]} ${unit}</span><br><span class="read">${names[1]}　${b[i]} ${unit}</span>`;
    graph.setAttribute("aria-valuenow", i);
    graph.setAttribute("aria-valuetext", tip.textContent);
  }
  function pos(e) {
    const rect = graph.getBoundingClientRect();
    return Math.round(((e.clientX - rect.x) / rect.width) * (a.length - 1));
  }
  graph.onpointermove = (e) => {
    if (!pinned) show(pos(e));
  };
  graph.onpointerleave = () => {
    if (!pinned) mark.hidden = true;
  };
  graph.onclick = (e) => {
    pinned = !pinned;
    show(pos(e));
  };
  graph.onfocus = () => show(i);
  graph.onblur = () => {
    pinned = false;
    mark.hidden = true;
  };
  graph.onkeydown = (e) => {
    if (e.key === "Escape" && mark.hidden) return;
    if (["ArrowLeft", "ArrowRight", "Escape", "Enter", " "].includes(e.key)) {
      e.preventDefault();
      if (e.key === "Escape") {
        pinned = false;
        mark.hidden = true;
        return;
      }
      if (e.key === "Enter" || e.key === " ") pinned = !pinned;
      show(i + (e.key === "ArrowRight" ? 1 : e.key === "ArrowLeft" ? -1 : 0));
    }
  };
}
function timeLabel(i) {
  const sec = 14 * 3600 + 32 * 60 - (60 - i) * [1, 15, 60][shownRange()];
  return new Date(sec * 1000).toISOString().slice(11, 19);
}
function hero() {
  const [a, b] = series(shownRange());
  return `<section class="panel hero"><div class="heroGrid pad"><div class="summary"><h3 class="dim">磁盘写入 · 最近 5 秒</h3><div class="value">${unit("31.6", "MB/s")}</div>${detail("读取 · 5 秒", "8.40 MB/s")}${detail("区间写入峰值", Math.max(...a).toFixed(1) + " MB/s")}${detail("物理设备", "2 台")}</div>${plot(a, b, [0, 15, 30, 45, 60].map(timeLabel))}</div><div class="insight">${img("xcode")}<b>Xcode</b><span>写入最高</span><strong>21.4 MB/s</strong><span class="dim">应用全盘合计</span>${btn("app0", "查看应用详情" + icon("arrow", 14), "link")}</div></section>`;
}
function spark(color, values) {
  return `<svg viewBox="0 0 91 34" aria-hidden="true">${values.map((v, i) => `<rect x="${i * 6}" y="${34 - v}" width="4" rx="1" height="${v}" fill="var(--${color})" opacity="${0.53 + v / 75}"/>`).join("")}</svg>`;
}
function stats() {
  return (
    '<div class="strip panel">' +
    [
      ["CPU · 5 秒", "18.6", "%", spark("blue", [6, 8, 15, 24, 16, 9, 19, 24, 11, 14, 8, 13, 22, 18, 14])],
      ["网络 · 5 秒", "3.24", "MB/s", spark("read", [7, 4, 6, 14, 10, 12, 18, 26, 18, 23, 8, 31, 10, 12, 8])],
      ["已用内存", "24.8", "GB", '<span class="ring" style="--pct:38.75%;--blue:var(--violet)"></span>'],
      ["系统卷已用", "71.4", "%", '<span class="ring" style="--pct:71.4%"></span>'],
    ]
      .map(([t, v, u, g], i) =>
        btn("stat" + i, `<span><small>${t}</small><b>${unit(v, u)}</b></span>${g}`, "stat"),
      )
      .join("") +
    "</div>"
  );
}

function ranking() {
  const items = apps
    .map((a, i) => ({ a, i }))
    .filter(({ a }) => page === 0 || a[0].toLowerCase().includes(query.trim().toLowerCase()))
    .sort(({ a }, { a: b }) => (ascending ? 1 : -1) * (sort ? a[sort] - b[sort] : a[0].localeCompare(b[0])));
  $("#rowHint").textContent =
    page === 1 && query.trim() ? "匹配 " + items.length + " 项" : "6 个应用与系统层 · 全盘合计";
  const maximum = Math.max(...apps.map((a) => a[1]));
  $("#list").innerHTML =
    `<div class="row names">${labels.map((t, i) => btn("sort" + i, t + (sort === i ? icon(ascending ? "up" : "down", 13) : ""), sort === i ? "active" : "", `aria-label="按${t}排序${sort === i ? (ascending ? "，当前升序" : "，当前降序") : ""}"`)).join("")}</div>` +
    (items.length
      ? items
          .map(({ a, i }) =>
            btn(
              "app" + i,
              `<span class="flex">${img(a[5])}${a[0]}</span><span class="rate">${meter((100 * a[1]) / maximum)}<span>${a[1].toFixed(2)} MB/s</span></span><span>${a[2].toFixed(2)} MB/s</span><span>${a[3]}%</span><span>${a[4] * [1, 8, 24][shownRange()]} MB</span>${icon("arrow", 14)}`,
              "row",
            ),
          )
          .join("")
      : '<p class="empty">没有匹配的应用</p>');
}
function table() {
  return `<section class="panel"><div class="tableHead"><h2>活跃应用</h2><span class="dim" id="rowHint" role="status">6 个应用与系统层 · 全盘合计</span>${page === 0 ? btn("page1", "全部应用" + icon("arrow", 14), "link") : ""}</div><div id="list"></div></section>`;
}
function appDetail(i) {
  const a = apps[i];
  modal(
    img(a[5]) + " " + a[0],
    `<p class="dim">${i === 4 ? "系统服务、文件系统及无法进一步拆分的活动。" : "应用全盘合计。应用写入量与物理设备吞吐量的统计口径不同。"}</p>${detail("最近 5 秒写入", a[1] + " MB/s")}${detail("最近 5 秒读取", a[2] + " MB/s")}${detail("CPU", a[3] + "%")}${detail("累计写入 · " + ranges[shownRange()], a[4] * [1, 8, 24][shownRange()] + " MB")}`,
  );
}
function statDetail(i) {
  if (i === 3) {
    go(4);
    return;
  }
  const data = [
    ["CPU", "总占用", "系统", "%", "18.6", 40],
    ["网络", "下载", "上传", "MB/s", "3.24", 8],
    ["内存", "已用", "压缩", "GB", "24.8", 32],
  ][i];
  const [title, p, s, u, v, max] = data;
  const a = write.map((n, j) => +(i === 2 ? 24 + j / 75 : (n / 40) * max * 0.75).toFixed(2)),
    b = read.map((n) => +((n / 40) * max * 0.65).toFixed(2));
  if (i === 0) a.splice(-5, 5, 15, 16, 19, 21, 22);
  if (i === 1) {
    a.splice(-5, 5, 2, 2.4, 2.7, 2, 2.9);
    b.splice(-5, 5, 0.9, 0.8, 0.6, 1, 0.9);
  }
  modal(
    title + "趋势",
    `<p class="dim">${i === 1 ? "最近 5 秒收发合计" : i === 2 ? "已用内存" : "最近 5 秒平均占用"}　${v} ${u}</p>` +
      plot(a, b, [0, 15, 30, 45, 60].map(timeLabel), title, p, s, u, max),
  );
  inspect(a, b, timeLabel, u, [p, s]);
}
const sources = [
  ["Xcode", "xcode", 48.6, 12.4, "构建缓存", "开发工具"],
  ["Docker", "docker", 26.8, 0, "容器数据", "容器"],
  ["Codex", "codex-openai", 19.2, 0, "会话与配置", "AI 工具"],
  ["Homebrew", "homebrew", 14.4, 6.2, "下载缓存", "开发工具"],
  ["Google Chrome", "chrome", 11, 0, "用户数据", "应用与浏览器"],
];
const open = new Set([0]),
  picked = new Set();
const gib = (x) => x.toFixed(1) + " GiB";
const volCards = () =>
  volumes
    .map(
      ([name, pct, capacity]) =>
        `<div class="vol"><div class="spread"><span class="flex">${icon("disk")}${name}</span><b>${pct}%</b></div><div class="flex">${meter(pct, "var(--blue)")}<small>${capacity}</small></div></div>`,
    )
    .join("");
function storage() {
  header('<span class="dim">上次分析于 14:29</span>', btn("review", "查看已选项", "control", 'id="review"'));
  return `<div class="storageGrid"><section class="panel hero pad"><div class="spread"><div><h3 class="dim">已识别来源占用</h3><div class="value">${unit("120.0", "GiB")}</div></div><div><h3 class="dim">可清理候选</h3><div class="value write">${unit("18.6", "GiB")}</div></div></div>
<div class="composition">${sources.map(([t, _, v], i) => btn("reveal" + i, v > 18 ? t : "", "", `style="flex:${v};background:var(--c${i})" title="${t} · ${gib(v)}" aria-label="定位 ${t} · ${gib(v)}"`)).join("")}</div><small>仅统计已识别来源的分配空间，不代表整盘用量。</small></section><section class="panel pad"><h2>已挂载卷</h2>${volCards()}</section></div>
<section class="panel"><div class="tableHead"><h2>来源明细</h2><span class="right"></span>${segments("scope", ["全部", "有可清理项"], scope)}</div><div class="tree names"><span>来源 / 资源</span><span>占已识别空间</span><span>占用</span><span>可清理候选</span></div>${sources.map(([name, file, size, safe, item, group], i) => (scope && !safe ? "" : `<div class="branch" id="src${i}">${btn("tree" + i, `<span class="flex">${icon("arrow", 14)}${img(file)}${name}<small>${group}</small></span><span class="rate">${meter(size / 1.2, `var(--c${i})`)}<span>${(size / 1.2).toFixed(1)}%</span></span><span>${gib(size)}</span><span class="${safe ? "write" : "dim"}">${safe ? gib(safe) : "—"}</span>`, "tree", `aria-expanded="${open.has(i)}" aria-controls="children${i}"`)}<div class="children" id="children${i}" ${open.has(i) ? "" : "hidden"}>${safe ? `<label class="spread"><span class="flex"><input type="checkbox" value="${i}" ${picked.has(i) ? "checked" : ""}>${item}<small>可重新生成</small></span>${gib(safe)}</label>` : ""}<div class="spread dim"><span class="flex">${icon("info", 15)}${safe ? "其余数据" : item} · 不纳入清理</span>${gib(size - safe)}</div></div></div>`)).join("")}</section>`;
}
function selection() {
  const b = $("#review");
  const size = [...picked].reduce((v, i) => v + sources[i][3], 0);
  b.disabled = !picked.size;
  b.className = picked.size ? "primary" : "control";
  b.textContent = picked.size ? "核对 " + picked.size + " 项 · " + gib(size) : "未选择清理项";
}
function historyStatus() {
  header(
    '<span class="dim" role="status">' +
      ["归档快照", "正在刷新 · 仍显示上次结果", "刷新失败 · 已保留上次结果"][refreshState] +
      "</span>",
    segments("period", periods, period) +
      btn("refresh", ["预览刷新态", "预览失败态", "恢复预览"][refreshState]),
  );
}
function showHistory() {
  historyStatus();
  const count = [7, 30, 12][period],
    a = Array.from({ length: count }, (_, i) => write[(i * 5 + 13) % 61] + 4),
    b = Array.from({ length: count }, (_, i) => read[(i * 5 + 13) % 61]);
  const label = (i) => (period === 2 ? i + 1 + " 月" : "第 " + (i + 1) + " 天");
  const total = a.reduce((s, n) => s + n, 0);
  $("#content").innerHTML =
    `<div class="panel pad heroGrid hero"><div class="summary"><h3 class="dim">累计写入 · ${periods[period]}</h3><div class="value">${unit(total, "GB")}</div>${detail("累计读取", b.reduce((s, n) => s + n, 0) + " GB")}${detail("数据覆盖", "100%")}</div>${plot(a, b, [0, Math.floor(count / 2), count - 1].map(label), "磁盘活动", "写入", "读取", "GB", 44)}</div>
<section class="panel pad"><h2>应用写入排名</h2>${apps
      .slice(0, 4)
      .map(
        (a, i) =>
          `<div class="historyRow"><span class="flex">${img(a[5])}${a[0]}</span>${meter([45, 25, 16, 6][i])}<span>${(total * [0.45, 0.25, 0.16, 0.06][i]).toFixed(1)} GB</span></div>`,
      )
      .join("")}<small>示例展示前四项，应用活动与设备统计分别计量。</small></section>`;
  inspect(a, b, label, "GB");
}
function directory() {
  header(
    '<span class="dim">文件请求 · 追踪样例</span>',
    segments("metric", ["写入优先", "读取优先"], metric),
  );
  const rows = [
    ["~/Library/Developer/Xcode/DerivedData", "Xcode", 384, 52],
    ["~/Library/Containers", "Docker", 113, 184],
    ["~/Library/Caches", "Google Chrome", 45, 78],
  ];
  return `<section class="panel"><div class="tableHead"><h2>目录读写排名</h2><small>按请求字节统计</small></div>${rows
    .sort((a, b) => b[2 + metric] - a[2 + metric])
    .map(
      ([path, name, w, r]) =>
        `<details><summary><span class="flex">${icon("arrow", 14)}${icon("folder")}${path}</span><span>${metric ? "读取 " + r : "写入 " + w} MB</span></summary><div class="children"><div class="spread dim"><span>${name}</span><span>写入 ${w} MB　读取 ${r} MB</span></div></div></details>`,
    )
    .join("")}</section>`;
}
function previewLoading() {
  const c = $("#content");
  c.inert = loading;
  c.classList.toggle("skeleton", loading);
  c.setAttribute("aria-busy", loading);
  if (!loading) return;
  const status = $("header .status");
  status.textContent = "正在建立采样";
  status.className = "status dim";
  status.setAttribute("role", "status");
  document.querySelectorAll("header button").forEach((b) => (b.disabled = true));
}
function render() {
  const active = document.activeElement?.dataset.do,
    c = $("#content");
  const controls = segments("range", ranges, shownRange(), paused && page === 0);
  if (page === 0) {
    header(
      `<span class="status warn">${icon(paused ? "pause" : "alert")}${paused ? "已冻结于 14:32:00" : "磁盘写入偏高"}</span>`,
      controls +
        btn(
          "pause",
          icon(paused ? "play" : "pause", 14) + (paused ? "返回实时" : "暂停跟随"),
          "control",
          `aria-pressed="${paused}"`,
        ),
    );
    c.innerHTML = hero() + stats() + table();
    inspect(...series(shownRange()), timeLabel);
    ranking();
  }
  if (page === 1) {
    header("", controls + '<input type="search" aria-label="搜索应用" placeholder="搜索应用">');
    c.innerHTML = table();
    $("input").value = query;
    $("input").oninput = (e) => {
      query = e.target.value;
      ranking();
    };
    ranking();
  }
  if (page === 2) c.innerHTML = directory();
  if (page === 3) {
    c.innerHTML = storage();
    selection();
  }
  if (page === 4) {
    header('<span class="dim">物理设备总计 · 不含虚拟磁盘</span>', controls);
    c.innerHTML = hero() + `<section class="panel pad"><h2>已挂载卷</h2>${volCards()}</section>`;
    inspect(...series(shownRange()), timeLabel);
  }
  if (page === 5) showHistory();
  previewLoading();
  if (active) $(`[data-do="${active}"]`)?.focus({ preventScroll: true });
}
const scrolls = [];
function go(i) {
  if (i === page && $("nav [aria-current=page]")) return;
  if (loading) {
    loading = false;
    tools();
  }
  scrolls[page] = $("main").scrollTop;
  page = i;
  document
    .querySelectorAll("nav button")
    .forEach((b, j) => b.setAttribute("aria-current", i === j ? "page" : "false"));
  render();
  $("main").scrollTop = scrolls[i] || 0;
}
document.addEventListener("keydown", (event) => {
  if (event.isComposing || event.defaultPrevented || $("dialog[open]")) return;
  const search = $('input[type="search"]');
  if (search && (event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "f") {
    event.preventDefault();
    search.focus();
    search.select();
    return;
  }
  if (search && event.target === search && event.key === "Escape" && search.value) {
    event.preventDefault();
    search.value = query = "";
    ranking();
    return;
  }
  const tree = event.target.closest("button.tree");
  if (tree && ["ArrowLeft", "ArrowRight"].includes(event.key)) {
    event.preventDefault();
    if ((tree.getAttribute("aria-expanded") === "true") === (event.key === "ArrowLeft")) tree.click();
    return;
  }
  if (!["ArrowUp", "ArrowDown"].includes(event.key)) return;
  const target = event.target;
  const selector = target.closest("nav") ? "nav button" : tree ? "button.tree" : "button.row";
  const buttons = Array.from(document.querySelectorAll(selector));
  const index = buttons.indexOf(target);
  if (!buttons.length || (index < 0 && target !== search)) return;
  event.preventDefault();
  const next = index + (event.key === "ArrowDown" ? 1 : -1);
  const button = buttons[Math.max(0, Math.min(next, buttons.length - 1))];
  button.focus();
  if (selector === "nav button") button.click();
});
document.onchange = (e) => {
  if (e.target.type === "checkbox") {
    const i = +e.target.value;
    if (e.target.checked) picked.add(i);
    else picked.delete(i);
    selection();
  }
};
document.onclick = (e) => {
  const el = e.target.closest("button");
  if (!el) return;
  const [, a, n] = el.dataset.do.match(/^([a-z]+)([0-9]*)$/),
    i = +n;
  switch (a) {
    case "theme":
      root.dataset.theme = root.dataset.theme === "dark" ? "light" : "dark";
      tools();
      $("[data-do=theme]").focus();
      break;
    case "motion":
      root.classList.toggle("reduce");
      tools();
      $("[data-do=motion]").focus();
      break;
    case "page":
      go(i);
      break;
    case "loading":
      loading = !loading;
      tools();
      render();
      $("[data-do=loading]").focus();
      break;
    case "pause":
      paused = !paused;
      if (paused) frozenRange = range;
      render();
      break;
    case "range":
      if (range !== i) {
        range = i;
        render();
      }
      break;
    case "refresh":
      refreshState = (refreshState + 1) % 3;
      historyStatus();
      $("[data-do=refresh]").focus({ preventScroll: true });
      break;
    case "period":
      period = i;
      refreshState = 0;
      render();
      break;
    case "metric":
      metric = i;
      render();
      break;
    case "sort":
      ascending = sort === i ? !ascending : i === 0;
      sort = i;
      ranking();
      $(`[data-do=sort${i}]`).focus({ preventScroll: true });
      break;
    case "app":
      appDetail(i);
      break;
    case "stat":
      statDetail(i);
      break;
    case "close":
      $("dialog").close();
      break;
    case "tree":
      if (open.has(i)) open.delete(i);
      else open.add(i);
      el.setAttribute("aria-expanded", open.has(i));
      $(`#children${i}`).hidden = !open.has(i);
      break;
    case "scope":
      scope = i;
      render();
      break;
    case "reveal":
      scope = 0;
      open.add(i);
      render();
      $(`[data-do=tree${i}]`).focus();
      break;
    case "review":
      modal(
        "核对候选项",
        `<p class="dim">此预览只展示可重建的候选内容，不执行任何清理。</p>${[...picked].map((i) => detail(sources[i][0] + " · " + sources[i][4], gib(sources[i][3]))).join("")}${btn("close", "返回修改", "primary")}`,
      );
      break;
    case "about":
      modal(
        "关于交互预览",
        "<p>本地设计稿使用固定示例数据，不会读取进程、扫描磁盘或删除文件。各页面分别演示布局和操作，未接入实时采集。</p><p>可切换时间范围、在图上用方向键选点、按回车固定、按 Esc 取消。点击应用查看详情，在空间地图中展开来源和核对候选项。</p><p>外观和动效开关只影响本次预览。系统开启减少动态效果时优先遵循系统设置。</p>",
      );
      break;
  }
};
tools();
go(0);
