//! R6 experiment: a C-ABI collaboration core for 3DAW.
//!
//! One `Session` = one Loro document (the project), one Loro EphemeralStore (presence,
//! knob-drag previews) and one iroh endpoint. Zig calls the `c3d_*` functions below; all
//! networking runs on a private tokio runtime, never on the caller's thread.
//!
//! Wire protocol (ALPN `3daw/collab/0`), one bidirectional QUIC stream per peer pair,
//! frames = [kind u8][len u32 BE][payload]:
//!   1 HELLO   payload = sender's oplog version vector; receiver answers with UPDATE(since vv)
//!   2 UPDATE  payload = Loro update bytes (idempotent, any order)
//!   3 EPH     payload = EphemeralStore bytes (presence, drag previews; LWW by timestamp)
//!   4 RESYNC  ask the other side to send HELLO again (used after a broadcast lag)
//! Every peer re-broadcasts what it imports to its other connections, so a star (host +
//! guests) or any connected mesh converges.

use std::ffi::{CStr, c_char};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use iroh::endpoint::{Connection, RecvStream, SendStream, presets};
use iroh::protocol::{AcceptError, ProtocolHandler, Router};
use iroh::{Endpoint, RelayMode};
use iroh_tickets::{Ticket, endpoint::EndpointTicket};
use loro::awareness::EphemeralStore;
use loro::{
    ExportMode, LoroDoc, LoroMap, LoroMovableList, LoroTree, LoroValue, Subscription, TreeID,
    UndoManager, ValueOrContainer, VersionVector,
};
use tokio::sync::{broadcast, mpsc};

const ALPN: &[u8] = b"3daw/collab/0";
const K_HELLO: u8 = 1;
const K_UPDATE: u8 = 2;
const K_EPH: u8 = 3;
const K_RESYNC: u8 = 4;
const MAX_FRAME: usize = 64 << 20;

type Msg = (u64, u8, Arc<Vec<u8>>); // (origin connection id, kind, payload); origin 0 = local

struct Shared {
    doc: LoroDoc,
    eph: EphemeralStore,
    tx: broadcast::Sender<Msg>,
    changes: AtomicU64,
    conn_seq: AtomicU64,
    peers: AtomicU64,
    last_probe: Mutex<i64>,
    latencies_us: Mutex<Vec<f64>>,
}

impl std::fmt::Debug for Shared {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Shared")
    }
}

pub struct Session {
    rt: tokio::runtime::Runtime,
    sh: Arc<Shared>,
    router: Router,
    undo: Mutex<UndoManager>,
    local_seq: AtomicU64,
    _subs: Vec<Subscription>,
}

fn now_ns() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos() as i64
}

// ---------------------------------------------------------------- networking

#[derive(Debug, Clone)]
struct Handler(Arc<Shared>);

impl ProtocolHandler for Handler {
    async fn accept(&self, conn: Connection) -> Result<(), AcceptError> {
        let (send, recv) = conn.accept_bi().await?;
        run_conn(self.0.clone(), send, recv).await;
        conn.closed().await;
        Ok(())
    }
}

async fn write_frame(send: &mut SendStream, kind: u8, payload: &[u8]) -> anyhow::Result<()> {
    let mut hdr = [0u8; 5];
    hdr[0] = kind;
    hdr[1..].copy_from_slice(&(payload.len() as u32).to_be_bytes());
    send.write_all(&hdr).await?;
    send.write_all(payload).await?;
    Ok(())
}

async fn read_frame(recv: &mut RecvStream) -> anyhow::Result<(u8, Vec<u8>)> {
    let mut hdr = [0u8; 5];
    recv.read_exact(&mut hdr).await?;
    let len = u32::from_be_bytes(hdr[1..].try_into().unwrap()) as usize;
    anyhow::ensure!(len <= MAX_FRAME, "frame too large");
    let mut buf = vec![0u8; len];
    recv.read_exact(&mut buf).await?;
    Ok((hdr[0], buf))
}

