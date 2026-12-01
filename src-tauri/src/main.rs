use std::{
    ffi::{CStr, CString, c_char},
    time::Duration,
};
use tauri::{AppHandle, RunEvent, WindowEvent};

unsafe extern "C" {
    fn ir_install_termination_handler() -> bool;
    fn ir_start() -> bool;
    fn ir_stop() -> bool;
    fn ir_request_exit() -> bool;
    fn ir_open_folder() -> bool;
    fn ir_status() -> *mut c_char;
    fn ir_free_status(status: *mut c_char);
    fn kt_library_list() -> *mut c_char;
    fn kt_library_action(request: *const c_char) -> *mut c_char;
    fn kt_library_unload();
}

fn swift_json(status: *mut c_char) -> Result<serde_json::Value, String> {
    // Native functions return owned NUL-terminated JSON. No audio is passed over this bridge.
    if status.is_null() {
        return Err("无法读取原生模块响应".into());
    }
    let parsed = unsafe { serde_json::from_slice(CStr::from_ptr(status).to_bytes()) };
    unsafe { ir_free_status(status) };
    parsed.map_err(|error| format!("原生模块响应格式错误：{error}"))
}

fn library_reply(status: *mut c_char) -> Result<serde_json::Value, String> {
    let mut reply = swift_json(status)?;
    if let Some(error) = reply.get("error").and_then(serde_json::Value::as_str) {
        return Err(error.to_owned());
    }
    let value = reply["value"].take();
    if value.is_null() {
        return Err("资料库响应缺少数据".into());
    }
    Ok(value)
}

#[tauri::command]
fn recorder_status() -> Result<serde_json::Value, String> {
    swift_json(unsafe { ir_status() })
}

#[tauri::command]
async fn library_list() -> Result<serde_json::Value, String> {
    tauri::async_runtime::spawn_blocking(|| library_reply(unsafe { kt_library_list() }))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command]
fn library_action(request: serde_json::Value) -> Result<serde_json::Value, String> {
    let request = CString::new(request.to_string()).map_err(|e| e.to_string())?;
    library_reply(unsafe { kt_library_action(request.as_ptr()) })
}

#[tauri::command]
fn start_recording() -> Result<(), &'static str> {
    if unsafe { ir_start() } {
        unsafe { kt_library_unload() };
        Ok(())
    } else {
        Err("已有录音任务或应用正在退出")
    }
}

#[tauri::command]
fn stop_recording() -> Result<(), &'static str> {
    unsafe { ir_stop() }
        .then_some(())
        .ok_or("当前没有正在录制的会话")
}

#[tauri::command]
fn open_recording_folder() -> Result<(), &'static str> {
    unsafe { ir_open_folder() }
        .then_some(())
        .ok_or("无法打开录音目录")
}

fn wait_for_recorder(app: AppHandle) {
    std::thread::spawn(move || {
        while !unsafe { ir_request_exit() } {
            std::thread::sleep(Duration::from_millis(200));
        }
        app.exit(0);
    });
}

fn main() {
    let mut exit_pending = false;
    tauri::Builder::default()
        .setup(|_| {
            if !unsafe { ir_install_termination_handler() } {
                return Err(std::io::Error::other(
                    "Could not install the native recorder quit handler",
                )
                .into());
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            recorder_status,
            start_recording,
            stop_recording,
            open_recording_folder,
            library_list,
            library_action
        ])
        .build(tauri::generate_context!())
        .expect("build KoeTape")
        .run(move |app, event| match event {
            RunEvent::WindowEvent {
                event: WindowEvent::CloseRequested { api, .. },
                ..
            } => {
                if !unsafe { ir_request_exit() } {
                    api.prevent_close();
                    if !exit_pending {
                        exit_pending = true;
                        wait_for_recorder(app.clone());
                    }
                }
            }
            RunEvent::ExitRequested { api, .. } => {
                if !unsafe { ir_request_exit() } {
                    api.prevent_exit();
                    if !exit_pending {
                        exit_pending = true;
                        wait_for_recorder(app.clone());
                    }
                }
            }
            _ => {}
        });
}
