import { TrimApp } from "./trim-app-0.7.0.js";

const sdk = new TrimApp({appName: "PaneDeskLocal"});
const authKey = "panedesk.local.grantState";
let pickerAvailable = false;
const base = "/app/PaneDeskLocal";
const $ = selector => document.querySelector(selector);
const el = (tag, cls, text) => {
  const item = document.createElement(tag);
  if (cls) item.className = cls;
  if (text !== undefined) item.textContent = text;
  return item;
};
const display = name => name === ".panedesk-removed" ? "已移除的项目" : name;
const slots = Array.from({length: 4}, () => ({root: null, parts: [], rows: [], pick: null, marked: new Set(), sort: "name", revision: 0}));
let clipboard;
let roots = [], count = 2, active = 0, busy = false, pending;
const locationOf = p => ({root: p.root, parts: [...p.parts]});
const fullPath = p => p.parts.length ? [p.root.replace(/\/$/, ""), ...p.parts].join("/") : p.root || "";
const selected = p => p.rows.find(row => row.name === p.pick);
const emptyText = () => pickerAvailable ? "选择一个上级目录，即可浏览其中的子文件夹。" : "请在飞牛应用设置中授权目录后重启应用。应用内授权需要 fnOS 1.2.0401 或更高版本。";

function notice(text, error = false) {
  $("#notice").textContent = text;
  $("#notice").classList.toggle("error", error);
}
async function request(url, options) {
  const response = await fetch(base + url, {cache:"no-store", ...options});
  if (!response.headers.get("content-type")?.includes("application/json")) throw Error("飞牛登录已失效或服务不可用，请从桌面重新打开");
  const data = await response.json();
  if (!response.ok) throw Object.assign(Error(data.error || "操作失败"), {status:response.status, code:data.code, replaceable:data.replaceable, revision:data.revision});
  return data;
}
const action = data => request("/action", {method:"POST", headers:{"Content-Type":"application/json", "X-PaneDesk":"local"}, body:JSON.stringify(data)});