async fn run_conn(sh: Arc<Shared>, mut send: SendStream, mut recv: RecvStream) {
    let id = sh.conn_seq.fetch_add(1, Ordering::Relaxed) + 1;
    sh.peers.fetch_add(1, Ordering::Relaxed);
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<(u8, Arc<Vec<u8>>)>();

    // Initial handshake: our version vector + full presence.
    let _ = out_tx.send((K_HELLO, Arc::new(sh.doc.oplog_vv().encode())));
    let _ = out_tx.send((K_EPH, Arc::new(sh.eph.encode_all())));

    // Broadcast -> this connection (skip what came from it).
    let mut brx = sh.tx.subscribe();
    let fwd_tx = out_tx.clone();
    let fwd = tokio::spawn(async move {
        loop {
            match brx.recv().await {
                Ok((origin, kind, p)) if origin != id => {
                    if fwd_tx.send((kind, p)).is_err() {
                        break;
                    }
                }
                Ok(_) => {}
                Err(broadcast::error::RecvError::Lagged(_)) => {
                    // We dropped frames for this peer: ask it for its vv and resend.
                    let _ = fwd_tx.send((K_RESYNC, Arc::new(Vec::new())));
                }
                Err(_) => break,
            }
        }
    });
    let writer = tokio::spawn(async move {
        while let Some((kind, p)) = out_rx.recv().await {
            if write_frame(&mut send, kind, &p).await.is_err() {
                break;
            }
        }
    });

    while let Ok((kind, payload)) = read_frame(&mut recv).await {
        match kind {
            K_HELLO => {
                if let Ok(vv) = VersionVector::decode(&payload) {
                    if let Ok(bytes) = sh.doc.export(ExportMode::updates(&vv)) {
                        let _ = out_tx.send((K_UPDATE, Arc::new(bytes)));
                    }
                }
            }
            K_RESYNC => {
                let _ = out_tx.send((K_HELLO, Arc::new(sh.doc.oplog_vv().encode())));
            }
            K_UPDATE => {
                if sh.doc.import(&payload).is_ok() {
                    sh.changes.fetch_add(1, Ordering::Release);
                    record_probe(&sh);
                    let _ = sh.tx.send((id, K_UPDATE, Arc::new(payload)));
                }
            }
            K_EPH => {
                if sh.eph.apply(&payload).is_ok() {
                    sh.changes.fetch_add(1, Ordering::Release);
                    let _ = sh.tx.send((id, K_EPH, Arc::new(payload)));
                }
            }
            _ => {}
        }
    }
    fwd.abort();
    writer.abort();
    sh.peers.fetch_sub(1, Ordering::Relaxed);
}

/// Latency probe: a peer writes `probe.t = wall-clock ns` and commits; every receiver records
/// (receive+import time - t). Valid only when both processes share a clock (same machine).
fn record_probe(sh: &Shared) {
    let probe = sh.doc.get_map("probe");
    if let Some(ValueOrContainer::Value(LoroValue::I64(t))) = probe.get("t") {
        let mut last = sh.last_probe.lock().unwrap();
        if *last != t {
            *last = t;
            sh.latencies_us.lock().unwrap().push((now_ns() - t) as f64 / 1000.0);
        }
    }
}

// ---------------------------------------------------------------- helpers

unsafe fn cstr<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        None
    } else {
        unsafe { CStr::from_ptr(p) }.to_str().ok()
    }
}

/// Copy `s` into `buf` (NUL-terminated if it fits). Returns the length needed (without NUL).
unsafe fn out_str(s: &str, buf: *mut c_char, cap: usize) -> i64 {
    if !buf.is_null() && cap > s.len() {
        unsafe {
            std::ptr::copy_nonoverlapping(s.as_ptr(), buf as *mut u8, s.len());
            *buf.add(s.len()) = 0;
        }
    }
    s.len() as i64
}

impl Session {
    fn tracks(&self) -> LoroMovableList {
        self.sh.doc.get_movable_list("tracks")
    }
    fn track(&self, id: &str) -> Option<LoroMap> {
        let list = self.tracks();
        (0..list.len()).find_map(|i| match list.get(i) {
            Some(ValueOrContainer::Container(loro::Container::Map(m))) => match m.get("id") {
                Some(ValueOrContainer::Value(LoroValue::String(s))) if s.as_str() == id => Some(m),
                _ => None,
            },
            _ => None,
        })
    }
    fn racks(&self) -> LoroTree {
        self.sh.doc.get_tree("racks")
    }
    fn new_id(&self, prefix: &str) -> String {
        let n = self.local_seq.fetch_add(1, Ordering::Relaxed);
        format!("{prefix}-{:x}-{n}", self.sh.doc.peer_id())
    }
    fn commit(&self, msg: &str) {
        self.sh.doc.set_next_commit_message(msg);
        self.sh.doc.commit();
    }
}

