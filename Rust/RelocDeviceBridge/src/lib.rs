use std::{
    collections::HashMap,
    ffi::{CStr, CString, c_char, c_void},
    net::IpAddr,
    sync::{
        Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

use base64::{Engine, prelude::BASE64_STANDARD};
use futures_util::FutureExt;
use idevice::{
    RsdService as _,
    remote_pairing::{
        PairableHost, PairableHostInfo, RemotePairingClient, RpPairingFile, RpPairingSocket,
        connect_tls_psk_tunnel_native,
    },
    services::rsd::RsdHandshake,
    tcp::adapter::Adapter,
};
use serde_json::{Value, json};
use tokio::{
    net::{TcpListener, TcpStream},
    runtime::Runtime,
    sync::oneshot,
};

type EventCallback = extern "C" fn(*const c_char, *mut c_void);

#[derive(Clone, Copy)]
struct Events {
    callback: EventCallback,
    context: usize,
}

impl Events {
    fn send(self, value: Value) {
        if let Ok(text) = CString::new(value.to_string()) {
            (self.callback)(text.as_ptr(), self.context as *mut c_void);
        }
    }
}

fn runtime() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_stack_size(4 * 1024 * 1024)
            .enable_all()
            .build()
            .expect("failed to build tokio runtime")
    })
}

fn pairing_sessions() -> &'static Mutex<HashMap<u64, oneshot::Sender<()>>> {
    static SESSIONS: OnceLock<Mutex<HashMap<u64, oneshot::Sender<()>>>> = OnceLock::new();
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn parse_rp_record(record: *const u8, length: usize) -> Result<RpPairingFile, String> {
    if record.is_null() || length == 0 || length > 2_000_000 {
        return Err("配对数据为空或体积异常".into());
    }
    let bytes = unsafe { std::slice::from_raw_parts(record, length) };
    let parsed = RpPairingFile::from_bytes(bytes).map_err(|_| "配对身份格式无效".to_string())?;
    if parsed.e_private_key.verifying_key() != parsed.e_public_key {
        return Err("配对身份公私钥不匹配".into());
    }
    Ok(parsed)
}

async fn establish_rsd(
    mut record: RpPairingFile,
    host_ip: IpAddr,
    port: u16,
) -> Result<
    (
        RemotePairingClient<RpPairingSocket<TcpStream>>,
        idevice::tcp::handle::AdapterHandle,
        RsdHandshake,
        u16,
    ),
    String,
> {
    let stream = tokio::time::timeout(Duration::from_secs(6), TcpStream::connect((host_ip, port)))
        .await
        .map_err(|_| {
            format!(
                "本机配对入口 {host_ip}:{port} 没有响应。请检查反射，或先在 Wi-Fi 下建立待命连接。"
            )
        })?
        .map_err(|e| {
            format!("无法连接回环地址 {host_ip}:{port}（请确认外部代理已开启 10.7.0.1 回环）：{e}")
        })?;
    let _ = stream.set_nodelay(true);

    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), "Reloc");
    client
        .attempt_pair_verify()
        .await
        .map_err(|e| format!("Remote Pairing 身份验证失败：{e}"))?;
    client
        .validate_pairing(&mut record)
        .await
        .map_err(|e| format!("配对记录校验未通过，请重新配对这台 iPhone：{e}"))?;

    let tunnel_port = client
        .create_tcp_listener()
        .await
        .map_err(|e| format!("无法创建设备加密隧道：{e}"))?;
    let key = client.encryption_key().to_vec();

    let tunnel_tcp = TcpStream::connect((host_ip, tunnel_port))
        .await
        .map_err(|e| format!("无法连接设备隧道端口 {tunnel_port}：{e}"))?;
    let _ = tunnel_tcp.set_nodelay(true);
    let cd = connect_tls_psk_tunnel_native(tunnel_tcp, &key)
        .await
        .map_err(|e| format!("TLS-PSK 隧道握手失败：{e}"))?;

    let our_ip: IpAddr = cd
        .info
        .client_address
        .parse()
        .map_err(|_| "隧道本地 IPv6 地址无效".to_string())?;
    let their_ip: IpAddr = cd
        .info
        .server_address
        .parse()
        .map_err(|_| "隧道设备 IPv6 地址无效".to_string())?;
    let rsd_port = cd.info.server_rsd_port;
    let mtu = cd.info.mtu as usize;

    let mut adapter = Adapter::new(Box::new(cd.into_inner()), our_ip, their_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut handle = adapter.to_async_handle();

    let rsd_stream = handle
        .connect(rsd_port)
        .await
        .map_err(|e| format!("无法连接 RSD 服务发现端口 {rsd_port}：{e}"))?;
    let rsd = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD 服务发现握手失败：{e}"))?;

    Ok((client, handle, rsd, rsd_port))
}