function remember() {
  try { sessionStorage.setItem("panedesk.local.layout", JSON.stringify({count, active, ratios, slots:slots.map(p => ({path:p.root, parts:p.parts, sort:p.sort}))})); } catch {}
}
function controls() {
  const p = slots[active], entry = selected(p);
  document.querySelectorAll(".pane").forEach((node, i) => node.classList.toggle("active", i === active));
  document.querySelectorAll("#roots button").forEach(node => {
    node.setAttribute("aria-current", String(node.title === p.root));
  });
  document.querySelectorAll(".tools button").forEach(button => {
    const op = button.dataset.op;
    const single = p.marked.size === 1 && entry && entry.kind !== "other" && entry.name !== ".panedesk-removed";
    button.disabled = busy || !p.root;
    if (op === "mkdir") return;
    if (["compress","copy","move"].includes(op)) {
      button.disabled ||= !p.marked.size || p.rows.some(r => p.marked.has(r.name) && (r.kind === "other" || r.name === ".panedesk-removed"));
      return;
    }
    button.disabled ||= !single || (op === "download" && entry.kind !== "file") ||
      (op === "remove" && p.parts.includes(".panedesk-removed"));
  });
}
function activate(i) {
  active = i;
  controls();
  remember();
}
function navigate(i, root, parts, rows) {
  Object.assign(slots[i], {root, parts, pick:null, marked:new Set(), rows:[]});
  activate(i);
  load(i,rows);
}
function pick(i, row, event) {
  const p = slots[i];
  if (event?.shiftKey && row && p.pick) {
    const a = p.rows.findIndex(r => r.name === p.pick), b = p.rows.indexOf(row);
    p.marked = new Set(p.rows.slice(Math.min(a,b), Math.max(a,b)+1).map(r => r.name));
  } else if (row && (event?.metaKey || event?.ctrlKey)) {
    if (p.marked.has(row.name)) p.marked.delete(row.name); else p.marked.add(row.name);
  } else {
    p.marked = new Set(row ? [row.name] : []);
  }
  p.pick = p.marked.has(row?.name) ? row.name : p.marked.values().next().value ?? null;
  p.list.querySelectorAll(".row").forEach(button => {
    button.classList.toggle("selected", p.marked.has(button.dataset.name));
    button.setAttribute("aria-pressed", String(p.marked.has(button.dataset.name)));
  });
  activate(i);
}
function download(p, name) {
  const link = el("a");
  link.href = base + "/download?" + new URLSearchParams({loc:JSON.stringify(locationOf(p)), name});
  link.download = name;
  link.click();
}
function openRow(i, row) {
  if (row.kind === "dir") navigate(i, slots[i].root, [...slots[i].parts, row.name]);
  if (row.kind === "file") download(slots[i], row.name);
}
function size(bytes) {
  if (bytes < 1024) return bytes + " B";
  const power = Math.min(Math.floor(Math.log(bytes)/Math.log(1024)), 4);
  return (bytes / 1024 ** power).toFixed(1) + " " + ["B","KB","MB","GB","TB"][power];
}
const collator = new Intl.Collator("zh-CN", {numeric:true});
const sortLabels = {name:"名称", size:"大小", modified:"修改时间", type:"类型"};
function fileType(row) {
  if (row.kind === "dir") return "文件夹";
  if (row.kind === "other") return "特殊项目";
  const dot = row.name.lastIndexOf(".");
  return dot > 0 && dot < row.name.length-1 ? row.name.slice(dot+1).toUpperCase() + " 文件" : "文件";
}
function sortRows(rows, order) {
  const descending = order.startsWith("-"), field = order.replace(/^-/, "");
  rows.sort((a,b) => {
    if ((a.kind === "dir") !== (b.kind === "dir")) return a.kind === "dir" ? -1 : 1;
    const byName = collator.compare(a.name,b.name);
    let value = byName;
    if (field === "type") value = collator.compare(fileType(a),fileType(b));
    if (field === "size") value = a.kind === "dir" ? 0 : a.size - b.size;
    if (field === "modified") value = a.modified - b.modified;
    return (descending ? -value : value) || byName;
  });
}
function grantedLocation(path) {
  const matches = roots.filter(r => r.path === path || path.startsWith(r.path.replace(/\/$/, "") + "/"));
  const root = matches.sort((a,b) => b.path.length - a.path.length)[0];
  return root && {root:root.path, parts:path.slice(root.path.length).split("/").filter(Boolean)};
}
async function load(i, existingRows) {
  const p = slots[i], revision = ++p.revision, root = roots.find(r => r.path === p.root);
  p.edit.disabled = !root;
  p.crumb.replaceChildren();
  if (root) {
    const segments = ["/", ...fullPath(p).split("/").filter(Boolean)];
    let path = "/";
    for (const [index,name] of segments.entries()) {
      if (index) {
        path = (index === 1 ? "" : path) + "/" + name;
        const separator = el("span","path-separator","›");
        separator.setAttribute("aria-hidden","true");
        p.crumb.append(separator);
      }
      const target = grantedLocation(path);
      const part = el(target ? "button" : "span","",display(name));
      part.title = path;
      if (target) part.onclick = () => navigate(i,target.root,target.parts);
      p.crumb.append(part);
    }
  } else p.crumb.textContent = "授权目录";
  p.crumb.scrollLeft = p.crumb.scrollWidth;
  p.crumb.title = fullPath(p);
  p.up.disabled = !p.parts.length;
  p.total.textContent = "";
  p.list.replaceChildren(el("p","empty",root ? "正在读取…" : emptyText()));
  if (!root) {
    if (i === 0 && pickerAvailable) {
      const add = el("button", "", "添加授权目录");
      add.onclick = () => $("#grant").click();
      p.list.firstChild.append(add);
    } else if (i > 0) {
      p.list.replaceChildren(el("p","empty","尚未选择目录"));
    }
    return;
  }
  try {
    const rows = existingRows ?? await action({op:"list", from:locationOf(p)});
    if (revision !== p.revision) return;
    sortRows(rows, p.sort);
    p.rows = rows;
    p.marked = new Set(rows.filter(r => p.marked.has(r.name)).map(r => r.name));
    if (!p.marked.has(p.pick)) p.pick = p.marked.values().next().value ?? null;
    const result = document.createDocumentFragment();
    for (const row of rows) {
      const node = el("button","row " + row.kind);
      node.dataset.name = row.name;
      node.classList.toggle("selected", p.marked.has(row.name));
      node.setAttribute("aria-pressed", String(p.marked.has(row.name)));
      node.title = row.name;
      if (row.kind !== "other" && row.name !== ".panedesk-removed") {
        node.onpointerdown = e => {
          if (busy || e.button !== 0 || !e.isPrimary || e.pointerType === "touch") return;
          dragged = {id:e.pointerId, x:e.clientX, y:e.clientY, from:locationOf(p), node, row, i, moving:false};
          node.setPointerCapture(e.pointerId);
        };
      }
      node.append(el("span","glyph"), el("span","name",display(row.name)), el("span","size",p.sort.endsWith("modified") ? new Date(row.modified*1000).toLocaleString() : p.sort.endsWith("type") ? fileType(row) : row.kind === "file" ? size(row.size) : row.kind === "other" ? "特殊项目" : ""));
      node.onclick = e => pick(i, row, e);
      node.ondblclick = () => openRow(i,row);
      node.onkeydown = e => { if (e.key === "Enter") { e.preventDefault(); pick(i,row); openRow(i,row); } };
      result.append(node);
    }
    p.list.replaceChildren(rows.length ? result : el("p","empty","空文件夹"));
    p.total.textContent = rows.length + " 项";
  } catch (error) {
    if (revision !== p.revision) return;
    p.rows = []; p.pick = null; p.marked.clear();
    p.list.replaceChildren(el("p","empty error",error.message));
  }
  controls();
}
const menu = $("#context-menu");
let dragged = null, highlighted = null;
function highlight(node) {
  if (node === highlighted) return;
  highlighted?.classList.remove("drop-target");
  highlighted = node;
  highlighted?.classList.add("drop-target");
}
function clearDrag() {
  const current = dragged;
  dragged = null;
  if (current?.node.hasPointerCapture(current.id)) current.node.releasePointerCapture(current.id);
  cancelAnimationFrame(scrollFrame);
  document.body.classList.remove("moving-item", "copying-item");
  highlight(null);
}
function canTransfer(p) {
  return p.marked.size > 0 && !p.rows.some(r => p.marked.has(r.name) && (r.kind === "other" || r.name === ".panedesk-removed"));
}
function dropTarget(e) {
  const hit = document.elementFromPoint(e.clientX,e.clientY);
  const pane = hit?.closest(".pane");
  if (!dragged || !pane || busy) return null;
  const to = locationOf(slots[Number(pane.dataset.slot)]);
  if (!to.root) return null;
  const folder = hit.closest(".row.dir");
  if (folder) to.parts.push(folder.dataset.name);
  const destination = fullPath(to), source = fullPath(dragged.from);
  if (destination === source || dragged.names.some(name => {
    const path = source + "/" + name;
    return destination === path || destination.startsWith(path + "/");
  })) return null;
  return {to, node:folder || pane};
}
let scrollFrame = 0, suppressDragClick = false;
function trackDrop(e) {
  highlight(dropTarget(e)?.node);
  const list = document.elementFromPoint(e.clientX,e.clientY)?.closest(".files");
  if (!list) return;
  const rect = list.getBoundingClientRect();
  const step = e.clientY < rect.top+24 ? -10 : e.clientY > rect.bottom-24 ? 10 : 0;
  const before = list.scrollTop;
  list.scrollTop += step;
  if (before !== list.scrollTop) scrollFrame = requestAnimationFrame(() => trackDrop(e));
}
document.addEventListener("pointerdown", () => { suppressDragClick = false; }, true);
document.addEventListener("pointermove", e => {
  if (e.pointerId !== dragged?.id) return;
  if (!dragged.moving) {
    if (Math.hypot(e.clientX-dragged.x, e.clientY-dragged.y) < 5) return;
    const p = slots[dragged.i];
    if (!p.marked.has(dragged.row.name)) pick(dragged.i,dragged.row);
    if (!canTransfer(p)) return clearDrag();
    dragged.names = [...p.marked];
    dragged.moving = true;
    document.body.classList.add("moving-item");
  }
  document.body.classList.toggle("copying-item", e.altKey || e.ctrlKey);
  cancelAnimationFrame(scrollFrame);
  trackDrop(e);
});
document.addEventListener("pointerup", e => {
  if (e.pointerId !== dragged?.id) return;
  const target = dragged.moving && dropTarget(e);
  const {names, from, moving} = dragged;
  suppressDragClick = moving;
  clearDrag();
  if (target) perform({op:e.altKey || e.ctrlKey ? "copy" : "move", names, from, to:target.to});
});
document.addEventListener("click", e => {
  if (suppressDragClick && e.detail) { e.preventDefault(); e.stopImmediatePropagation(); suppressDragClick = false; }
}, true);
for (const event of ["pointercancel","lostpointercapture"]) {
  document.addEventListener(event, e => { if (e.pointerId === dragged?.id) clearDrag(); });
}
document.addEventListener("keydown", e => { if (e.key === "Escape" && dragged) clearDrag(); });
window.addEventListener("blur", clearDrag);

