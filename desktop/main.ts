import "./library";
import { invoke } from "@tauri-apps/api/core";

type Status = {
  phase: "idle" | "starting" | "recording" | "stopping";
  message: string;
  elapsedSeconds: number;
  system?: string;
  microphone?: string;
  directory?: string;
  issues: string[];
  closing: boolean;
};

const start = document.querySelector<HTMLButtonElement>("#start")!;
const stop = document.querySelector<HTMLButtonElement>("#stop")!;
const open = document.querySelector<HTMLButtonElement>("#open")!;
const recorder = document.querySelector<HTMLElement>(".recorder")!;
let status: Status | undefined;
let commandError = "";
let connectionError = "";
let busy = false;
let request = 0;

function text(id: string, value: string) {
  const element = document.getElementById(id)!;
  if (element.textContent !== value) element.textContent = value;
}

function render() {
  const phase = status?.phase;
  recorder.dataset.phase = phase ?? "";
  start.disabled = busy || status?.closing === true || phase !== "idle";
  stop.disabled = busy || status?.closing === true || phase !== "recording";
  open.disabled = busy || phase !== "idle" || !status?.directory || status.closing;

  const seconds = Math.floor(status?.elapsedSeconds ?? 0);
  const parts = [Math.floor(seconds / 60), seconds % 60];
  text("elapsed", parts.map(part => String(part).padStart(2, "0")).join(":"));
  text("status", status?.message ?? "正在连接录音模块");
  text("system", status?.system ?? "—");
  text("microphone", status?.microphone ?? "—");
  text("directory", status?.directory ?? "");
  text("issues", [connectionError, commandError, ...(status?.issues ?? [])].filter(Boolean).join("\n"));
}

async function refresh() {
  const current = ++request;
  try {
    const snapshot = await invoke<Status>("recorder_status");
    if (current === request) status = snapshot;
  } catch (error) {
    if (current === request) {
      status = undefined;
      throw error;
    }
  }
}

async function run(command: string) {
  if (busy) return;
  busy = true;
  commandError = "";
  ++request;
  render();
  try {
    await invoke(command);
  } catch (error) {
    commandError = String(error);
  } finally {
    try {
      await refresh();
      connectionError = "";
    } catch (error) {
      connectionError = String(error);
    }
    busy = false;
    render();
  }
}

async function poll() {
  if (!busy) {
    try {
      await refresh();
      connectionError = "";
    } catch (error) {
      connectionError = String(error);
    }
    render();
  }
  window.setTimeout(poll, status?.phase === "idle" ? 1000 : 400);
}

start.addEventListener("click", () => void run("start_recording"));
stop.addEventListener("click", () => void run("stop_recording"));
open.addEventListener("click", () => void run("open_recording_folder"));
void poll();