macro_rules! sess {
    ($p:expr) => {
        match unsafe { $p.as_ref() } {
            Some(s) => s,
            None => return -1,
        }
    };
}

// ---------------------------------------------------------------- C ABI

/// mode 0 = local-only (relays off, no address lookup: nothing leaves this machine's LAN);
/// mode 1 = iroh N0 preset (n0 DNS address lookup + n0 public relays).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_open(mode: u32) -> *mut Session {
    let rt = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(_) => return std::ptr::null_mut(),
    };
    let doc = LoroDoc::new();
    let mut undo = UndoManager::new(&doc);
    undo.set_merge_interval(0);
    undo.add_exclude_origin_prefix("sys:");
    let eph = EphemeralStore::new(30_000);
    let (tx, _) = broadcast::channel::<Msg>(4096);
    let sh = Arc::new(Shared {
        doc,
        eph,
        tx,
        changes: AtomicU64::new(0),
        conn_seq: AtomicU64::new(0),
        peers: AtomicU64::new(0),
        last_probe: Mutex::new(0),
        latencies_us: Mutex::new(Vec::new()),
    });
    let tx1 = sh.tx.clone();
    let s1 = sh.doc.subscribe_local_update(Box::new(move |b| {
        let _ = tx1.send((0, K_UPDATE, Arc::new(b.clone())));
        true
    }));
    let tx2 = sh.tx.clone();
    let s2 = sh.eph.subscribe_local_updates(Box::new(move |b| {
        let _ = tx2.send((0, K_EPH, Arc::new(b.clone())));
        true
    }));
    let router = rt.block_on(async {
        let ep = if mode == 1 {
            Endpoint::builder(presets::N0).alpns(vec![ALPN.to_vec()]).bind().await
        } else {
            Endpoint::builder(presets::Minimal)
                .relay_mode(RelayMode::Disabled)
                .alpns(vec![ALPN.to_vec()])
                .bind()
                .await
        };
        let ep = ep.ok()?;
        Some(Router::builder(ep).accept(ALPN, Handler(sh.clone())).spawn())
    });
    let Some(router) = router else { return std::ptr::null_mut() };
    Box::into_raw(Box::new(Session {
        rt,
        sh,
        router,
        undo: Mutex::new(undo),
        local_seq: AtomicU64::new(0),
        _subs: vec![s1, s2],
    }))
}

