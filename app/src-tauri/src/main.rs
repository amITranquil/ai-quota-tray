// No console window on Windows in release builds.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod icon;
mod providers;

use providers::{now_ms, Provider};
use serde::Serialize;
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tauri::{
    menu::{CheckMenuItem, IsMenuItem, Menu, MenuItem, PredefinedMenuItem},
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle, Emitter, LogicalSize, Manager, PhysicalPosition, Rect, WebviewWindow, WindowEvent, Wry,
};
use tauri_plugin_autostart::{MacosLauncher, ManagerExt};

/// Opening the popup refetches only if the data is older than this.
const MIN_AGE: Duration = Duration::from_secs(120);
const POPUP_WIDTH: f64 = 360.0;
const TRAY_ID: &str = "quota";
const POPUP: &str = "popup";

#[derive(Default)]
struct State {
    providers: Vec<Provider>,
    updated_at: Option<i64>,
    fetched: Option<Instant>,
    refreshing: bool,
    /// provider key -> epoch ms until which we don't ask it again (after a 429)
    backoff: HashMap<String, i64>,
    /// Tray icon rectangle (physical px) from the last click, to place the popup.
    anchor: Option<(f64, f64, f64, f64)>,
    hidden_at: Option<Instant>,
    /// Keep the popup open when it loses focus (AI_QUOTA_TRAY_SHOW dev mode).
    pinned: bool,
}

struct AppState(Mutex<State>);

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct Snapshot {
    providers: Vec<Provider>,
    updated_at: Option<i64>,
    refreshing: bool,
}

fn snapshot(app: &AppHandle) -> Snapshot {
    let s = app.state::<AppState>();
    let s = s.0.lock().unwrap();
    Snapshot {
        providers: s.providers.clone(),
        updated_at: s.updated_at,
        refreshing: s.refreshing,
    }
}

fn emit_snapshot(app: &AppHandle) {
    let _ = app.emit("quota", snapshot(app));
}

fn clock(ms: i64) -> String {
    chrono::DateTime::from_timestamp_millis(ms)
        .map(|t| t.with_timezone(&chrono::Local).format("%H:%M").to_string())
        .unwrap_or_default()
}

// ---------------------------------------------------------------------------
// Refresh
// ---------------------------------------------------------------------------

/// Starts a background fetch unless one is running, or (when `force` is false)
/// the cached data is still fresh. Providers that are backing off are skipped.
fn start_refresh(app: &AppHandle, force: bool) {
    let skip: Vec<String> = {
        let state = app.state::<AppState>();
        let mut s = state.0.lock().unwrap();
        if s.refreshing {
            return;
        }
        if !force && s.fetched.is_some_and(|t| t.elapsed() < MIN_AGE) {
            return;
        }
        s.refreshing = true;
        let now = now_ms();
        s.backoff.iter().filter(|(_, until)| **until > now).map(|(k, _)| k.clone()).collect()
    };
    emit_snapshot(app);

    let app = app.clone();
    std::thread::spawn(move || {
        let fresh = providers::fetch_all(&skip);
        {
            let state = app.state::<AppState>();
            let mut s = state.0.lock().unwrap();
            merge(&mut s, fresh);
            s.refreshing = false;
            s.fetched = Some(Instant::now());
            s.updated_at = Some(now_ms());
        }
        update_tray(&app);
        emit_snapshot(&app);
    });
}

/// Combine a fresh fetch with what we had: keep the last good numbers when a
/// provider fails or is backing off, and remember 429 backoff deadlines.
fn merge(s: &mut State, fresh: Vec<Provider>) {
    let now = now_ms();
    let mut prev: HashMap<String, Provider> = s.providers.drain(..).map(|p| (p.key.clone(), p)).collect();
    let mut out = Vec::new();

    for mut p in fresh {
        match p.retry_after {
            Some(secs) => {
                s.backoff.insert(p.key.clone(), now + secs as i64 * 1000);
            }
            None => {
                s.backoff.remove(&p.key);
            }
        }
        let rate_limited = p.retry_after.map(|_| clock(s.backoff[&p.key]));
        let old = prev.remove(&p.key);

        match (&p.error, old) {
            (Some(err), Some(mut old)) if !old.limits.is_empty() => {
                let why = match &rate_limited {
                    Some(t) => format!("Rate limited, next try after {t}"),
                    None => err.clone(),
                };
                old.note = Some(format!("{why} - showing data from {}", clock(old.as_of)));
                out.push(old);
            }
            _ => {
                if let Some(t) = rate_limited {
                    p.error = Some(format!("Rate limited by the server, next try after {t}"));
                }
                out.push(p);
            }
        }
    }
    out.extend(prev.into_values()); // skipped this round (backing off)
    out.sort_by_key(|p| providers::rank(&p.key));
    s.providers = out;
}