async fn pair_on_device(request: Value, events: Events) -> Result<Value, String> {
    let mut record = match request["record"].as_str().filter(|s| !s.is_empty()) {
        Some(text) => {
            let bytes = BASE64_STANDARD
                .decode(text)
                .map_err(|_| "无法读取已保存的配对身份".to_string())?;
            RpPairingFile::from_bytes(&bytes)
                .map_err(|_| "已保存的配对身份无效，请重新导入".to_string())?
        }
        None => {
            let nonce = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_err(|_| "系统时间无效".to_string())?
                .as_nanos();
            RpPairingFile::generate(&format!("Reloc-{nonce}"))
        }
    };

    if record.e_private_key.verifying_key() != record.e_public_key {
        return Err("配对身份的公私钥不匹配".into());
    }
    record.alt_irk = None;

    let mut info = PairableHostInfo::generate("Reloc", "Mac17,7");
    info.identifier = record.identifier().to_string();
    info.udid = record.identifier().to_string();
    if let Some(saved) = request["host_irk"]
        .as_str()
        .and_then(|s| BASE64_STANDARD.decode(s).ok())
    {
        if saved.len() == 16 {
            info.alt_irk.copy_from_slice(&saved);
        }
    }
    let host_irk = info.alt_irk;

    let listener = TcpListener::bind((std::net::Ipv4Addr::UNSPECIFIED, 0))
        .await
        .map_err(|e| format!("无法启动配对监听：{e}"))?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let txt: HashMap<String, String> = info
        .mdns_txt_records(record.identifier())
        .into_iter()
        .collect();
    events.send(json!({
        "type": "ready",
        "identifier": record.identifier(),
        "port": port,
        "txt": txt,
    }));

    let (stream, _) = listener
        .accept()
        .await
        .map_err(|e| format!("配对连接未建立：{e}"))?;
    events.send(json!({"type": "connected"}));

    let mut host = PairableHost::new(RpPairingSocket::new_device(stream), info);
    let peer = host
        .accept(&mut record, move |pin| async move {
            events.send(json!({"type": "pin", "pin": pin}));
        })
        .await
        .map_err(|e| format!("设备配对未完成：{e}"))?;

    // Keep responder alive briefly while Settings commits the trusted host.
    tokio::time::sleep(Duration::from_millis(800)).await;

    Ok(json!({
        "type": "completed",
        "record": BASE64_STANDARD.encode(record.to_bytes()),
        "host_irk": BASE64_STANDARD.encode(host_irk),
        "udid": peer.remotepairing_udid,
        "device_name": peer.name,
        "device_model": peer.model,
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_device_pairing_start(
    request: *const c_char,
    callback: Option<EventCallback>,
    context: *mut c_void,
) -> u64 {
    let Some(callback) = callback else { return 0 };
    if request.is_null() {
        return 0;
    }
    let text = unsafe { CStr::from_ptr(request) }.to_string_lossy();
    if text.len() > 3_000_000 {
        return 0;
    }
    let Ok(request) = serde_json::from_str::<Value>(&text) else {
        return 0;
    };

    static NEXT: AtomicU64 = AtomicU64::new(1);
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let (cancel, cancelled) = oneshot::channel();
    pairing_sessions()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .insert(id, cancel);

    let events = Events {
        callback,
        context: context as usize,
    };

    runtime().spawn(async move {
        let result = tokio::select! {
            _ = cancelled => json!({"type": "cancelled"}),
            value = tokio::time::timeout(
                Duration::from_secs(300),
                std::panic::AssertUnwindSafe(pair_on_device(request, events)).catch_unwind()
            ) => match value {
                Ok(Ok(Ok(value))) => value,
                Ok(Ok(Err(error))) => json!({"type": "failed", "error": error}),
                Ok(Err(_)) => json!({"type": "failed", "error": "配对引擎已结束，请重试"}),
                Err(_) => json!({"type": "failed", "error": "配对等待超时，请返回 Reloc 重试"}),
            }
        };
        pairing_sessions()
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .remove(&id);
        events.send(result);
    });

    id
}

#[unsafe(no_mangle)]
pub extern "C" fn rl_device_pairing_cancel(id: u64) {
    if let Some(cancel) = pairing_sessions()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .remove(&id)
    {
        let _ = cancel.send(());
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_string_free(value: *mut c_char) {
    if !value.is_null() {
        let _ = unsafe { CString::from_raw(value) };
    }
}

// Only retain the authenticated tunnel. Every simulation has its own DVT channel.
type Tunnel = (
    RemotePairingClient<RpPairingSocket<TcpStream>>,
    idevice::tcp::handle::AdapterHandle,
    RsdHandshake,
    u16,
);
#[derive(Default)]
struct Pool {
    enabled: bool,
    generation: u64,
    idle: Option<(String, Tunnel)>,
}
fn pool() -> std::sync::MutexGuard<'static, Pool> {
    static POOL: OnceLock<Mutex<Pool>> = OnceLock::new();
    POOL.get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}
#[unsafe(no_mangle)]
pub extern "C" fn rl_dvt_standby(enabled: bool) {
    let mut state = pool();
    state.enabled = enabled;
    if !enabled {
        state.generation = state.generation.wrapping_add(1);
        let old = state.idle.take();
        drop(state);
        if let Some(old) = old {
            runtime().spawn_blocking(move || drop(old));
        }
    }
}
#[unsafe(no_mangle)]
pub extern "C" fn rl_dvt_cached() -> bool {
    pool().idle.is_some()
}

static STAGE: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);
#[unsafe(no_mangle)]
pub extern "C" fn rl_dvt_stage() -> i32 {
    STAGE.load(Ordering::Acquire)
}
struct StageGuard;
impl Drop for StageGuard {
    fn drop(&mut self) {
        STAGE.store(0, Ordering::Release);
    }
}

async fn ensure_developer_service(
    adapter: &mut idevice::tcp::handle::AdapterHandle,
    rsd: &mut RsdHandshake,
    port: u16,
    dir: Option<&str>,
) -> Result<(), String> {
    use idevice::cryptexd;
    use tokio::time::{sleep, timeout};
    let service = "com.apple.instruments.dtservicehub";
    if rsd.services.contains_key(service) {
        return Ok(());
    }
    let Some(dir) = dir else {
        return Err("镜像：未发现开发者服务，请在配对页开启自动挂载。".into());
    };
    if !rsd
        .services
        .contains_key("com.apple.security.cryptexd.remote")
    {
        return Err("镜像：系统没有提供镜像服务，请用 Mac 挂载。".into());
    }
    STAGE.store(2, Ordering::Release);
    let installed = timeout(
        Duration::from_secs(8),
        cryptexd::installed_ddi(adapter, rsd),
    )
    .await
    .map_err(|_| "镜像：检查超时，请重新测试连接。")?
    .map_err(|e| format!("镜像：检查失败 {e}"))?;
    if installed.is_none() {
        STAGE.store(3, Ordering::Release);
        let assets = cryptexd::Cryptex1Assets::load(dir)
            .await
            .map_err(|_| "镜像：无法读取安装包中的 Xcode 镜像。")?;
        timeout(
            Duration::from_secs(100),
            cryptexd::install_ddi(adapter, rsd, &assets),
        )
        .await
        .map_err(|_| "镜像：挂载超时，请恢复联网并保持前台，再点测试。")?
        .map_err(|e| format!("镜像：挂载失败，请检查联网与 Xcode 镜像版本。{e}"))?;
    }
    STAGE.store(4, Ordering::Release);
    for ms in [350, 900, 1800, 3000] {
        sleep(Duration::from_millis(ms)).await;
        let next = timeout(Duration::from_secs(4), async {
            let stream = adapter.connect(port).await?;
            RsdHandshake::new(stream).await
        })
        .await;
        if let Ok(Ok(new)) = next {
            *rsd = new;
            if rsd.services.contains_key(service) {
                return Ok(());
            }
        }
    }
    Err("镜像：已挂载但服务列表未刷新，请重建连接。".into())
}

// Synchronous entry on the dedicated Swift worker. All callbacks finish before return.
type Point = extern "C" fn(*mut c_void, *mut f64, *mut f64, u64) -> i32;
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rl_dvt_run(
    data: *const u8,
    len: usize,
    point: Point,
    context: *mut c_void,
    ddi: *const c_char,
    tunnel_only: bool,
) -> *mut c_char {
    use idevice::dvt::{
        location_simulation::LocationSimulationClient, remote_server::RemoteServerClient,
    };
    use tokio::time::{sleep, timeout};
    let result = std::panic::catch_unwind(|| -> Result<(), String> {
        if STAGE
            .compare_exchange(0, 1, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return Err("正在处理上一个连接，请稍后再试。".into());
        }
        let _stage = StageGuard;
        let dir = if ddi.is_null() {
            None
        } else {
            unsafe { CStr::from_ptr(ddi) }.to_str().ok()
        };
        let record = parse_rp_record(data, len)?;
        runtime().block_on(async {
            let identity = record.identifier().to_string();
            let (generation, saved) = {
                let mut state = pool();
                (
                    state.generation,
                    state.idle.take().filter(|(id, _)| id == &identity),
                )
            };
            let reused = saved.is_some();
            let (control, mut adapter, mut rsd, port) = match saved {
                Some((_, resources)) => resources,
                None => timeout(
                    Duration::from_secs(15),
                    establish_rsd(record, IpAddr::from([10, 7, 0, 1]), 49152),
                )
                .await
                .map_err(
                    |_| "建立新隧道超时。请确认回环开启，尝试在 Wi-Fi 下先建立蜂窝待命连接。",
                )??,
            };
            let outcome: Result<(), String> = async {
                if tunnel_only {
                    return Ok(());
                }
                ensure_developer_service(&mut adapter, &mut rsd, port, dir).await?;
                STAGE.store(5, Ordering::Release);
                let mut rs = timeout(Duration::from_secs(12), async {
                    let mut rs = RemoteServerClient::connect_rsd(&mut adapter, &mut rsd)
                        .await
                        .map_err(|e| {
                            format!(
                                "开发者服务不可用。请解锁并连接 Mac，通过 Xcode 挂载开发者镜像。{e}"
                            )
                        })?;
                    rs.read_message(0)
                        .await
                        .map_err(|e| format!("开发者服务握手失败 {e}"))?;
                    Ok::<_, String>(rs)
                })
                .await
                .map_err(|_| "开发者服务握手超时，请检查开发者镜像。")??;
                let mut loc = timeout(
                    Duration::from_secs(6),
                    LocationSimulationClient::new(&mut rs),
                )
                .await
                .map_err(|_| "打开定位服务超时")?
                .map_err(|e| format!("无法打开 LocationSimulation {e}"))?;
                STAGE.store(6, Ordering::Release);
                let mut count = 0;
                let mut active = false;
                loop {
                    let (mut lat, mut lon) = (0., 0.);
                    let ms = point(context, &mut lat, &mut lon, count);
                    // Swift returns -1 for one bounded reset, 0 for stop/probe.
                    // Poll again after the pause so Stop cannot restart simulation.
                    if ms == -1 && active {
                        timeout(Duration::from_secs(3), loc.clear())
                            .await
                            .map_err(|_| "重试时清除模拟超时")?
                            .map_err(|e| format!("重试时清除模拟失败 {e}"))?;
                        sleep(Duration::from_millis(450)).await;
                        // Keep sequence monotonic: count==1 arms the Swift startup timer once.
                        active = false;
                        continue;
                    }
                    if ms <= 0 {
                        if active {
                            timeout(Duration::from_secs(4), loc.clear())
                                .await
                                .map_err(|_| "清除模拟超时，请检查地图")?
                                .map_err(|e| format!("清除模拟失败 {e}"))?;
                        }
                        return Ok(());
                    }
                    if !(-90.0..=90.0).contains(&lat) || !(-180.0..=180.0).contains(&lon) {
                        return Err("坐标超出范围".into());
                    }
                    timeout(Duration::from_secs(5), loc.set(lat, lon))
                        .await
                        .map_err(|_| "设置坐标超时，请确认回环仍在运行")?
                        .map_err(|e| format!("定位服务拒绝坐标 {e}"))?;
                    active = true;
                    count += 1;
                    sleep(Duration::from_millis(ms.clamp(150, 1500) as u64)).await;
                }
            }
            .await;
            if outcome.is_ok() {
                let mut state = pool();
                if state.enabled && generation == state.generation && state.idle.is_none() {
                    state.idle = Some((identity, (control, adapter, rsd, port)));
                }
            }
            outcome.map_err(|e| {
                if reused && !e.starts_with("镜像：") {
                    format!("复用连接时出错，已释放旧隧道。请重新测试。{e}")
                } else {
                    e
                }
            })
        })
    });
    match result {
        Ok(Ok(())) => std::ptr::null_mut(),
        Ok(Err(e)) => CString::new(e).unwrap_or_default().into_raw(),
        Err(_) => CString::new("定位服务异常退出").unwrap().into_raw(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn no_pairing_no_connection() {
        assert!(parse_rp_record(std::ptr::null(), 0).is_err());
        assert!(parse_rp_record(b"broken".as_ptr(), 6).is_err());
    }
    #[test]
    fn valid_device_record() {
        let bytes = RpPairingFile::generate("test-only").to_bytes();
        assert!(parse_rp_record(bytes.as_ptr(), bytes.len()).is_ok());
    }
    #[tokio::test]
    async fn parse_local_ddi() {
        let dir = std::env::var("DVT_DDI").expect("Set DVT_DDI to the local Restore directory");
        let a = idevice::cryptexd::Cryptex1Assets::load(dir).await.unwrap();
        assert!(a.image.len() > 1024 * 1024);
        assert!(a.nonce_domain().is_ok() && a.cryptex1_properties().is_ok());
        assert!(!a.info.is_empty() && !a.trustcache.is_empty() && !a.volumehash.is_empty());
    }
}