function closeMenu() { menu.hidden = true; }
function showMenu(e, i) {
  e.preventDefault();
  e.stopPropagation();
  const p = slots[i], node = e.target.closest(".row");
  const row = node && p.rows.find(entry => entry.name === node.dataset.name);
  if (!row || !p.marked.has(row.name)) pick(i, row); else activate(i);
  menu.replaceChildren();
  function add(label, run) {
    const button = el("button", "", label);
    button.type = "button";
    button.setAttribute("role","menuitem");
    button.onclick = () => { closeMenu(); run(); };
    menu.append(button);
  }
  if (p.marked.size === 1 && row?.kind === "dir") add("打开文件夹", () => openRow(i,row));
  for (const tool of document.querySelectorAll(".tools button")) {
    if (!tool.disabled) add(tool.textContent, () => start(tool.dataset.op));
  }
  if (canTransfer(p)) {
    add("拷贝", () => stageClipboard("copy"));
    add("剪切", () => stageClipboard("move"));
    if (p.marked.size === 1 && row) add("显示简介", () => notice([fullPath(p) + "/" + row.name, fileType(row),
      row.kind === "file" ? size(row.size) : "", "修改于 " + new Date(row.modified*1000).toLocaleString()].filter(Boolean).join(" · ")));
  }
  if (clipboard && p.root && !busy) add("粘贴到当前窗格", () => paste(i));
  add("刷新", () => load(i));
  menu.hidden = false;
  const rect = e.target.getBoundingClientRect();
  const x = e.clientX || rect.left, y = e.clientY || rect.bottom;
  menu.style.left = Math.max(0, Math.min(x, innerWidth - menu.offsetWidth)) + "px";
  menu.style.top = Math.max(0, Math.min(y, innerHeight - menu.offsetHeight)) + "px";
  menu.firstElementChild.focus({preventScroll:true});
}
document.addEventListener("pointerdown", e => { if (!menu.contains(e.target)) closeMenu(); }, true);
document.addEventListener("focusin", e => { if (!menu.contains(e.target)) closeMenu(); });
menu.onkeydown = e => {
  if (e.key === "Escape") { closeMenu(); slots[active].list.focus(); }
  if (e.key === "ArrowDown" || e.key === "ArrowUp") {
    e.preventDefault();
    const next = e.key === "ArrowDown" ? e.target.nextElementSibling || menu.firstElementChild
                                      : e.target.previousElementSibling || menu.lastElementChild;
    next.focus();
  }
};
window.addEventListener("blur", closeMenu);
window.addEventListener("resize", closeMenu);
const ratios = {vertical:50, horizontal:50};
function setRatio(axis, value, handle) {
  const pct = Math.max(15, Math.min(85, Number.isFinite(value) ? value : 50));
  ratios[axis] = pct;
  const grid = $("#panes"), vertical = axis === "vertical";
  grid.style.setProperty(vertical ? "--left" : "--top", pct + "fr");
  grid.style.setProperty(vertical ? "--right" : "--bottom", (100-pct) + "fr");
  handle.setAttribute("aria-valuenow", Math.round(pct));
}
function splitter(axis) {
  const bar = el("div","splitter " + axis), vertical = axis === "vertical";
  bar.tabIndex = 0;
  bar.setAttribute("role","separator");
  bar.setAttribute("aria-orientation", axis);
  bar.setAttribute("aria-label", vertical ? "调整左右窗格宽度" : "调整上下窗格高度");
  bar.setAttribute("aria-valuemin",15); bar.setAttribute("aria-valuemax",85);
  bar.title = "拖动调整大小，双击平分";
  setRatio(axis, ratios[axis], bar);
  bar.onpointerdown = e => {
    if (e.button !== 0) return;
    bar.setPointerCapture(e.pointerId); bar.classList.add("dragging");
  };
  bar.onpointermove = e => {
    if (!bar.hasPointerCapture(e.pointerId)) return;
    const rect = $("#panes").getBoundingClientRect();
    const offset = vertical ? e.clientX - rect.left : e.clientY - rect.top;
    setRatio(axis, 100 * (offset - 3.5) / ((vertical ? rect.width : rect.height) - 7), bar);
  };
  bar.onlostpointercapture = () => { bar.classList.remove("dragging"); remember(); };
  bar.ondblclick = () => { setRatio(axis,50,bar); remember(); };
  bar.onkeydown = e => {
    const delta = vertical ? {ArrowLeft:-5,ArrowRight:5} : {ArrowUp:-5,ArrowDown:5};
    if (!(e.key in delta) && e.key !== "Home") return;
    e.preventDefault();
    setRatio(axis,e.key === "Home" ? 50 : ratios[axis]+delta[e.key],bar); remember();
  };
  return bar;
}
const compact = matchMedia("(max-width: 700px)");
const sidebarKey = "panedesk.local.sidebar";
let sidebarPreference = null;
try { sidebarPreference = localStorage.getItem(sidebarKey); } catch {}
function setSidebar(open) {
  $("#sidebar").hidden = !open;
  $("#sidebar-toggle").setAttribute("aria-expanded",String(open));
}
function restoreSidebar() {
  setSidebar(sidebarPreference === null ? roots.length > 1 && !compact.matches : sidebarPreference === "open");
}
compact.addEventListener("change",restoreSidebar);
$("#sidebar-toggle").onclick = () => {
  const open = $("#sidebar").hidden;
  sidebarPreference = open ? "open" : "closed";
  try { localStorage.setItem(sidebarKey,sidebarPreference); } catch {}
  setSidebar(open);
};
let openPathEditor = null;
document.addEventListener("pointerdown", event => {
  if (openPathEditor && event.target !== openPathEditor.field) openPathEditor.close();
}, true);
window.addEventListener("blur", () => openPathEditor?.close());

