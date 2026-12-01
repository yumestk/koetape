import { invoke } from "@tauri-apps/api/core";

type Entry = {
  id: string;
  name: string;
  date: number;
  duration: number;
  system: boolean;
  microphone: boolean;
  alignment: "host" | "unaligned" | "single" | "unavailable";
  issues: string[];
};

type Player = {
  id?: string;
  position: number;
  duration: number;
  phase: "stopped" | "playing" | "paused";
  issue?: string;
  entry?: Entry;
};

function byId<T extends HTMLElement>(id: string) { return document.getElementById(id) as T; }

const recordingPage = byId("recording-page");
const libraryPage = byId("library-page");
const recordingTab = byId<HTMLButtonElement>("recording-tab");
const libraryTab = byId<HTMLButtonElement>("library-tab");
const refreshButton = byId<HTMLButtonElement>("library-refresh");
const list = byId("library-list");
const panel = byId("library-player");
const play = byId<HTMLButtonElement>("player-play");
const stop = byId<HTMLButtonElement>("player-stop");
const seek = byId<HTMLInputElement>("player-seek");
const system = byId<HTMLInputElement>("system-volume");
const microphone = byId<HTMLInputElement>("microphone-volume");
const rename = byId<HTMLButtonElement>("library-rename");
const trash = byId<HTMLButtonElement>("library-trash");
const renameDialog = byId<HTMLDialogElement>("rename-dialog");
const trashDialog = byId<HTMLDialogElement>("trash-dialog");
const name = byId<HTMLInputElement>("library-name");
const dateFormatter = new Intl.DateTimeFormat("zh-CN", { dateStyle: "medium", timeStyle: "short" });

let entries: Entry[] = [];
let player: Player = { position: 0, duration: 0, phase: "stopped" };
let busy = false;
let version = 0;
let dragging = false;
let dialogEntry: Entry | undefined;
let loaded = false;

function text(id: string, value: string) {
  const element = byId(id);
  if (element.textContent !== value) element.textContent = value;
}

function clock(seconds: number) {
  const total = Math.max(0, Math.floor(seconds));
  const hours = Math.floor(total / 3600);
  const parts = [Math.floor(total / 60) % 60, total % 60].map(n => String(n).padStart(2, "0"));
  return hours ? [hours, ...parts].join(":") : parts.join(":");
}

function time(value: number) {
  const label = `${clock(value)} / ${clock(player.duration)}`;
  text("player-time", label);
  seek.setAttribute("aria-valuetext", label);
}

function selection() { return entries.find(entry => entry.id === player.id); }

function renderPlayer() {
  const listed = selection();
  const entry = listed && player.entry ? { ...player.entry, name: listed.name } : listed;
  panel.hidden = !entry;
  refreshButton.disabled = busy;
  recordingTab.disabled = busy;
  if (!entry) return;

  text("selected-name", entry.name);
  const labels = {
    host: "双轨播放 · 已按宿主时间戳对齐起点",
    unaligned: "双轨播放 · 缺少可靠对齐信息，按各自文件零点播放",
    single: "单轨播放 · 仅一条音轨可用",
    unavailable: "没有可播放的音轨",
  };
  text("alignment", labels[entry.alignment]);
  const issues = byId("session-issues");
  if (issues.dataset.current !== entry.issues.join("\n")) {
    issues.dataset.current = entry.issues.join("\n");
    issues.replaceChildren(...entry.issues.map(issue => {
      const li = document.createElement("li");
      li.textContent = issue;
      return li;
    }));
  }

  const playing = player.phase === "playing";
  play.textContent = playing ? "暂停" : player.phase === "paused" ? "继续" : "播放";
  text("player-phase", player.issue ?? (playing ? "正在播放" : player.phase === "paused" ? "已暂停" : "已停止"));
  const available = entry.system || entry.microphone;
  play.disabled = busy || !available;
  stop.disabled = busy || (!playing && player.position === 0);
  seek.disabled = busy || !available;
  system.disabled = busy || !entry.system;
  microphone.disabled = busy || !entry.microphone;
  rename.disabled = busy;
  trash.disabled = busy || playing;
  seek.max = String(player.duration);
  if (!dragging) seek.value = String(player.position);
  time(dragging ? Number(seek.value) : player.position);
}