fn update_tray(app: &AppHandle) {
    let (text, color, tooltip) = {
        let state = app.state::<AppState>();
        let s = state.0.lock().unwrap();
        let lowest = s
            .providers
            .iter()
            .flat_map(|p| p.limits.iter())
            .map(|l| l.remaining)
            .min_by(|a, b| a.total_cmp(b));
        let (text, color) = match lowest {
            Some(r) => ((r.floor() as i64).clamp(0, 99).to_string(), icon::level_color(r)),
            None => ("?".to_string(), icon::GRAY),
        };
        let mut parts: Vec<String> = s
            .providers
            .iter()
            .map(|p| {
                let short = match p.key.as_str() {
                    "claude" => "Claude",
                    "codex" => "Codex",
                    _ => "agy",
                };
                if p.limits.is_empty() {
                    format!("{short} !")
                } else {
                    let v: Vec<String> = p.limits.iter().map(|l| format!("{}%", l.remaining.floor())).collect();
                    format!("{short} {}", v.join("/"))
                }
            })
            .collect();
        if let Some(t) = s.updated_at {
            parts.push(format!("@{}", clock(t)));
        }
        (text, color, parts.join("  "))
    };
    if let Some(tray) = app.tray_by_id(TRAY_ID) {
        let _ = tray.set_icon(Some(icon::render(&text, color)));
        let _ = tray.set_tooltip(Some(tooltip));
    }
}

// ---------------------------------------------------------------------------
// Popup window
// ---------------------------------------------------------------------------

/// Put the popup next to the tray icon, kept inside the monitor's work area.
/// Works for a bottom taskbar (Windows) and a top menu bar (macOS).
fn place_popup(app: &AppHandle, win: &WebviewWindow, width: f64, height: f64) {
    let anchor = app.state::<AppState>().0.lock().unwrap().anchor;
    let Some((ax, ay, aw, ah)) = anchor else { return };
    let (cx, cy) = (ax + aw / 2.0, ay + ah / 2.0);
    let monitor = app
        .monitor_from_point(cx, cy)
        .ok()
        .flatten()
        .or_else(|| win.primary_monitor().ok().flatten());
    let Some(monitor) = monitor else { return };

    let wa = monitor.work_area();
    let (left, top) = (wa.position.x as f64, wa.position.y as f64);
    let (right, bottom) = (left + wa.size.width as f64, top + wa.size.height as f64);
    let margin = 8.0 * monitor.scale_factor();

    let x = (cx - width / 2.0).min(right - width - margin).max(left + margin);
    let y = if cy > (top + bottom) / 2.0 { bottom - height - margin } else { top + margin };
    let _ = win.set_position(PhysicalPosition::new(x.round() as i32, y.round() as i32));
}

fn toggle_popup(app: &AppHandle, rect: Rect) {
    let Some(win) = app.get_webview_window(POPUP) else { return };
    let scale = win.scale_factor().unwrap_or(1.0);
    let pos = rect.position.to_physical::<f64>(scale);
    let size = rect.size.to_physical::<f64>(scale);
    {
        let state = app.state::<AppState>();
        let mut s = state.0.lock().unwrap();
        s.anchor = Some((pos.x, pos.y, size.width, size.height));
        // The click that hid the popup (by taking focus) must not reopen it.
        if s.hidden_at.is_some_and(|t| t.elapsed() < Duration::from_millis(300)) {
            return;
        }
    }
    if win.is_visible().unwrap_or(false) {
        hide_popup_now(app);
        return;
    }
    if let Ok(sz) = win.outer_size() {
        place_popup(app, &win, sz.width as f64, sz.height as f64);
    }
    let _ = win.show();
    let _ = win.set_focus();
    emit_snapshot(app);
    start_refresh(app, false);
}

/// Show the popup without a tray click (e.g. the app was launched again).
/// Uses the last tray position if known, else the top-right of the screen.
fn show_popup_unanchored(app: &AppHandle) {
    let Some(win) = app.get_webview_window(POPUP) else { return };
    let size = win.outer_size().ok();
    let has_anchor = app.state::<AppState>().0.lock().unwrap().anchor.is_some();
    match size {
        Some(sz) if has_anchor => place_popup(app, &win, sz.width as f64, sz.height as f64),
        Some(sz) => {
            if let Ok(Some(m)) = win.primary_monitor() {
                let wa = m.work_area();
                let margin = 8.0 * m.scale_factor();
                let x = wa.position.x as f64 + wa.size.width as f64 - sz.width as f64 - margin;
                let y = wa.position.y as f64 + margin;
                let _ = win.set_position(PhysicalPosition::new(x.round() as i32, y.round() as i32));
            }
        }
        None => {}
    }
    let _ = win.show();
    let _ = win.set_focus();
    emit_snapshot(app);
    start_refresh(app, false);
}