function configurePathEditor(i) {
  const p = slots[i], field = el("input","path-input"), edit = el("button","","✎");
  p.edit = edit;
  field.hidden = true;
  field.spellcheck = false;
  field.setAttribute("aria-label","目录路径");
  edit.title = "编辑完整路径";
  edit.setAttribute("aria-label","编辑路径");
  let attempt = 0;
  function closeEditor() {
    if (openPathEditor?.field !== field) return;
    openPathEditor = null;
    attempt++;
    field.hidden = true;
    p.crumb.hidden = edit.hidden = false;
    p.crumb.scrollLeft = p.crumb.scrollWidth;
  }
  edit.onclick = () => {
    openPathEditor?.close();
    openPathEditor = {field, close:closeEditor};
    field.value = fullPath(p);
    p.crumb.hidden = edit.hidden = true;
    field.hidden = false;
    field.focus();
    field.select();
  };
  p.crumb.ondblclick = e => {
    if (e.target === p.crumb && !edit.disabled) edit.click();
  };
  field.onblur = closeEditor;
  field.oncontextmenu = event => event.stopPropagation();
  field.oninput = () => { attempt++; };
  field.onkeydown = async e => {
    if (e.isComposing) return;
    if (e.key === "Escape") { p.list.focus(); return; }
    if (e.key !== "Enter") return;
    e.preventDefault();
    const ticket = ++attempt;
    const path = field.value;
    if (!path.startsWith("/")) return notice("请输入以 / 开头的飞牛目录路径。",true);
    const parts = [];
    for (const part of path.split("/")) {
      if (part === "..") parts.pop();
      else if (part && part !== ".") parts.push(part);
    }
    const target = grantedLocation("/" + parts.join("/"));
    if (!target) return notice("这个目录尚未授权，请选择已授权目录或点击「＋ 授权」。",true);
    try {
      const rows = await action({op:"list",from:target});
      if (attempt !== ticket || !field.isConnected) return;
      p.list.focus();
      notice("");
      navigate(i,target.root,target.parts,rows);
    } catch (error) {
      if (attempt === ticket && field.isConnected) notice(error.message,true);
    }
  };
  return [field,edit];
}
function layout(n) {
  openPathEditor?.close();
  closeMenu(); clearDrag();
  count = n;
  active = Math.min(active,n-1);
  $("#two").setAttribute("aria-pressed",String(n===2));
  $("#four").setAttribute("aria-pressed",String(n===4));
  $("#panes").classList.toggle("four",n===4);
  $("#panes").replaceChildren();
  slots.forEach((p,i) => {
    p.revision++;
    if (i>=n) return;
    const section = el("section","pane"), head = el("div","panehead");
    section.style.gridColumn = i % 2 === 0 ? "1" : "3";
    section.style.gridRow = i < 2 ? "1" : "3";
    section.setAttribute("aria-label","窗格 " + (i+1));
    section.onpointerdown = () => activate(i);
    section.onfocusin = () => activate(i);
    p.up = el("button","","↑"); p.up.title = "上一级"; p.up.setAttribute("aria-label","上一级");
    p.up.onclick = () => navigate(i,p.root,p.parts.slice(0,-1));
    const refresh = el("button","","↻"); refresh.title = "刷新"; refresh.setAttribute("aria-label","刷新");
    refresh.onclick = () => load(i);
    p.crumb = el("span","crumb");
    const sort = el("select","pane-sort");
    sort.setAttribute("aria-label","排序方式");
    for (const [key,label] of Object.entries(sortLabels)) {
      sort.add(new Option(label+" ↑", key));
      sort.add(new Option(label+" ↓", "-"+key));
    }
    sort.value = p.sort;
    sort.onchange = () => { p.sort = sort.value; remember(); load(i); };
    head.append(el("strong","","窗格 " + (i+1)),p.up,p.crumb,...configurePathEditor(i),sort,refresh);
    p.list = el("div","files"); p.total = el("div","count");
    p.list.tabIndex = 0;
    p.list.onclick = e => { if (!e.target.closest("button")) { pick(i,null); p.list.focus(); } };
    section.oncontextmenu = e => showMenu(e,i);
    section.dataset.slot = String(i);
    section.append(head,p.list,p.total);
    $("#panes").append(section);
    load(i);
  });
  $("#panes").append(splitter("vertical"));
  if (n === 4) $("#panes").append(splitter("horizontal"));
  controls(); remember();
}
const titles = {mkdir:"新建文件夹",rename:"重命名",copy:"复制到其他窗格",move:"移动到其他窗格",remove:"移至已移除的项目"};
function start(op) {
  const p = slots[active];
  if (op === "compress") return perform({op, from:locationOf(p), names:[...p.marked]});
  if (op === "download") return download(p,p.pick);
  const transfer = op === "copy" || op === "move", text = op === "mkdir" || op === "rename";
  pending = {op, from:locationOf(p), name:p.pick, ...(transfer ? {names:[...p.marked]} : {})};
  $("#title").textContent = titles[op];
  $("#hint").textContent = op === "mkdir" ? fullPath(p) : op === "remove" ? "“" + p.pick + "” 将移到本授权目录的「已移除的项目」，可从那里移回。" : transfer && p.marked.size > 1 ? "已选 " + p.marked.size + " 项" : p.pick;
  $("#valueLabel").hidden = !text; $("#valueLabel input").required = text;
  $("#valueLabel input").value = op === "rename" ? p.pick : "";
  $("#targetLabel").hidden = !transfer;
  const options = $("#targetLabel select"); options.replaceChildren();
  if (transfer) slots.slice(0,count).forEach((dest,i) => {
    if (!dest.root || active === i || fullPath(dest) === fullPath(p)) return;
    options.add(new Option("窗格 " + (i+1) + " · " + fullPath(dest), String(i)));
  });
  if (transfer && !options.length) return notice("请先在另一个窗格打开目标目录。");
  $("dialog").showModal();
  if (text) {
    const input = $("#valueLabel input");
    input.focus();
    const dot = input.value.lastIndexOf(".");
    input.setSelectionRange(0, op === "rename" && selected(p)?.kind === "file" && dot > 0 ? dot : input.value.length);
  }
}
$("form").onsubmit = async e => {
  e.preventDefault();
  const args = {...pending}, op = args.op;
  if (op === "mkdir") args.name = $("#valueLabel input").value;
  if (op === "rename") args.new = $("#valueLabel input").value;
  if (op === "copy" || op === "move") args.to = locationOf(slots[Number($("#targetLabel select").value)]);
  $("dialog").close();
  await perform(args);
};
const copyKey = "panedesk.local.copy";
function rememberCopy(id) {
  try {
    if (id) sessionStorage.setItem(copyKey,id);
    else sessionStorage.removeItem(copyKey);
  } catch {}
}
async function watchCopy(id) {
  const panel = $("#copy-progress"), bar = panel.querySelector("progress");
  panel.hidden = false;
  bar.removeAttribute("value");
  $("#copy-file").textContent = "正在读取复制进度…";
  $("#copy-bytes").textContent = "";
  try {
    for (;;) {
      let task;
      try { task = await request("/copy-status?id=" + encodeURIComponent(id)); }
      catch (error) {
        if (error.status === 404 || error.status === 403) {
          rememberCopy(null);
          throw error;
        }
        notice("暂时无法读取进度，正在重连…");
        await new Promise(resolve => setTimeout(resolve,2000));
        continue;
      }
      if (task.state !== "running") {
        rememberCopy(null);
        if (task.state === "failed") throw Object.assign(Error(task.error), {code:task.code, replaceable:task.replaceable, revision:task.revision});
        return task;
      }
      notice("");
      $("#copy-file").textContent = "正在复制 · " + task.file;
      if (task.total !== null) {
        const percent = task.total ? Math.min(100,Math.floor(100 * task.done / task.total)) : 100;
        bar.max = Math.max(1,task.total);
        bar.value = task.total ? task.done : 1;
        $("#copy-bytes").textContent = size(task.done) + " / " + size(task.total) + " · " + percent + "%";
      }
      await new Promise(resolve => setTimeout(resolve,350));
    }
  } finally { panel.hidden = true; }
}
async function chooseCollision(name, replaceable, more) {
  const dialog = $("#collision"), check = dialog.querySelector("input");
  $("#collision-name").textContent = name;
  check.checked = false;
  check.parentElement.hidden = !more;
  dialog.querySelector('[value="replace"]').hidden = !replaceable;
  dialog.returnValue = "stop";
  const closed = new Promise(resolve => dialog.addEventListener("close", resolve, {once:true}));
  dialog.showModal();
  await closed;
  return {choice:dialog.returnValue, all:more && check.checked};
}
async function runOne(args, existingCopy) {
  if (args.op !== "copy") return action(args);
  const id = existingCopy || (await action({...args,background:true})).id;
  if (!id) throw Error("请重新打开应用以加载新版文件服务。");
  rememberCopy(id);
  return watchCopy(id);
}
async function perform(args, existingCopy = null) {
  if (busy) return;
  busy = true; controls(); notice("正在处理…");
  const transfer = ["move","copy"].includes(args.op) && !existingCopy;
  const names = transfer && args.names ? args.names : [args.name];
  let repeated, completed = 0, skipped = 0;
  const remaining = [];
  try {
    for (const [index,name] of names.entries()) {
      const item = {...args, name};
      if (transfer) delete item.names;
      for (;;) {
        try {
          await runOne(item, existingCopy);
          completed++;
          break;
        } catch (error) {
          if (!transfer || error.code !== "exists") throw error;
          let choice = repeated;
          if (!choice || (choice === "replace" && !error.replaceable)) {
            const answer = await chooseCollision(name,error.replaceable,index+1 < names.length);
            choice = answer.choice;
            if (answer.all) repeated = choice;
          }
          if (choice === "skip") { skipped++; remaining.push(name); break; }
          if (!["replace","keep"].includes(choice)) {
            notice("已停止 · 已完成 " + completed + " 项");
            return remaining.concat(names.slice(index));
          }
          item.conflict = choice;
          item.revision = error.revision;
        }
      }
    }
    notice("已完成 " + completed + " 项" + (skipped ? "，已跳过 " + skipped + " 项" : ""));
    return remaining;
  } catch(error) {
    notice((completed ? "已完成 " + completed + " 项。" : "") + error.message,true);
    return remaining.concat(names.slice(completed + skipped));
  } finally { await Promise.all(slots.slice(0,count).map((_,i) => load(i))); busy = false; controls(); }
}
function stageClipboard(op) {
  const p = slots[active];
  if (busy || !canTransfer(p)) return;
  clipboard = {op, from:locationOf(p), names:[...p.marked]};
  notice((op === "move" ? "待移动 · " : "已拷贝 · ") + p.marked.size + " 项");
}
async function paste(i, forceMove = false) {
  const entry = clipboard;
  if (!entry || busy || !slots[i].root) return;
  const op = forceMove ? "move" : entry.op, to = locationOf(slots[i]);
  if (op === "move" && fullPath(entry.from) === fullPath(to)) return notice("请选择其他目标目录");
  const remaining = await perform({...entry, op, to, duplicate:op === "copy"});
  if (remaining && op === "move" && clipboard === entry) clipboard = remaining.length ? {...entry,names:remaining} : null;
}
document.addEventListener("keydown", e => {
  if (!(e.metaKey || e.ctrlKey) || e.isComposing || $("dialog[open]") || e.target.closest("input,select,textarea,[contenteditable=true]")) return;
  const pane = e.target.closest(".pane");
  if (!pane || busy) return;
  const key = e.key.toLowerCase(), i = Number(pane.dataset.slot);
  if (key === "n" && e.shiftKey && slots[i].root) { e.preventDefault(); start("mkdir"); }
  if (["c","x"].includes(key) && !e.shiftKey && canTransfer(slots[i])) {
    e.preventDefault(); stageClipboard(key === "x" ? "move" : "copy");
  }
  if (key === "v" && clipboard) { e.preventDefault(); paste(i, e.altKey); }
});
$("#cancel").onclick = () => $("dialog").close();
$("#two").onclick = () => layout(2);
$("#four").onclick = () => layout(4);
document.querySelectorAll(".tools button").forEach(b => b.onclick = () => start(b.dataset.op));