function renderList() {
  list.replaceChildren(...entries.map(entry => {
    const item = document.createElement("li");
    const button = document.createElement("button");
    button.type = "button";
    button.className = "recording-row";
    button.setAttribute("aria-pressed", String(entry.id === player.id));
    const title = document.createElement("strong");
    const detail = document.createElement("small");
    title.textContent = entry.name;
    detail.textContent = `${dateFormatter.format(entry.date * 1000)} · ${clock(entry.duration)} · ${entry.issues.length ? "需检查" : "正常"}`;
    button.append(title, detail);
    button.addEventListener("click", () => void perform(async () => {
      player = await action("select", { id: entry.id });
      for (const row of list.querySelectorAll("button")) row.setAttribute("aria-pressed", String(row === button));
    }));
    item.append(button);
    return item;
  }));
}

async function action(command: string, args: Record<string, unknown> = {}) {
  return invoke<Player>("library_action", { request: { action: command, ...args } });
}

async function perform(operation: () => Promise<void>) {
  if (busy) return;
  busy = true;
  ++version;
  text("library-error", "");
  renderPlayer();
  try {
    await operation();
  } catch (error) {
    text("library-error", String(error));
    try { player = await action("status"); } catch { /* Preserve the operation error. */ }
  } finally {
    busy = false;
    dragging = false;
    renderPlayer();
  }
}

async function refresh() {
  text("library-message", "正在读取录音…");
  try {
    const fresh = await invoke<Entry[]>("library_list");
    if (player.id && !fresh.some(entry => entry.id === player.id)) player = await action("unload");
    entries = fresh;
    loaded = true;
    renderList();
  } finally {
    text("library-message", loaded && !entries.length ? "还没有录音" : "");
  }
}

function showLibrary(visible: boolean) {
  libraryPage.hidden = !visible;
  recordingPage.hidden = visible;
  libraryTab.setAttribute("aria-pressed", String(visible));
  recordingTab.setAttribute("aria-pressed", String(!visible));
}

recordingTab.addEventListener("click", () => void perform(async () => {
  player = await action("unload");
  showLibrary(false);
}));
libraryTab.addEventListener("click", () => {
  if (busy || !libraryPage.hidden) return;
  showLibrary(true);
  void perform(refresh);
});
refreshButton.addEventListener("click", () => void perform(refresh));
play.addEventListener("click", () => void perform(async () => {
  player = await action(player.phase === "playing" ? "pause" : "play");
}));
stop.addEventListener("click", () => void perform(async () => { player = await action("stop"); }));
seek.addEventListener("input", () => {
  dragging = true;
  time(Number(seek.value));
});
seek.addEventListener("change", () => {
  const position = Number(seek.value);
  void perform(async () => { player = await action("seek", { position }); });
});
seek.addEventListener("blur", () => { if (!busy) { dragging = false; renderPlayer(); } });
for (const gain of [system, microphone]) {
  gain.addEventListener("input", () => gain.setAttribute("aria-valuetext", gain.value + "%"));
  gain.addEventListener("change", () => void perform(async () => {
    player = await action("volume", { system: Number(system.value) / 100, microphone: Number(microphone.value) / 100 });
  }));
}

rename.addEventListener("click", () => {
  dialogEntry = selection();
  if (!dialogEntry) return;
  name.value = dialogEntry.name;
  renameDialog.returnValue = "";
  renameDialog.showModal();
});
trash.addEventListener("click", () => {
  dialogEntry = selection();
  if (!dialogEntry) return;
  text("trash-description", `将「${dialogEntry.name}」及其会话文件移到系统废纸篓？`);
  trashDialog.returnValue = "";
  trashDialog.showModal();
});
for (const [dialog, command] of [[renameDialog, "rename"], [trashDialog, "trash"]] as const) {
  dialog.addEventListener("close", () => {
    const choice = dialog.returnValue;
    dialog.returnValue = "";
    const id = dialogEntry?.id;
    dialogEntry = undefined;
    if (choice !== command || !id) return;
    void perform(async () => {
      player = await action(command, { id, ...(command === "rename" ? { name: name.value } : {}) });
      await refresh();
    });
  });
}

async function poll() {
  if (!busy && !libraryPage.hidden && player.phase === "playing") {
    const current = version;
    try {
      const snapshot = await action("status");
      if (current === version) {
        player = snapshot;
        renderPlayer();
      }
    } catch (error) {
      if (current === version) text("library-error", String(error));
    }
  }
  window.setTimeout(poll, 250);
}
void poll();