fn hide_popup_now(app: &AppHandle) {
    if let Some(win) = app.get_webview_window(POPUP) {
        if win.is_visible().unwrap_or(false) {
            let _ = win.hide();
            app.state::<AppState>().0.lock().unwrap().hidden_at = Some(Instant::now());
        }
    }
}

// ---------------------------------------------------------------------------
// Commands called from the popup
// ---------------------------------------------------------------------------

#[tauri::command]
fn get_snapshot(app: AppHandle) -> Snapshot {
    snapshot(&app)
}

#[tauri::command]
fn refresh(app: AppHandle) {
    start_refresh(&app, true);
}

#[tauri::command]
fn hide_popup(app: AppHandle) {
    hide_popup_now(&app);
}

/// The popup reports its content height (CSS px); resize and re-anchor.
#[tauri::command]
fn fit_popup(app: AppHandle, height: f64) {
    let Some(win) = app.get_webview_window(POPUP) else { return };
    let height = height.clamp(120.0, 900.0);
    let _ = win.set_size(LogicalSize::new(POPUP_WIDTH, height));
    let scale = win.scale_factor().unwrap_or(1.0);
    place_popup(&app, &win, POPUP_WIDTH * scale, height * scale);
}

// ---------------------------------------------------------------------------

fn main() {
    tauri::Builder::default()
        // Must be registered first: a second launch exits and shows the
        // running instance's popup instead, so launching again isn't a no-op.
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| show_popup_unanchored(app)))
        .plugin(tauri_plugin_autostart::init(MacosLauncher::LaunchAgent, None))
        .manage(AppState(Mutex::new(State::default())))
        .invoke_handler(tauri::generate_handler![get_snapshot, refresh, hide_popup, fit_popup])
        .setup(|app| {
            // Menu bar only: no Dock icon, no app switcher entry.
            #[cfg(target_os = "macos")]
            app.set_activation_policy(tauri::ActivationPolicy::Accessory);

            let handle = app.handle().clone();
            let refresh_item = MenuItem::with_id(app, "refresh", "Refresh now", true, None::<&str>)?;
            let autostart_on = handle.autolaunch().is_enabled().unwrap_or(false);
            let autostart_item =
                CheckMenuItem::with_id(app, "autostart", "Start at login", true, autostart_on, None::<&str>)?;
            let separator = PredefinedMenuItem::separator(app)?;
            let quit_item = MenuItem::with_id(app, "quit", "Quit", true, None::<&str>)?;
            let items: [&dyn IsMenuItem<Wry>; 4] = [&refresh_item, &autostart_item, &separator, &quit_item];
            let menu = Menu::with_items(app, &items)?;

            let autostart_check = autostart_item.clone();
            TrayIconBuilder::with_id(TRAY_ID)
                .icon(icon::render("-", icon::GRAY))
                .tooltip("AI Quota Tray")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(move |app, event| match event.id.as_ref() {
                    "refresh" => start_refresh(app, true),
                    "autostart" => {
                        let launcher = app.autolaunch();
                        let _ = if launcher.is_enabled().unwrap_or(false) {
                            launcher.disable()
                        } else {
                            launcher.enable()
                        };
                        let _ = autostart_check.set_checked(launcher.is_enabled().unwrap_or(false));
                    }
                    "quit" => app.exit(0),
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| {
                    if let TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        rect,
                        ..
                    } = event
                    {
                        toggle_popup(tray.app_handle(), rect);
                    }
                })
                .build(app)?;

            if let Some(win) = app.get_webview_window(POPUP) {
                let h = handle.clone();
                win.on_window_event(move |event| match event {
                    WindowEvent::Focused(false) => {
                        if !h.state::<AppState>().0.lock().unwrap().pinned {
                            hide_popup_now(&h);
                        }
                    }
                    WindowEvent::CloseRequested { api, .. } => {
                        api.prevent_close();
                        hide_popup_now(&h);
                    }
                    _ => {}
                });
            }

            start_refresh(&handle, true);

            // Development aid: show the popup right away (no tray click needed).
            if std::env::var_os("AI_QUOTA_TRAY_SHOW").is_some() {
                handle.state::<AppState>().0.lock().unwrap().pinned = true;
                if let Some(win) = app.get_webview_window(POPUP) {
                    let _ = win.center();
                    let _ = win.show();
                }
            }
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running AI Quota Tray");
}
