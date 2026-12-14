use std::{
    collections::VecDeque,
    io,
    net::{IpAddr, Ipv4Addr},
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::Instant,
};

use axum::{
    Json, Router,
    body::Body,
    extract::{DefaultBodyLimit, Multipart, Path as RoutePath, State},
    http::{HeaderMap, HeaderValue, StatusCode, header},
    response::{Html, IntoResponse, Response},
    routing::{get, post},
};
use futures_util::StreamExt;
use local_ip_address::local_ip;
use serde::Serialize;
use tauri::Manager;
use tokio::{
    fs,
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    sync::{Mutex, RwLock},
    time::{Duration, timeout},
};
use tokio_util::{io::ReaderStream, sync::CancellationToken};
use uuid::Uuid;

const PHONE_PAGE: &str = include_str!("phone.html");
const CONNECTLY_ICON: &str = include_str!("../../assets/connectly-icon.svg");

#[derive(Clone, Copy, PartialEq, Eq)]
enum TransferMode {
    Send,
    Receive,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct FileInfo {
    name: String,
    size: u64,
}

#[derive(Clone)]
struct SharedFile {
    path: PathBuf,
    info: FileInfo,
}

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
struct ProgressInfo {
    direction: String,
    file_name: String,
    bytes_done: u64,
    bytes_total: u64,
    percent: f64,
    rate_bytes_per_sec: u64,
    eta_seconds: Option<u64>,
    active: bool,
}

struct TransferProgress {
    direction: String,
    file_name: String,
    bytes_done: u64,
    bytes_total: u64,
    started_at: Instant,
    updated_at: Instant,
    samples: VecDeque<(Instant, u64)>,
}

impl TransferProgress {
    fn new(direction: &str, file_name: String, bytes_done: u64, bytes_total: u64) -> Self {
        let now = Instant::now();
        let mut samples = VecDeque::new();
        samples.push_back((now, bytes_done));
        Self {
            direction: direction.to_owned(),
            file_name,
            bytes_done,
            bytes_total,
            started_at: now,
            updated_at: now,
            samples,
        }
    }

    fn update(&mut self, file_name: &str, bytes_done: u64) {
        let now = Instant::now();
        self.file_name = file_name.to_owned();
        self.bytes_done = self.bytes_done.max(bytes_done);
        self.updated_at = now;
        self.samples.push_back((now, self.bytes_done));
        while self.samples.len() > 2 {
            match self.samples.front() {
                Some(front) if now.duration_since(front.0) > Duration::from_secs(5) => {
                    self.samples.pop_front();
                }
                _ => break,
            }
        }
    }