async function readRoots() {
  const data = await request("/roots?v=0.3.5");
  if (!Array.isArray(data?.items) || typeof data.picker !== "boolean") {
    throw Error("文件服务版本与界面不一致，请在应用中心重新启动分栏文件夹。");
  }
  return data;
}

async function refreshRoots({initial = false, expected = []} = {}) {
  let data = await readRoots();
  for (const ms of [200, 500, 900]) {
    if (expected.every(path => data.items.some(r => r.path === path))) break;
    await new Promise(resolve => setTimeout(resolve, ms));
    data = await readRoots();
  }
  const previousCount = roots.length;
  roots = data.items;
  if (initial || previousCount !== roots.length) restoreSidebar();
  pickerAvailable = data.picker;
  $("#grant").disabled = !pickerAvailable;
  $("#grant").title = pickerAvailable ? "选择并授权本机文件夹" : "需要 fnOS 1.2.0401 或更高版本";
  let saved = {};
  if (initial) {
    try { saved = JSON.parse(sessionStorage.getItem("panedesk.local.layout")) || {}; } catch {}
    active = Number.isInteger(saved.active) && saved.active >= 0 ? saved.active : 0;
    count = saved.count === 4 ? 4 : 2;
    for (const axis of Object.keys(ratios)) ratios[axis] = saved.ratios?.[axis] ?? 50;
  }
  slots.forEach((p,i) => {
    const last = initial ? saved.slots?.[i] : {path:p.root, parts:p.parts};
    const match = roots.find(r => r.path === last?.path);
    if (initial && Object.hasOwn(sortLabels, String(last?.sort).replace(/^-/, ""))) p.sort = last.sort;
    if (!match) Object.assign(p, {pick:null, marked:new Set(), rows:[]});
    p.root = match?.path ?? (roots.length ? roots[i % roots.length].path : null);
    p.parts = match && Array.isArray(last.parts) ? last.parts : [];
  });
  $("#roots").replaceChildren(...roots.map(root => {
    const button = el("button","root-link");
    button.append(el("span","root-name",root.name || "/"),
      el("small","root-parent",root.path.slice(0,root.path.lastIndexOf("/")) || "/"));
    button.title = root.path;
    button.onclick = () => {
      navigate(active,root.path,[]);
      if (compact.matches) setSidebar(false);
      slots[active].list.focus({preventScroll:true});
    };
    return button;
  }));
  layout(count);
  return expected.every(path => roots.some(r => r.path === path));
}