/// Writes a join ticket (endpoint id + addresses) into buf. Waits up to 5 s for addresses.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_ticket(s: *mut Session, buf: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    let ep = s.router.endpoint().clone();
    let addr = s.rt.block_on(async move {
        for _ in 0..50 {
            let a = ep.addr();
            if a.ip_addrs().next().is_some() || a.relay_urls().next().is_some() {
                return a;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        ep.addr()
    });
    let t = EndpointTicket::new(addr).encode_string();
    unsafe { out_str(&t, buf, cap) }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_join(s: *mut Session, ticket: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(t) = (unsafe { cstr(ticket) }) else { return -2 };
    let Ok(t) = EndpointTicket::decode_string(t.trim()) else { return -3 };
    let ep = s.router.endpoint().clone();
    let sh = s.sh.clone();
    let res: anyhow::Result<()> = s.rt.block_on(async move {
        let conn = ep.connect(t.endpoint_addr().clone(), ALPN).await?;
        let (send, recv) = conn.open_bi().await?;
        tokio::spawn(async move {
            run_conn(sh, send, recv).await;
            drop(conn);
        });
        Ok(())
    });
    if res.is_ok() { 0 } else { -4 }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_peer_count(s: *mut Session) -> i64 {
    sess!(s).sh.peers.load(Ordering::Relaxed) as i64
}

/// Monotonic counter bumped on every remote change; UIs poll it to know when to redraw.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_changes(s: *mut Session) -> i64 {
    sess!(s).sh.changes.load(Ordering::Acquire) as i64
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_set_project(s: *mut Session, key: *const c_char, value: f64) -> i64 {
    let s = sess!(s);
    let Some(k) = (unsafe { cstr(key) }) else { return -2 };
    let _ = s.sh.doc.get_map("project").insert(k, value);
    if k.starts_with("ready_") {
        s.sh.doc.set_next_commit_origin("sys:barrier");
    }
    s.commit("set project");
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_add_track(
    s: *mut Session,
    name: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i64 {
    let s = sess!(s);
    let name = unsafe { cstr(name) }.unwrap_or("Track");
    let id = s.new_id("t");
    let list = s.tracks();
    let Ok(m) = list.push_container(LoroMap::new()) else { return -5 };
    let _ = m.insert("id", id.as_str());
    let _ = m.insert("name", name);
    let mixer = m.ensure_mergeable_map("mixer").unwrap();
    let _ = mixer.insert("vol", 0.0f64); // dB
    let _ = mixer.insert("pan", 0.0f64);
    let _ = m.ensure_mergeable_map("clips");
    let _ = m.ensure_mergeable_map("automation");
    s.commit("add track");
    unsafe { out_str(&id, out, cap) }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_move_track(s: *mut Session, from: u32, to: u32) -> i64 {
    let s = sess!(s);
    if s.tracks().mov(from as usize, to as usize).is_err() {
        return -5;
    }
    s.commit("move track");
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_rename_track(s: *mut Session, track: *const c_char, name: *const c_char) -> i64 {
    let s = sess!(s);
    let (Some(t), Some(n)) = (unsafe { cstr(track) }, unsafe { cstr(name) }) else { return -2 };
    let Some(m) = s.track(t) else { return -6 };
    let _ = m.insert("name", n);
    s.commit("rename track");
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_add_clip(
    s: *mut Session,
    track: *const c_char,
    start_beats: f64,
    len_beats: f64,
    media: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i64 {
    let s = sess!(s);
    let Some(t) = (unsafe { cstr(track) }) else { return -2 };
    let Some(m) = s.track(t) else { return -6 };
    let clips = m.ensure_mergeable_map("clips").unwrap();
    let id = s.new_id("c");
    let c = clips.insert_container(&id, LoroMap::new()).unwrap();
    let _ = c.insert("start", start_beats);
    let _ = c.insert("len", len_beats);
    let _ = c.insert("media", unsafe { cstr(media) }.unwrap_or(""));
    s.commit("add clip");
    unsafe { out_str(&id, out, cap) }
}

/// Committed parameter change (knob released). Register semantics: last writer by Lamport
/// clock wins, ties broken by peer id; every peer resolves to the same value.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_set_param(
    s: *mut Session,
    track: *const c_char,
    param: *const c_char,
    v: f64,
) -> i64 {
    let s = sess!(s);
    let (Some(t), Some(p)) = (unsafe { cstr(track) }, unsafe { cstr(param) }) else { return -2 };
    let Some(m) = s.track(t) else { return -6 };
    let mixer = m.ensure_mergeable_map("mixer").unwrap();
    let _ = mixer.insert(p, v);
    s.commit("set param");
    0
}

/// Knob being dragged: ephemeral, not in history, not undoable. Key = param path; value
/// carries the dragging peer so UIs can show "Ana is moving this".
#[unsafe(no_mangle)]
pub extern "C" fn c3d_preview_param(
    s: *mut Session,
    track: *const c_char,
    param: *const c_char,
    v: f64,
    user: *const c_char,
) -> i64 {
    let s = sess!(s);
    let (Some(t), Some(p)) = (unsafe { cstr(track) }, unsafe { cstr(param) }) else { return -2 };
    let key = format!("drag/{t}/{p}");
    if v.is_nan() {
        s.sh.eph.delete(&key);
    } else {
        let mut m = std::collections::HashMap::new();
        m.insert("v".to_string(), LoroValue::from(v));
        m.insert("user".to_string(), LoroValue::from(unsafe { cstr(user) }.unwrap_or("?")));
        s.sh.eph.set(&key, m);
    }
    0
}

/// Automation point. Points live in a map keyed by point id (not a list): concurrent inserts
/// never collide, order is by `t` at read time.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_add_automation_point(
    s: *mut Session,
    track: *const c_char,
    param: *const c_char,
    t_beats: f64,
    v: f64,
) -> i64 {
    let s = sess!(s);
    let (Some(t), Some(p)) = (unsafe { cstr(track) }, unsafe { cstr(param) }) else { return -2 };
    let Some(m) = s.track(t) else { return -6 };
    let auto = m.ensure_mergeable_map("automation").unwrap();
    let lane = auto.ensure_mergeable_map(p).unwrap();
    let id = s.new_id("a");
    let pt = lane.insert_container(&id, LoroMap::new()).unwrap();
    let _ = pt.insert("t", t_beats);
    let _ = pt.insert("v", v);
    s.commit("add automation point");
    0
}

/// Device in a rack tree. `parent` = NULL/"" for a top-level device on `track`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_add_device(
    s: *mut Session,
    track: *const c_char,
    parent: *const c_char,
    kind: *const c_char,
    out: *mut c_char,
    cap: usize,
) -> i64 {
    let s = sess!(s);
    let tree = s.racks();
    let parent = match unsafe { cstr(parent) } {
        Some(p) if !p.is_empty() => match TreeID::try_from(p) {
            Ok(id) => Some(id),
            Err(_) => return -2,
        },
        _ => None,
    };
    let Ok(id) = tree.create(parent) else { return -5 };
    let meta = tree.get_meta(id).unwrap();
    let _ = meta.insert("track", unsafe { cstr(track) }.unwrap_or(""));
    let _ = meta.insert("kind", unsafe { cstr(kind) }.unwrap_or("device"));
    s.commit("add device");
    unsafe { out_str(&id.to_string(), out, cap) }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_move_device(s: *mut Session, dev: *const c_char, parent: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(Ok(target)) = (unsafe { cstr(dev) }).map(TreeID::try_from) else { return -2 };
    let parent = match unsafe { cstr(parent) } {
        Some(p) if !p.is_empty() => match TreeID::try_from(p) {
            Ok(id) => Some(id),
            Err(_) => return -2,
        },
        _ => None,
    };
    if s.racks().mov(target, parent).is_err() {
        return -5; // e.g. would create a cycle locally
    }
    s.commit("move device");
    0
}

/// Presence: cursor/selection/view as a small JSON string under "presence/<user>".
#[unsafe(no_mangle)]
pub extern "C" fn c3d_set_presence(s: *mut Session, user: *const c_char, json: *const c_char) -> i64 {
    let s = sess!(s);
    let (Some(u), Some(j)) = (unsafe { cstr(user) }, unsafe { cstr(json) }) else { return -2 };
    s.sh.eph.set(&format!("presence/{u}"), j);
    0
}

/// Undo this peer's last committed change only (never another user's). 1 = undone, 0 = nothing.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_undo(s: *mut Session) -> i64 {
    let s = sess!(s);
    match s.undo.lock().unwrap().undo() {
        Ok(true) => 1,
        Ok(false) => 0,
        Err(_) => -5,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_redo(s: *mut Session) -> i64 {
    let s = sess!(s);
    match s.undo.lock().unwrap().redo() {
        Ok(true) => 1,
        Ok(false) => 0,
        Err(_) => -5,
    }
}

/// Write probe.t = now (ns) and commit; remote peers record the arrival delay.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_probe(s: *mut Session) -> i64 {
    let s = sess!(s);
    let _ = s.sh.doc.get_map("probe").insert("t", now_ns());
    s.sh.doc.set_next_commit_origin("sys:probe");
    s.commit("probe");
    0
}

/// out[0]=count, out[1]=p50 µs, out[2]=p99 µs, out[3]=max µs.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_latency_stats(s: *mut Session, out: *mut f64) -> i64 {
    let s = sess!(s);
    let mut v = s.sh.latencies_us.lock().unwrap().clone();
    v.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let q = |p: f64| if v.is_empty() { 0.0 } else { v[((v.len() - 1) as f64 * p) as usize] };
    if !out.is_null() {
        unsafe {
            *out = v.len() as f64;
            *out.add(1) = q(0.5);
            *out.add(2) = q(0.99);
            *out.add(3) = q(1.0);
        }
    }
    v.len() as i64
}

/// Canonical (sorted-key) JSON of the document; with `with_eph` != 0 also the presence store.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_state_json(s: *mut Session, with_eph: u32, buf: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    let mut doc = serde_json::to_value(s.sh.doc.get_deep_value()).unwrap_or_default();
    if let Some(o) = doc.as_object_mut() {
        o.remove("probe");
    }
    let mut root = serde_json::json!({ "doc": doc, "racks_tree": racks_shape(&s.racks()) });
    if with_eph != 0 {
        let eph: std::collections::BTreeMap<String, LoroValue> =
            s.sh.eph.get_all_states().into_iter().collect();
        root["eph"] = serde_json::to_value(eph).unwrap_or_default();
    }
    let out = serde_json::to_string(&root).unwrap_or_default();
    unsafe { out_str(&out, buf, cap) }
}

/// Tree shape as nested {id: {kind, children}} sorted by id, for convergence checks.
fn racks_shape(tree: &LoroTree) -> serde_json::Value {
    fn node(tree: &LoroTree, id: TreeID) -> serde_json::Value {
        let kind = tree
            .get_meta(id)
            .ok()
            .and_then(|m| m.get("kind"))
            .and_then(|v| v.into_value().ok())
            .map(|v| serde_json::to_value(v).unwrap_or_default())
            .unwrap_or_default();
        let mut kids = serde_json::Map::new();
        for c in tree.children(id).unwrap_or_default() {
            kids.insert(c.to_string(), node(tree, c));
        }
        serde_json::json!({ "kind": kind, "children": kids })
    }
    let mut m = serde_json::Map::new();
    for r in tree.roots() {
        m.insert(r.to_string(), node(tree, r));
    }
    serde_json::Value::Object(m)
}

/// Size of a full snapshot (history included) in bytes, for the report.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_snapshot_size(s: *mut Session) -> i64 {
    let s = sess!(s);
    s.sh.doc.export(ExportMode::Snapshot).map(|b| b.len() as i64).unwrap_or(-5)
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_close(s: *mut Session) {
    if s.is_null() {
        return;
    }
    let s = unsafe { Box::from_raw(s) };
    let Session { rt, router, .. } = *s;
    rt.block_on(async move {
        let _ = tokio::time::timeout(Duration::from_secs(2), router.shutdown()).await;
    });
    rt.shutdown_timeout(Duration::from_millis(200));
}

/// Read a numeric project field; NaN if missing.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_get_project(s: *mut Session, key: *const c_char) -> f64 {
    let Some(s) = (unsafe { s.as_ref() }) else { return f64::NAN };
    let Some(k) = (unsafe { cstr(key) }) else { return f64::NAN };
    match s.sh.doc.get_map("project").get(k) {
        Some(ValueOrContainer::Value(LoroValue::Double(v))) => v,
        _ => f64::NAN,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_track_count(s: *mut Session) -> i64 {
    sess!(s).tracks().len() as i64
}

/// Id of the track at `index` (current order).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_track_id(s: *mut Session, index: u32, out: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    match s.tracks().get(index as usize) {
        Some(ValueOrContainer::Container(loro::Container::Map(m))) => match m.get("id") {
            Some(ValueOrContainer::Value(LoroValue::String(id))) => unsafe { out_str(&id, out, cap) },
            _ => -6,
        },
        _ => -6,
    }
}

/// Id of the `index`-th device of the whole rack forest, sorted by id (stable across peers).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_device_id(s: *mut Session, index: u32, out: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    let mut ids: Vec<String> = s.racks().nodes().iter().map(|n| n.to_string()).collect();
    ids.sort();
    match ids.get(index as usize) {
        Some(id) => unsafe { out_str(id, out, cap) },
        None => -6,
    }
}

/// JSON of one ephemeral key (presence or drag preview), "" if absent.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_eph_get_json(s: *mut Session, key: *const c_char, out: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    let Some(k) = (unsafe { cstr(key) }) else { return -2 };
    let j = s.sh.eph.get(k).map(|v| serde_json::to_string(&v).unwrap_or_default()).unwrap_or_default();
    unsafe { out_str(&j, out, cap) }
}