    fn snapshot(&self) -> ProgressInfo {
        let now = Instant::now();
        // Prefer a recent-window rate; fall back to the overall average.
        let mut rate: f64 = 0.0;
        if let (Some(first), Some(last)) = (self.samples.front(), self.samples.back()) {
            let span = last.0.duration_since(first.0).as_secs_f64();
            if span >= 0.2 && last.1 > first.1 {
                rate = (last.1 - first.1) as f64 / span;
            }
        }
        if rate == 0.0 {
            let elapsed = now.duration_since(self.started_at).as_secs_f64();
            if elapsed >= 0.5 && self.bytes_done > 0 {
                rate = self.bytes_done as f64 / elapsed;
            }
        }
        let eta_seconds = if rate > 0.0 && self.bytes_total > self.bytes_done {
            Some(((self.bytes_total - self.bytes_done) as f64 / rate).ceil() as u64)
        } else {
            None
        };
        let percent = if self.bytes_total > 0 {
            ((self.bytes_done.min(self.bytes_total) as f64 / self.bytes_total as f64) * 1000.0)
                .round()
                / 10.0
        } else {
            0.0
        };
        let active = now.duration_since(self.updated_at) <= Duration::from_secs(3)
            || (self.bytes_total > 0 && self.bytes_done >= self.bytes_total);
        ProgressInfo {
            direction: self.direction.clone(),
            file_name: self.file_name.clone(),
            bytes_done: self.bytes_done,
            bytes_total: self.bytes_total,
            percent,
            rate_bytes_per_sec: rate.round() as u64,
            eta_seconds,
            active,
        }
    }
}

async fn set_progress(
    state: &TransferState,
    direction: &str,
    file_name: String,
    bytes_done: u64,
    bytes_total: u64,
) {
    *state.progress.write().await = Some(TransferProgress::new(
        direction,
        file_name,
        bytes_done,
        bytes_total,
    ));
}

async fn update_progress(
    state: &TransferState,
    direction: &str,
    file_name: &str,
    bytes_done: u64,
    bytes_total: u64,
) {
    let mut guard = state.progress.write().await;
    match guard.as_mut() {
        Some(progress) => progress.update(file_name, bytes_done),
        None => {
            *guard = Some(TransferProgress::new(
                direction,
                file_name.to_owned(),
                bytes_done,
                bytes_total,
            ))
        }
    }
}

async fn clear_progress(state: &TransferState) {
    *state.progress.write().await = None;
}

#[derive(Clone)]
struct TransferState {
    token: String,
    mode: TransferMode,
    shared_files: Vec<SharedFile>,
    receive_directory: Option<PathBuf>,
    received_files: Arc<RwLock<Vec<FileInfo>>>,
    port: u16,
    current_ip: Arc<RwLock<String>>,
    phone_connected: Arc<AtomicBool>,
    reachable: Arc<AtomicBool>,
    progress: Arc<RwLock<Option<TransferProgress>>>,
}

struct RunningServer {
    cancellation: CancellationToken,
    transfer_state: TransferState,
}

#[derive(Default)]
struct ServerManager(Mutex<Option<RunningServer>>);

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ShareSession {
    url: String,
    mode: String,
    save_directory: Option<String>,
    ip: String,
    reachable: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct SessionStatus {
    phone_connected: bool,
    reachable: bool,
    ip: String,
    url: String,
    mode: String,
    progress: Option<ProgressInfo>,
}

#[tauri::command]
async fn start_sharing(
    app: tauri::AppHandle,
    manager: tauri::State<'_, ServerManager>,
    mode: String,
    paths: Vec<String>,
) -> Result<ShareSession, String> {
    let mode = match mode.as_str() {
        "send" => TransferMode::Send,
        "receive" => TransferMode::Receive,
        _ => return Err("Choose whether this device is sending or receiving.".into()),
    };

    if mode == TransferMode::Send && paths.is_empty() {
        return Err("Choose at least one file to share.".into());
    }

    let mut shared_files = Vec::with_capacity(paths.len());
    if mode == TransferMode::Send {
        for path in paths {
            let file_path = PathBuf::from(path);
            let metadata = fs::metadata(&file_path)
                .await
                .map_err(|error| format!("Could not read {}: {error}", file_path.display()))?;
            if !metadata.is_file() {
                return Err(format!("{} is not a file.", file_path.display()));
            }

            let name = file_path
                .file_name()
                .and_then(|name| name.to_str())
                .unwrap_or("File")
                .to_owned();
            shared_files.push(SharedFile {
                path: file_path,
                info: FileInfo {
                    name,
                    size: metadata.len(),
                },
            });
        }
    }

    let token = Uuid::new_v4().simple().to_string();

    // Pick an address the phone can reach on the local network.
    let ip = usable_local_ipv4().ok_or_else(|| {
        "Could not find this PC's Wi-Fi address. Connect this PC to the same Wi-Fi network as your phone and try again.".to_string()
    })?;

    let receive_directory = if mode == TransferMode::Receive {
        let downloads = app
            .path()
            .download_dir()
            .map_err(|error| format!("Could not locate your Downloads folder: {error}"))?;
        let directory = downloads
            .join("Connectly")
            .join(Uuid::new_v4().simple().to_string());
        fs::create_dir_all(&directory)
            .await
            .map_err(|error| format!("Could not create {}: {error}", directory.display()))?;
        Some(directory)
    } else {
        None
    };

    let listener = TcpListener::bind((Ipv4Addr::UNSPECIFIED, 0))
        .await
        .map_err(|error| format!("Could not start the local transfer server: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("Could not read the local server address: {error}"))?
        .port();

    let transfer_state = TransferState {
        token: token.clone(),
        mode,
        shared_files,
        receive_directory: receive_directory.clone(),
        received_files: Arc::new(RwLock::new(Vec::new())),
        port,
        current_ip: Arc::new(RwLock::new(ip.to_string())),
        phone_connected: Arc::new(AtomicBool::new(false)),
        reachable: Arc::new(AtomicBool::new(false)),
        progress: Arc::new(RwLock::new(None)),
    };
    let router = Router::new()
        .route("/{token}", get(phone_page))
        .route("/{token}/status", get(phone_status))
        .route("/{token}/upload", post(upload_files))
        .route("/{token}/download/{index}", get(download_file))
        .layer(DefaultBodyLimit::disable())
        .with_state(transfer_state.clone());

    let cancellation = CancellationToken::new();
    let shutdown = cancellation.clone();
    tauri::async_runtime::spawn(async move {
        if let Err(error) = axum::serve(listener, router)
            .with_graceful_shutdown(shutdown.cancelled_owned())
            .await
        {
            eprintln!("Connectly transfer server stopped unexpectedly: {error}");
        }
    });

    let mut active_server = manager.0.lock().await;
    if let Some(previous) = active_server.take() {
        previous.cancellation.cancel();
    }

    // Verify this PC can actually serve the page at the advertised address.
    let reachable = check_reachable(&ip, port, &token).await;
    transfer_state.reachable.store(reachable, Ordering::SeqCst);

    *active_server = Some(RunningServer {
        cancellation,
        transfer_state,
    });

    Ok(ShareSession {
        url: format!("http://{ip}:{port}/{token}"),
        mode: match mode {
            TransferMode::Send => "send",
            TransferMode::Receive => "receive",
        }
        .into(),
        save_directory: receive_directory.map(|path| path.display().to_string()),
        ip: ip.to_string(),
        reachable,
    })
}

#[tauri::command]
async fn stop_sharing(manager: tauri::State<'_, ServerManager>) -> Result<(), String> {
    let server = {
        let mut active_server = manager.0.lock().await;
        active_server.take()
    };
    if let Some(server) = server {
        server.cancellation.cancel();
    }
    Ok(())
}

#[tauri::command]
async fn get_session_status(
    manager: tauri::State<'_, ServerManager>,
) -> Result<SessionStatus, String> {
    let state = {
        let active_server = manager.0.lock().await;
        let server = active_server
            .as_ref()
            .ok_or_else(|| "There is no active sharing session.".to_owned())?;
        server.transfer_state.clone()
    };
    Ok(session_status(&state).await)
}

async fn session_status(state: &TransferState) -> SessionStatus {
    let ip = state.current_ip.read().await.clone();
    SessionStatus {
        phone_connected: state.phone_connected.load(Ordering::SeqCst),
        reachable: state.reachable.load(Ordering::SeqCst),
        ip: ip.clone(),
        url: format!("http://{ip}:{}/{}", state.port, state.token),
        mode: match state.mode {
            TransferMode::Send => "send".into(),
            TransferMode::Receive => "receive".into(),
        },
        progress: state
            .progress
            .read()
            .await
            .as_ref()
            .map(|progress| progress.snapshot()),
    }
}

#[tauri::command]
async fn get_received_files(
    manager: tauri::State<'_, ServerManager>,
) -> Result<Vec<FileInfo>, String> {
    let received_files = {
        let active_server = manager.0.lock().await;
        let server = active_server
            .as_ref()
            .ok_or_else(|| "There is no active receiving session.".to_owned())?;
        if server.transfer_state.mode != TransferMode::Receive {
            return Err("The active session is not receiving files.".into());
        }
        Arc::clone(&server.transfer_state.received_files)
    };

    let files = received_files.read().await.clone();
    Ok(files)
}

async fn phone_status(
    RoutePath(token): RoutePath<String>,
    State(state): State<TransferState>,
) -> Response {
    if token != state.token {
        return StatusCode::NOT_FOUND.into_response();
    }
    state.phone_connected.store(true, Ordering::SeqCst);
    Json(serde_json::json!({ "connected": true })).into_response()
}

async fn phone_page(
    RoutePath(token): RoutePath<String>,
    State(state): State<TransferState>,
) -> Response {
    if token != state.token {
        return StatusCode::NOT_FOUND.into_response();
    }

    let (heading, description, content) = match state.mode {
        TransferMode::Receive => (
            "Send files to this PC",
            "Choose files below and keep this page open until they finish uploading.",
            r#"<form id="upload-form">
                <label class="file-picker" for="files">Choose files</label>
                <input id="files" name="files" type="file" multiple required>
                <p id="file-names" class="muted">No files selected</p>
                <button id="submit" type="submit">Send to PC</button>
                <progress id="progress" max="100" value="0" hidden></progress>
                <p id="progress-text" class="muted" role="status"></p>
              </form>
              <p id="status" class="status" role="status"></p>"#
                .to_owned(),
        ),
        TransferMode::Send => {
            let links = state
                .shared_files
                .iter()
                .enumerate()
                .map(|(index, file)| {
                    format!(
                        r#"<a class="download" href="/{}/download/{}" download="{}">
                            <span>{}</span><small>{}</small>
                          </a>"#,
                        state.token,
                        index,
                        escape_html(&file.info.name),
                        escape_html(&file.info.name),
                        format_size(file.info.size)
                    )
                })
                .collect::<String>();
            (
                "Files shared from this PC",
                "Tap a file to download it to your device.",
                format!(r#"<div class="downloads">{links}</div>"#),
            )
        }
    };

    let page = PHONE_PAGE
        .replace("{{HEADING}}", heading)
        .replace("{{DESCRIPTION}}", description)
        .replace("{{CONTENT}}", &content)
        .replace("{{ICON}}", CONNECTLY_ICON)
        .replace("{{TOKEN}}", &state.token);
    Html(page).into_response()
}

async fn upload_files(
    RoutePath(token): RoutePath<String>,
    State(state): State<TransferState>,
    headers: HeaderMap,
    mut multipart: Multipart,
) -> Result<impl IntoResponse, (StatusCode, String)> {
    if token != state.token {
        return Err((StatusCode::NOT_FOUND, "Transfer session not found.".into()));
    }
    if state.mode != TransferMode::Receive {
        return Err((
            StatusCode::METHOD_NOT_ALLOWED,
            "This session is not receiving files.".into(),
        ));
    }

    let directory = state.receive_directory.as_ref().ok_or_else(|| {
        (
            StatusCode::INTERNAL_SERVER_ERROR,
            "Receive folder is unavailable.".into(),
        )
    })?;
    let mut uploaded = Vec::new();
    let total_bytes = headers
        .get(header::CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(0);
    let mut received_bytes = 0_u64;
    let mut progress_reported = 0_u64;
    set_progress(
        &state,
        "upload",
        "Receiving files…".to_owned(),
        0,
        total_bytes,
    )
    .await;

    while let Some(mut field) = multipart.next_field().await.map_err(|error| {
        (
            StatusCode::BAD_REQUEST,
            format!("Could not read upload: {error}"),
        )
    })? {
        let Some(original_name) = field.file_name().map(str::to_owned) else {
            continue;
        };
        let safe_name = Path::new(&original_name)
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("Received file")
            .to_owned();
        let (path, mut file, stored_name) = create_upload_file(directory, &safe_name)
            .await
            .map_err(|error| {
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Could not save file: {error}"),
                )
            })?;
        update_progress(&state, "upload", &stored_name, received_bytes, total_bytes).await;
        let mut size = 0_u64;
        let mut upload_error = None;
        loop {
            let chunk = match field.chunk().await {
                Ok(Some(chunk)) => chunk,
                Ok(None) => break,
                Err(error) => {
                    upload_error = Some((
                        StatusCode::BAD_REQUEST,
                        format!("Upload interrupted: {error}"),
                    ));
                    break;
                }
            };
            size += chunk.len() as u64;
            if let Err(error) = file.write_all(&chunk).await {
                upload_error = Some((
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Could not write file: {error}"),
                ));
                break;
            }
            received_bytes += chunk.len() as u64;
            if received_bytes - progress_reported >= 256 * 1024 {
                progress_reported = received_bytes;
                update_progress(&state, "upload", &stored_name, received_bytes, total_bytes).await;
            }
        }
        if upload_error.is_none() {
            if let Err(error) = file.flush().await {
                upload_error = Some((
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("Could not finish saving file: {error}"),
                ));
            }
        }
        drop(file);
        if let Some((status, message)) = upload_error {
            clear_progress(&state).await;
            if let Err(cleanup_error) = fs::remove_file(&path).await {
                return Err((
                    StatusCode::INTERNAL_SERVER_ERROR,
                    format!("{message}; could not remove partial file: {cleanup_error}"),
                ));
            }
            return Err((status, message));
        }
        uploaded.push(FileInfo {
            name: stored_name,
            size,
        });
    }

    if uploaded.is_empty() {
        clear_progress(&state).await;
        return Err((
            StatusCode::BAD_REQUEST,
            "Choose at least one file to send.".into(),
        ));
    }

    state.received_files.write().await.extend(uploaded);
    clear_progress(&state).await;
    Ok((
        StatusCode::OK,
        "Files received. You can close this page.".to_owned(),
    ))
}

async fn create_upload_file(
    directory: &Path,
    original_name: &str,
) -> io::Result<(PathBuf, fs::File, String)> {
    let original_path = Path::new(original_name);
    let stem = original_path
        .file_stem()
        .and_then(|name| name.to_str())
        .filter(|name| !name.is_empty())
        .unwrap_or("Received file");
    let extension = original_path
        .extension()
        .and_then(|extension| extension.to_str());

    for suffix in 0..10_000 {
        let name = match (suffix, extension) {
            (0, _) => original_name.to_owned(),
            (_, Some(extension)) => format!("{stem} ({suffix}).{extension}"),
            (_, None) => format!("{stem} ({suffix})"),
        };
        let path = directory.join(&name);
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
            .await
        {
            Ok(file) => return Ok((path, file, name)),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        }
    }

    Err(io::Error::new(
        io::ErrorKind::AlreadyExists,
        "could not find an unused filename",
    ))
}

async fn download_file(
    RoutePath((token, index)): RoutePath<(String, usize)>,
    State(state): State<TransferState>,
) -> Response {
    if token != state.token || state.mode != TransferMode::Send {
        return StatusCode::NOT_FOUND.into_response();
    }
    let Some(file) = state.shared_files.get(index) else {
        return StatusCode::NOT_FOUND.into_response();
    };

    let Ok(file_handle) = fs::File::open(&file.path).await else {
        return (
            StatusCode::NOT_FOUND,
            "The shared file is no longer available.",
        )
            .into_response();
    };
    set_progress(
        &state,
        "download",
        file.info.name.clone(),
        0,
        file.info.size,
    )
    .await;
    let progress_state = state.clone();
    let sent_bytes = Arc::new(AtomicU64::new(0));
    let reported_bytes = Arc::new(AtomicU64::new(0));
    let total_bytes = file.info.size;
    let file_name = file.info.name.clone();
    let stream = ReaderStream::new(file_handle).then(move |chunk| {
        let progress_state = progress_state.clone();
        let sent_bytes = sent_bytes.clone();
        let reported_bytes = reported_bytes.clone();
        let file_name = file_name.clone();
        async move {
            if let Ok(bytes) = &chunk {
                let done =
                    sent_bytes.fetch_add(bytes.len() as u64, Ordering::SeqCst) + bytes.len() as u64;
                let last_reported = reported_bytes.load(Ordering::SeqCst);
                if done - last_reported >= 256 * 1024 || (total_bytes > 0 && done >= total_bytes) {
                    reported_bytes.store(done, Ordering::SeqCst);
                    update_progress(&progress_state, "download", &file_name, done, total_bytes)
                        .await;
                }
            }
            chunk
        }
    });
    let mut response = Response::new(Body::from_stream(stream));
    response.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/octet-stream"),
    );
    response
}

fn usable_local_ipv4() -> Option<Ipv4Addr> {
    match local_ip() {
        Ok(IpAddr::V4(ip)) if !ip.is_loopback() && !ip.is_unspecified() => Some(ip),
        _ => None,
    }
}

async fn check_reachable(ip: &Ipv4Addr, port: u16, token: &str) -> bool {
    check_reachable_str(&ip.to_string(), port, token).await
}

/// Asks this PC's own transfer server for the phone page at the advertised
/// address, proving the address/port are genuinely serving before we hand
/// the QR code to the phone.
async fn check_reachable_str(ip: &str, port: u16, token: &str) -> bool {
    let mut stream = match timeout(Duration::from_secs(2), TcpStream::connect((ip, port))).await {
        Ok(Ok(stream)) => stream,
        _ => return false,
    };
    let request =
        format!("GET /{token} HTTP/1.1\r\nHost: {ip}:{port}\r\nConnection: close\r\n\r\n");
    if stream.write_all(request.as_bytes()).await.is_err() {
        return false;
    }
    let mut buffer = [0_u8; 1024];
    match timeout(Duration::from_secs(2), stream.read(&mut buffer)).await {
        Ok(Ok(count)) if count > 0 => String::from_utf8_lossy(&buffer[..count]).contains(" 200"),
        _ => false,
    }
}

fn escape_html(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&#39;")
}

fn format_size(size: u64) -> String {
    if size < 1024 {
        format!("{size} B")
    } else if size < 1024 * 1024 {
        format!("{:.1} KB", size as f64 / 1024.0)
    } else if size < 1024 * 1024 * 1024 {
        format!("{:.1} MB", size as f64 / (1024.0 * 1024.0))
    } else {
        format!("{:.1} GB", size as f64 / (1024.0 * 1024.0 * 1024.0))
    }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_dialog::init())
        .manage(ServerManager::default())
        .invoke_handler(tauri::generate_handler![
            start_sharing,
            stop_sharing,
            get_received_files,
            get_session_status
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