function grantResult(available) {
  setSidebar(true);
  notice(available ? "已更新授权目录" : "授权已完成，部分目录暂未就绪或不属于本机存储，可稍后刷新目录列表。");
}

$("#grant").onclick = async () => {
  $("#grant").disabled = true;
  try {
    await sdk.ready();
    const options = {sidebarGroup:["myFiles","team","otherShare","external","favorites"]};
    if (sdk.isStandaloneWeb) {
      const state = Array.from(crypto.getRandomValues(new Uint32Array(4)), n => n.toString(16).padStart(8,"0")).join("");
      sessionStorage.setItem(authKey,state);
      remember();
      await sdk.openAppAuth("pickSharedFile", {...options, appName:"PaneDeskLocal", redirectUri:base, state}, {target:"_self"});
      return;
    }
    const result = await sdk.pickSharedFile({...options, title:"添加授权目录", okText:"确认授权"});
    if (result?.code && !/cancel|取消/i.test(result.msg || "")) throw Error(result.msg || "目录授权失败");
    if (result?.code === 0 && result.data?.length) {
      grantResult(await refreshRoots({expected:result.data}));
    }
  } catch(error) {
    if (!/cancel|取消/i.test(error.message)) notice(error.message || "无法打开飞牛目录选择器",true);
  } finally {
    $("#grant").disabled = !pickerAvailable;
  }
};
$("#sync-roots").onclick = async () => {
  try { await refreshRoots(); notice("授权目录已刷新"); }
  catch(error) { notice(error.message,true); }
};

(async () => {
  controls();
  try {
    const result = sdk.parseAppAuthCallback(location.href);
    if (result.method === "pickSharedFile") {
      const state = sessionStorage.getItem(authKey);
      sessionStorage.removeItem(authKey);
      history.replaceState(null, "", base);
      const valid = state && result.state === state && result.appName === "PaneDeskLocal";
      const ok = valid && result.status === "success";
      const available = await refreshRoots({initial:true, expected:ok ? result.path || [] : []});
      if (!valid) notice("授权回调无效，已重新读取系统授权列表",true);
      else if (ok) grantResult(available);
      else notice(result.error || "已取消授权");
    } else {
      await refreshRoots({initial:true});
    }
    let existingCopy;
    try { existingCopy = sessionStorage.getItem(copyKey); } catch {}
    if (existingCopy) await perform({op:"copy"}, existingCopy);
  } catch(error) { notice(error.message,true); }
})();
