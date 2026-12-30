//! libcollab: the 3DAW collaboration core (D37, D38, R6).
//!
//! One `Session` = one Loro document (the project), one Loro `EphemeralStore` (presence, knob
//! drags), one iroh endpoint with two protocols (`3daw/collab/1` sync, `iroh-blobs` media) and one
//! iroh-blobs file store. Zig drives it through the `c3d_*` C ABI (`include/collab.h`). All
//! networking runs on a private tokio runtime, never on the caller's thread.
//!
//! The library is schema-light: Zig turns `core.Command`s into generic map sets and list orders
//! (the op batch below) and rebuilds `core.Project` from a dump. Rust only knows the entity kinds
//! and the order-list naming so it can dump a consistent snapshot under one lock.
//!
//! ## Document layout (R6 M1–M6)
//! - `project`              map: LWW scalars (name, tempo_bpm, view_mode, …)
//! - `idx:<kind>`           map: entity id -> true   (kind = track | clip | device | lane | media)
//! - `<kind>:<id>`          map: one entity, flat LWW fields (`eq3.gain_db`, `shape.pts`, …), `del`
//! - `order:tracks`         movable list of track ids
//! - `order:scenes`         movable list of scene ids (Session view, D75)
//! - `order:<kind>s:<tid>`  movable list of clip / device / lane ids inside track `tid`
//!
//! ## Op batch (Zig -> Rust), applied as one commit = one undo step
//! `'S' str map, str key, value` set a key · `'O' str list, u32 n, n * str` reorder a list so the
//! given ids appear in this order (missing ids inserted, others left in place, minimal moves).
//! str = u32 LE length + UTF-8. value = tag u8: 0 null, 1 false, 2 true, 3 i64 LE, 4 f64 LE,
//! 5 str, 6 bytes (u32 LE length + bytes).
//!
//! ## Dump (Rust -> Zig)
//! `'M' str name, u32 n, n * (str key, value)` one map · `'L' str name, u32 n, n * str` one list.
//!
//! ## Wire (ALPN `3daw/collab/1`), one bi-stream per peer pair, frames `[kind u8][len u32 BE][..]`
//! AUTH (dialer, first frame) = blake3_keyed(secret, "3daw-join-v1" ‖ project ‖ dialer ‖ acceptor)
//! AUTH_OK (acceptor) = same MAC with the ids swapped; AUTH_FAIL closes. Only then HELLO (version
//! vector), UPDATE (Loro bytes), EPH (presence bytes), RESYNC. Every peer re-broadcasts what it
//! imports. The blobs ALPN only serves endpoints that passed AUTH (either direction).
//!
//! ## Versions (R32, docs/SPEC.md §9 "Compatibility")
//! Right after AUTH both sides send CAPS (kind 6) and wait for the other's CAPS before anything
//! else: "3DCP", u16 proto_min, u16 proto_max, u16 compat epoch, [32] schema id (BLAKE3 of our
//! declared rules), str version, str build, u32 n + n str capabilities; later fields are appended
//! and readers ignore trailing bytes. Peers whose protocol ranges overlap and whose epochs match
//! go on (whatever their schemas: the document carries each build's declared rules, validate.rs);
//! otherwise both send REFUSE (kind 7) and close. A peer whose first frame after AUTH is not CAPS
//! is a build from before this handshake: nothing of ours is imported or sent, except (to an old
//! guest) a one-off notice document asking them to update 3DAW, then the link closes.

mod validate;

use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, c_char};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use iroh::endpoint::{Connection, RecvStream, SendStream, presets};
use iroh::protocol::{AcceptError, ProtocolHandler, Router};
use iroh::{Endpoint, EndpointAddr, EndpointId, RelayMode, SecretKey};
use iroh_blobs::api::blobs::{AddPathOptions, ImportMode};
use iroh_blobs::api::downloader::{DownloadProgressItem, Downloader};
use iroh_blobs::store::fs::FsStore;
use iroh_blobs::{BlobFormat, BlobsProtocol, Hash};
use iroh_tickets::{Ticket, endpoint::EndpointTicket};
use loro::awareness::EphemeralStore;
use loro::{ContainerID, ExportMode, LoroDoc, LoroMap, LoroMovableList, LoroValue, Subscription, UndoManager, ValueOrContainer, VersionVector};
use n0_future::StreamExt;
use tokio::sync::{broadcast, mpsc};

const ALPN: &[u8] = b"3daw/collab/1";
const K_HELLO: u8 = 1;
const K_UPDATE: u8 = 2;
const K_EPH: u8 = 3;
const K_RESYNC: u8 = 4;
/// Receiver -> sender after an import: the receiver's version vector (offline queue, polish §4).
const K_ACK: u8 = 5;
/// Version handshake (R32): both sides, right after AUTH, before HELLO.
const K_CAPS: u8 = 6;
/// The sender cannot work with the receiver's version: u8 refusal kind, str version. Then close.
const K_REFUSE: u8 = 7;
const K_AUTH: u8 = 0x10;
const K_AUTH_OK: u8 = 0x11;
const K_AUTH_FAIL: u8 = 0x12;
const MAX_FRAME: usize = 256 << 20;
const KINDS: [&str; 24] = ["track", "clip", "device", "lane", "media", "auto_lane", "auto_point", "modulator", "route", "warp_marker", "blob", "midi_clip", "note", "source", "playlist", "gain_point", "scene", "tune_note", "zone", "pad", "transient", "locator", "block", "fx_clip"];
const SUBS: [&str; 18] = ["clips", "devices", "lanes", "auto_lanes", "auto_points", "modulators", "routes", "midi_clips", "notes", "warp_markers", "playlists", "gain_points", "tune_notes", "zones", "pads", "transients", "blocks", "fx_clips"];

pub const E_ARG: i64 = -2;
pub const E_TICKET: i64 = -3;
pub const E_CONNECT: i64 = -4;
pub const E_LORO: i64 = -5;
pub const E_REJECTED: i64 = -10;
pub const E_TIMEOUT: i64 = -11;
pub const E_IO: i64 = -12;
/// The host runs a 3DAW from before the version handshake.
pub const E_PEER_OLD: i64 = -13;
/// The host's protocol or compatibility epoch does not overlap ours (see `c3d_refusals`).
pub const E_INCOMPATIBLE: i64 = -14;

/// Wire protocol range this build speaks, and the compatibility epoch. Bump PROTO_MAX for a new
/// frame or handshake rule (keep PROTO_MIN while older ones still work); bump the epoch only when
/// an existing field keeps its shape but changes meaning, which no rule can detect (SPEC §9).
pub const PROTO_MIN: u16 = 1;
pub const PROTO_MAX: u16 = 1;
pub const COMPAT_EPOCH: u16 = 1;
const CAPS_MAGIC: &[u8; 4] = b"3DCP";
/// What this build can do, sent in CAPS (informational; a newer build may require some).
const CAPABILITIES: [&str; 3] = ["schema-decl", "keep-unknown", "placeholders"];

/// Refusal kinds (`c3d_refusals`).
pub const R_PRE_HANDSHAKE: u8 = 1;
pub const R_PEER_OLDER: u8 = 2;
pub const R_PEER_NEWER: u8 = 3;

type Msg = (u64, u8, Arc<Vec<u8>>); // (origin connection id, kind, payload); origin 0 = local

#[derive(Clone, Copy)]
struct Auth {
    project: [u8; 16],
    secret: [u8; 32],
}

#[derive(Clone, Copy, Default)]
struct Fetch {
    done: u64,
    total: u64,
    state: i32, // 1 running, 2 done, -1 failed
}

struct Shared {
    doc: LoroDoc,
    eph: EphemeralStore,
    tx: broadcast::Sender<Msg>,
    /// Bumped on every document change (local commit, import, undo): the Zig revision counter.
    version: AtomicU64,
    eph_version: AtomicU64,
    conn_seq: AtomicU64,
    peers: AtomicU64,
    /// Serialises local batches, imports and undo so a batch is one commit.
    edit: Mutex<()>,
    auth: Mutex<Option<Auth>>,
    authed: Mutex<HashSet<EndpointId>>,
    me: OnceLock<EndpointId>,
    updates_in: AtomicU64,
    fetches: Mutex<HashMap<[u8; 32], Fetch>>,
    /// Mirror of `doc` used to try remote updates before they reach `doc` (validate.rs).
    shadow: Mutex<LoroDoc>,
    seen: Mutex<validate::Seen>,
    rules: Mutex<Option<validate::Rules>>,
    rejected: AtomicU64,
    last_reject: Mutex<String>,
    conns: Mutex<HashMap<EndpointId, Connection>>,
    /// Latest version vector each live connection confirmed (HELLO or ACK), by connection id.
    acked: Mutex<HashMap<u64, VersionVector>>,
    /// A guest's host: redialled by the link supervisor after a drop.
    target: Mutex<Option<(EndpointAddr, Auth)>>,
    /// LINK_* below.
    link: AtomicI64,
    reconnects: AtomicU64,
    /// Working offline on purpose: no dialling, incoming links refused, live links closed.
    offline: AtomicBool,
    supervising: AtomicBool,
    /// Live media-serving connections (closed when going offline, like a dropped network).
    blob_conns: Mutex<Vec<Connection>>,
    /// Union of every build's declared rules found in the document (validate.rs).
    declared: Mutex<validate::Rules>,
    /// Our own app version / build id / capabilities for CAPS (`c3d_set_caps`).
    local_caps: Mutex<LocalCaps>,
    /// CAPS of each live connection's peer.
    peer_caps: Mutex<HashMap<EndpointId, PeerCaps>>,
    /// Peers we could not work with (newest last, capped).
    refusals: Mutex<Vec<Refusal>>,
}

#[derive(Clone)]
struct LocalCaps {
    version: String,
    build: String,
    proto_min: u16,
    proto_max: u16,
    epoch: u16,
    /// Tests: behave like a build from before the handshake (no CAPS, no declaration).
    legacy: bool,
}

impl Default for LocalCaps {
    fn default() -> Self {
        LocalCaps { version: "dev".into(), build: String::new(), proto_min: PROTO_MIN, proto_max: PROTO_MAX, epoch: COMPAT_EPOCH, legacy: false }
    }
}

#[derive(Clone, Default, Debug)]
pub struct PeerCaps {
    proto_min: u16,
    proto_max: u16,
    epoch: u16,
    schema: [u8; 32],
    version: String,
    build: String,
    caps: Vec<String>,
}

#[derive(Clone)]
struct Refusal {
    peer: [u8; 32],
    kind: u8,
    version: String,
    at_ms: i64,
}

pub const LINK_NONE: i64 = 0;
pub const LINK_UP: i64 = 1;
pub const LINK_RECONNECTING: i64 = 2;
pub const LINK_OFFLINE: i64 = 3;

impl std::fmt::Debug for Shared {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Shared")
    }
}

pub struct Session {
    rt: tokio::runtime::Runtime,
    sh: Arc<Shared>,
    router: Option<Router>,
    store: FsStore,
    downloader: Downloader,
    undo: Mutex<HashMap<String, UndoManager>>,
    eph_last: Mutex<HashMap<String, i64>>,
    _subs: Vec<Subscription>,
}

fn now_ns() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos() as i64
}

fn mac(a: &Auth, from: &EndpointId, to: &EndpointId) -> [u8; 32] {
    let mut h = blake3::Hasher::new_keyed(&a.secret);
    h.update(b"3daw-join-v1");
    h.update(&a.project);
    h.update(from.as_bytes());
    h.update(to.as_bytes());
    *h.finalize().as_bytes()
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

// ---------------------------------------------------------------- networking

#[derive(Debug, Clone)]
struct Handler(Arc<Shared>);

impl ProtocolHandler for Handler {
    async fn accept(&self, conn: Connection) -> Result<(), AcceptError> {
        let (mut send, mut recv) = conn.accept_bi().await?;
        let remote = conn.remote_id();
        let sh = self.0.clone();
        if sh.offline.load(Ordering::Acquire) {
            conn.close(3u32.into(), b"offline");
            return Ok(());
        }
        // Acceptor side of the join-secret handshake.
        let ok = match read_frame(&mut recv).await {
            Ok((K_AUTH, payload)) => {
                let auth = *sh.auth.lock().unwrap();
                match (auth, sh.me.get()) {
                    (Some(a), Some(me)) if ct_eq(&payload, &mac(&a, &remote, me)) => {
                        let _ = write_frame(&mut send, K_AUTH_OK, &mac(&a, me, &remote)).await;
                        true
                    }
                    _ => false,
                }
            }
            _ => false,
        };
        if !ok {
            let _ = write_frame(&mut send, K_AUTH_FAIL, &[]).await;
            let _ = send.finish();
            tokio::time::sleep(Duration::from_millis(100)).await;
            conn.close(1u32.into(), b"auth");
            return Ok(());
        }
        match handshake(&sh, &mut send, &mut recv, &remote).await {
            Hs::Ok => {}
            Hs::Old => {
                // A guest from before the handshake (R32). It already sent HELLO: answer with a
                // notice document only (its title and chat ask to update), never our project.
                let _ = write_frame(&mut send, K_UPDATE, &old_peer_notice()).await;
                let _ = send.finish();
                tokio::time::sleep(Duration::from_millis(800)).await;
                conn.close(4u32.into(), b"update 3DAW");
                return Ok(());
            }
            Hs::Refused | Hs::Io => {
                let _ = send.finish();
                tokio::time::sleep(Duration::from_millis(200)).await;
                conn.close(4u32.into(), b"version");
                return Ok(());
            }
        }
        sh.authed.lock().unwrap().insert(remote);
        sh.conns.lock().unwrap().insert(remote, conn.clone());
        run_conn(sh.clone(), send, recv).await;
        forget_conn(&sh, &remote);
        conn.closed().await;
        Ok(())
    }
}

// ---------------------------------------------------------------- versions (R32)

enum Hs {
    Ok,
    /// The peer's first frame was not CAPS: a build from before the handshake.
    Old,
    Refused,
    Io,
}

fn caps_payload(sh: &Shared) -> Vec<u8> {
    let lc = sh.local_caps.lock().unwrap().clone();
    let mut o = CAPS_MAGIC.to_vec();
    o.extend_from_slice(&lc.proto_min.to_le_bytes());
    o.extend_from_slice(&lc.proto_max.to_le_bytes());
    o.extend_from_slice(&lc.epoch.to_le_bytes());
    o.extend_from_slice(&schema_id(sh));
    put_str(&mut o, &lc.version);
    put_str(&mut o, &lc.build);
    put_u32(&mut o, CAPABILITIES.len() as u32);
    for c in CAPABILITIES {
        put_str(&mut o, c);
    }
    o
}

fn parse_caps(b: &[u8]) -> Option<PeerCaps> {
    if b.get(0..4)? != CAPS_MAGIC {
        return None;
    }
    let mut r = Rd { b, p: 4 };
    let u16_ = |r: &mut Rd| -> Option<u16> { Some(u16::from_le_bytes(r.take(2)?.try_into().ok()?)) };
    let mut pc = PeerCaps { proto_min: u16_(&mut r)?, proto_max: u16_(&mut r)?, epoch: u16_(&mut r)?, ..Default::default() };
    pc.schema.copy_from_slice(r.take(32)?);
    pc.version = r.str()?.to_string();
    pc.build = r.str()?.to_string();
    for _ in 0..r.u32()?.min(256) {
        pc.caps.push(r.str()?.to_string());
    }
    Some(pc) // fields appended by newer builds are ignored
}

/// 0 = we can work together, else the refusal kind (seen from our side).
fn gate(lc: &LocalCaps, pc: &PeerCaps) -> u8 {
    if pc.epoch != lc.epoch {
        return if pc.epoch < lc.epoch { R_PEER_OLDER } else { R_PEER_NEWER };
    }
    if pc.proto_max < lc.proto_min {
        return R_PEER_OLDER;
    }
    if pc.proto_min > lc.proto_max {
        return R_PEER_NEWER;
    }
    0
}

fn schema_id(sh: &Shared) -> [u8; 32] {
    match &*sh.rules.lock().unwrap() {
        Some(r) => *blake3::hash(&r.encode_decl()).as_bytes(),
        None => [0; 32],
    }
}

fn refuse(sh: &Shared, peer: &EndpointId, kind: u8, version: &str) {
    let mut v = sh.refusals.lock().unwrap();
    if v.len() >= 64 {
        v.remove(0);
    }
    v.push(Refusal { peer: *peer.as_bytes(), kind, version: version.to_string(), at_ms: now_ns() / 1_000_000 });
}

/// Exchange CAPS (both sides send first, then read). Nothing else is sent or imported before it
/// passes. A pre-handshake peer is recognised by any other first frame.
async fn handshake(sh: &Shared, send: &mut SendStream, recv: &mut RecvStream, remote: &EndpointId) -> Hs {
    let lc = sh.local_caps.lock().unwrap().clone();
    if lc.legacy {
        return Hs::Ok; // a pre-handshake build: straight to HELLO
    }
    if write_frame(send, K_CAPS, &caps_payload(sh)).await.is_err() {
        return Hs::Io;
    }
    match tokio::time::timeout(Duration::from_secs(10), read_frame(recv)).await {
        Ok(Ok((K_CAPS, p))) => match parse_caps(&p) {
            Some(pc) => {
                let r = gate(&lc, &pc);
                if r != 0 {
                    let mut why = vec![r];
                    put_str(&mut why, &lc.version);
                    let _ = write_frame(send, K_REFUSE, &why).await;
                    refuse(sh, remote, r, &pc.version);
                    return Hs::Refused;
                }
                sh.peer_caps.lock().unwrap().insert(*remote, pc);
                Hs::Ok
            }
            None => {
                refuse(sh, remote, R_PEER_NEWER, "");
                Hs::Refused
            }
        },
        Ok(Ok(_)) => {
            refuse(sh, remote, R_PRE_HANDSHAKE, "");
            Hs::Old
        }
        _ => Hs::Io,
    }
}

/// What a pre-handshake guest receives instead of the project: a document of its own (fixed peer
/// id, so every redial sends the same ops) whose title and one chat message ask to update. It
/// passes the old build's validation, so its join "succeeds" and the message shows.
fn old_peer_notice() -> Vec<u8> {
    let d = LoroDoc::new();
    let _ = d.set_peer_id(0x3da0_5eed_0000_0001);
    d.set_record_timestamp(false);
    let _ = d.get_map("project").insert("name", "Update 3DAW to join");
    let id = "3221225473";
    let _ = d.get_map("idx:chat").insert(id, true);
    let c = d.get_map(format!("chat:{id}").as_str());
    let _ = c.insert("user", "3daw");
    let _ = c.insert("name", "3DAW");
    let _ = c.insert("ts", 0i64);
    let _ = c.insert("text", "This session runs a newer 3DAW. Your version cannot join it safely, so nothing was shared. Update 3DAW to the latest version, then join again.");
    d.commit();
    d.export(ExportMode::all_updates()).unwrap_or_default()
}

/// Write our declared rules into the document once (`schema:<id>`, `idx:schema`), so every peer
/// that receives our data also knows how to check it. Origin `sys:schema` (never undone).
fn declare(sh: &Shared) {
    if sh.local_caps.lock().unwrap().legacy {
        return;
    }
    let blob = match &*sh.rules.lock().unwrap() {
        Some(r) => r.encode_decl(),
        None => return,
    };
    let id: String = blake3::hash(&blob).as_bytes().iter().map(|b| format!("{b:02x}")).collect();
    let _g = sh.edit.lock().unwrap();
    if sh.doc.get_map("idx:schema").get(&id).is_some() {
        return;
    }
    let lc = sh.local_caps.lock().unwrap().clone();
    let m = sh.doc.get_map(format!("schema:{id}").as_str());
    let _ = m.insert("rules", blob);
    let _ = m.insert("version", lc.version.chars().take(64).collect::<String>());
    let _ = m.insert("build", lc.build.chars().take(128).collect::<String>());
    let _ = sh.doc.get_map("idx:schema").insert(&id, true);
    sh.doc.set_next_commit_origin("sys:schema");
    sh.doc.commit();
    sh.version.fetch_add(1, Ordering::Release);
}

/// Blobs are served only to endpoints that passed the collab handshake.
#[derive(Debug, Clone)]
struct GatedBlobs(Arc<Shared>, BlobsProtocol);

impl ProtocolHandler for GatedBlobs {
    async fn accept(&self, conn: Connection) -> Result<(), AcceptError> {
        if self.0.offline.load(Ordering::Acquire) || !self.0.authed.lock().unwrap().contains(&conn.remote_id()) {
            conn.close(2u32.into(), b"not authenticated");
            return Ok(());
        }
        self.0.blob_conns.lock().unwrap().push(conn.clone());
        let id = conn.stable_id();
        let r = self.1.accept(conn).await;
        self.0.blob_conns.lock().unwrap().retain(|c| c.stable_id() != id);
        r
    }
    async fn shutdown(&self) {
        self.1.shutdown().await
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

fn json_span(d: &LoroDoc, from: &VersionVector, to: &VersionVector) -> Vec<loro::JsonChange> {
    d.export_json_updates_without_peer_compression(from, to).map(|j| j.changes).unwrap_or_default()
}

/// Import remote bytes. Untrusted bytes go through the shadow doc first and every new op is
/// validated (validate.rs). A failing update is counted, but still merged: Loro changes are
/// causally chained, so dropping one would strand every later change from that peer (they would
/// wait for it forever). Instead the bad ops are neutralised right after the merge by local
/// `sys:repair` ops (`repair`): each bad key gets its previous value back (or is deleted), an
/// entity created by the bad update is tombstoned, order lists lose their non-id items and unknown
/// root containers are hidden. The repair is an ordinary change, so it reaches every peer and is
/// outside every user's undo. Bytes Loro cannot import at all are still dropped (false).
fn import_remote(sh: &Shared, payload: &[u8], trusted: bool) -> bool {
    import_remote_with(sh, payload, trusted, true)
}

/// `repair_ok = false` (a joiner catching up, R32): offences are counted but never repaired, so
/// joining can never write (and broadcast) a deletion. The Zig side ignores values it cannot read.
fn import_remote_with(sh: &Shared, payload: &[u8], trusted: bool, repair_ok: bool) -> bool {
    let _g = sh.edit.lock().unwrap();
    let offences = {
        let mut shadow = sh.shadow.lock().unwrap();
        let before = shadow.oplog_vv();
        match shadow.import_with(payload, "remote") {
            Err(e) => {
                sh.rejected.fetch_add(1, Ordering::Release);
                *sh.last_reject.lock().unwrap() = format!("import: {e}");
                *shadow = sh.doc.fork();
                return false;
            }
            Ok(_) => {
                let changes = json_span(&shadow, &before, &shadow.oplog_vv());
                let mut seen = sh.seen.lock().unwrap();
                let mut got = validate::collect(&changes);
                let decls = std::mem::take(&mut got.decls);
                seen.merge(got);
                let own = sh.rules.lock().unwrap();
                let mut declared = sh.declared.lock().unwrap();
                for d in &decls {
                    declared.merge(d);
                }
                match (&*own, trusted) {
                    (Some(r), false) => {
                        let cx = validate::Ctx { own: r, decl: &declared, seen: &seen };
                        let (offs, why) = validate::offences(&cx, &changes);
                        if !offs.is_empty() {
                            sh.rejected.fetch_add(1, Ordering::Release);
                            *sh.last_reject.lock().unwrap() = why;
                        }
                        offs
                    }
                    _ => Vec::new(),
                }
            }
        }
    };
    let pre = (!offences.is_empty()).then(|| sh.doc.fork());
    let before = sh.doc.oplog_vv();
    if sh.doc.import_with(payload, "remote").is_err() {
        *sh.shadow.lock().unwrap() = sh.doc.fork();
        return false;
    }
    if let Some(pre) = pre {
        if repair_ok {
            repair(sh, &pre, &offences);
        }
    }
    if sh.doc.oplog_vv() != before {
        sh.version.fetch_add(1, Ordering::Release);
    }
    true
}

fn plain(v: Option<ValueOrContainer>) -> Option<LoroValue> {
    match v {
        Some(ValueOrContainer::Value(v)) => Some(v),
        Some(_) => Some(LoroValue::Container(ContainerID::new_root("nested", loro::ContainerType::Map))),
        None => None,
    }
}

/// Undo the effect of rejected ops on the merged doc (see `import_remote`). `pre` = the doc
/// before the merge. Only touches what is still invalid now (a concurrent valid write may already
/// have won). Commits with origin `sys:repair`; the local-update subscription broadcasts it and
/// keeps the shadow in step.
fn repair(sh: &Shared, pre: &LoroDoc, offences: &[validate::Offence]) {
    use validate::Offence;
    let seen = sh.seen.lock().unwrap();
    let rules_g = sh.rules.lock().unwrap();
    let Some(rules) = rules_g.as_ref() else { return };
    let declared = sh.declared.lock().unwrap();
    let cx = validate::Ctx { own: rules, decl: &declared, seen: &seen };
    let rules = &cx;
    let doc = &sh.doc;
    let mut done: HashSet<String> = HashSet::new();
    for o in offences {
        match o {
            Offence::Map { name, key } => {
                if !done.insert(format!("{name}\u{1f}{key}")) {
                    continue;
                }
                if !validate::is_known_map(rules, name) {
                    // unknown root map: hide it
                    doc.delete_root_container(ContainerID::new_root(name, loro::ContainerType::Map));
                    continue;
                }
                let m = doc.get_map(name.as_str());
                let Some((kind, id)) = validate::entity_kind(rules, name) else {
                    // project or idx map: restore the key or drop it
                    restore_key(rules, pre, &m, name, key);
                    continue;
                };
                restore_key(rules, pre, &m, name, key);
                // an entity the bad update created is removed as a whole
                let idx = format!("idx:{kind}");
                let existed = pre.get_map(idx.as_str()).get(&id).is_some();
                if !existed && doc.get_map(idx.as_str()).get(&id).is_some() {
                    let _ = m.insert("del", true);
                }
            }
            Offence::List { name } => {
                if !done.insert(name.clone()) {
                    continue;
                }
                if !validate::is_order_list(rules, name) {
                    doc.delete_root_container(ContainerID::new_root(name, loro::ContainerType::MovableList));
                    continue;
                }
                let l = doc.get_movable_list(name.as_str());
                for i in (0..l.len()).rev() {
                    let ok = matches!(l.get(i), Some(ValueOrContainer::Value(ref v)) if validate::is_id_value(v));
                    if !ok {
                        let _ = l.delete(i, 1);
                    }
                }
            }
            Offence::Other { name, ty } => {
                if done.insert(name.clone()) {
                    doc.delete_root_container(ContainerID::new_root(name, *ty));
                }
            }
            Offence::Nested => {}
        }
    }
    drop(declared);
    drop(rules_g);
    drop(seen);
    doc.set_next_commit_origin("sys:repair");
    doc.commit();
}

fn restore_key(cx: &validate::Ctx, pre: &LoroDoc, m: &LoroMap, name: &str, key: &str) {
    if let Some(now) = plain(m.get(key)) {
        if validate::map_value_ok(cx, name, key, &now) {
            return;
        }
    } else {
        return; // already gone
    }
    match plain(pre.get_map(name).get(key)) {
        Some(prev) if validate::map_value_ok(cx, name, key, &prev) => {
            let _ = m.insert(key, prev);
        }
        _ => {
            let _ = m.delete(key);
        }
    }
}

async fn run_conn(sh: Arc<Shared>, mut send: SendStream, mut recv: RecvStream) {
    let id = sh.conn_seq.fetch_add(1, Ordering::Relaxed) + 1;
    sh.peers.fetch_add(1, Ordering::Relaxed);
    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<(u8, Arc<Vec<u8>>)>();

    declare(&sh); // before HELLO: the peer gets our rules with (or before) any of our data
    let _ = out_tx.send((K_HELLO, Arc::new(sh.doc.oplog_vv().encode())));
    let _ = out_tx.send((K_EPH, Arc::new(sh.eph.encode_all())));

    let mut brx = sh.tx.subscribe();
    let fwd_tx = out_tx.clone();
    let fsh = sh.clone();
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
                    // frames for this peer were dropped: re-handshake the doc, resend presence
                    let _ = fwd_tx.send((K_RESYNC, Arc::new(Vec::new())));
                    let _ = fwd_tx.send((K_EPH, Arc::new(fsh.eph.encode_all())));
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

    // The peer's state when it said HELLO: until we hold all of it we are catching up, and a
    // catch-up is never repaired (R32: joining never writes a deletion that would sync out).
    let mut their_vv: Option<VersionVector> = None;
    while let Ok((kind, payload)) = read_frame(&mut recv).await {
        match kind {
            K_HELLO => {
                if let Ok(vv) = VersionVector::decode(&payload) {
                    their_vv = Some(vv.clone());
                    if let Ok(bytes) = sh.doc.export(ExportMode::updates(&vv)) {
                        let _ = out_tx.send((K_UPDATE, Arc::new(bytes)));
                    }
                    sh.acked.lock().unwrap().insert(id, vv);
                }
            }
            K_ACK => {
                if let Ok(vv) = VersionVector::decode(&payload) {
                    let mut a = sh.acked.lock().unwrap();
                    let e = a.entry(id).or_default();
                    e.merge(&vv);
                }
            }
            K_RESYNC => {
                let _ = out_tx.send((K_HELLO, Arc::new(sh.doc.oplog_vv().encode())));
            }
            K_UPDATE => {
                let catching_up = their_vv.as_ref().is_none_or(|vv| !sh.doc.oplog_vv().includes_vv(vv));
                if import_remote_with(&sh, &payload, false, !catching_up) {
                    sh.updates_in.fetch_add(1, Ordering::Release);
                    let _ = sh.tx.send((id, K_UPDATE, Arc::new(payload)));
                    let _ = out_tx.send((K_ACK, Arc::new(sh.doc.oplog_vv().encode())));
                }
            }
            K_EPH => {
                if sh.eph.apply(&payload).is_ok() {
                    sh.eph_version.fetch_add(1, Ordering::Release);
                    let _ = sh.tx.send((id, K_EPH, Arc::new(payload)));
                }
            }
            K_REFUSE => break, // the peer cannot work with our version (it records why)
            _ => {}
        }
    }
    fwd.abort();
    writer.abort();
    sh.acked.lock().unwrap().remove(&id);
    sh.peers.fetch_sub(1, Ordering::Relaxed);
}

/// Dial `addr`, pass the join-secret handshake and start syncing (guest side).
async fn dial(sh: &Arc<Shared>, ep: &Endpoint, addr: EndpointAddr, auth: Auth) -> Result<(), i64> {
    let conn = ep.connect(addr, ALPN).await.map_err(|_| E_CONNECT)?;
    let remote = conn.remote_id();
    let (mut send, mut recv) = conn.open_bi().await.map_err(|_| E_CONNECT)?;
    write_frame(&mut send, K_AUTH, &mac(&auth, &ep.id(), &remote)).await.map_err(|_| E_CONNECT)?;
    match tokio::time::timeout(Duration::from_secs(10), read_frame(&mut recv)).await {
        Ok(Ok((K_AUTH_OK, p))) if ct_eq(&p, &mac(&auth, &remote, &ep.id())) => {}
        Ok(Ok(_)) | Ok(Err(_)) => return Err(E_REJECTED),
        Err(_) => return Err(E_TIMEOUT),
    }
    match handshake(sh, &mut send, &mut recv, &remote).await {
        Hs::Ok => {}
        Hs::Old => {
            conn.close(4u32.into(), b"version");
            return Err(E_PEER_OLD);
        }
        Hs::Refused => {
            let _ = send.finish();
            tokio::time::sleep(Duration::from_millis(200)).await;
            conn.close(4u32.into(), b"version");
            return Err(E_INCOMPATIBLE);
        }
        Hs::Io => return Err(E_CONNECT),
    }
    sh.authed.lock().unwrap().insert(remote);
    sh.conns.lock().unwrap().insert(remote, conn.clone());
    let sh2 = sh.clone();
    tokio::spawn(async move {
        run_conn(sh2.clone(), send, recv).await;
        forget_conn(&sh2, &remote);
        drop(conn);
    });
    Ok(())
}

/// Guest link supervisor: while a host is known and we are not offline, redial it after a drop
/// with backoff 0.5 s, 1 s, 2 s … 15 s. Local edits keep landing in the document meanwhile and
/// reach the host through the HELLO exchange on reconnect (the offline queue).
async fn supervise(sh: Arc<Shared>, ep: Endpoint) {
    let mut backoff = Duration::from_millis(500);
    loop {
        tokio::time::sleep(Duration::from_millis(200)).await;
        if sh.offline.load(Ordering::Acquire) {
            sh.link.store(LINK_OFFLINE, Ordering::Release);
            continue;
        }
        let Some((addr, auth)) = sh.target.lock().unwrap().clone() else { continue };
        if sh.conns.lock().unwrap().contains_key(&addr.id) {
            sh.link.store(LINK_UP, Ordering::Release);
            backoff = Duration::from_millis(500);
            continue;
        }
        sh.link.store(LINK_RECONNECTING, Ordering::Release);
        match tokio::time::timeout(Duration::from_secs(10), dial(&sh, &ep, addr, auth)).await {
            Ok(Ok(())) => {
                sh.reconnects.fetch_add(1, Ordering::Release);
                sh.link.store(LINK_UP, Ordering::Release);
                backoff = Duration::from_millis(500);
            }
            _ => {
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(15));
            }
        }
    }
}

fn forget_conn(sh: &Shared, remote: &EndpointId) {
    sh.conns.lock().unwrap().remove(remote);
    sh.peer_caps.lock().unwrap().remove(remote);
}

// ---------------------------------------------------------------- byte codec

struct Rd<'a> {
    b: &'a [u8],
    p: usize,
}

impl<'a> Rd<'a> {
    fn u8(&mut self) -> Option<u8> {
        let v = *self.b.get(self.p)?;
        self.p += 1;
        Some(v)
    }
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let s = self.b.get(self.p..self.p.checked_add(n)?)?;
        self.p += n;
        Some(s)
    }
    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }
    fn str(&mut self) -> Option<&'a str> {
        let n = self.u32()? as usize;
        std::str::from_utf8(self.take(n)?).ok()
    }
    fn value(&mut self) -> Option<LoroValue> {
        Some(match self.u8()? {
            0 => LoroValue::Null,
            1 => LoroValue::Bool(false),
            2 => LoroValue::Bool(true),
            3 => LoroValue::I64(i64::from_le_bytes(self.take(8)?.try_into().ok()?)),
            4 => LoroValue::Double(f64::from_le_bytes(self.take(8)?.try_into().ok()?)),
            5 => LoroValue::from(self.str()?),
            6 => {
                let n = self.u32()? as usize;
                LoroValue::from(self.take(n)?.to_vec())
            }
            _ => return None,
        })
    }
}

fn put_u32(o: &mut Vec<u8>, v: u32) {
    o.extend_from_slice(&v.to_le_bytes());
}
fn put_str(o: &mut Vec<u8>, s: &str) {
    put_u32(o, s.len() as u32);
    o.extend_from_slice(s.as_bytes());
}
fn put_bytes(o: &mut Vec<u8>, s: &[u8]) {
    put_u32(o, s.len() as u32);
    o.extend_from_slice(s);
}
fn put_value(o: &mut Vec<u8>, v: &LoroValue) {
    match v {
        LoroValue::Bool(false) => o.push(1),
        LoroValue::Bool(true) => o.push(2),
        LoroValue::I64(i) => {
            o.push(3);
            o.extend_from_slice(&i.to_le_bytes());
        }
        LoroValue::Double(d) => {
            o.push(4);
            o.extend_from_slice(&d.to_le_bytes());
        }
        LoroValue::String(s) => {
            o.push(5);
            put_str(o, s);
        }
        LoroValue::Binary(b) => {
            o.push(6);
            put_bytes(o, b);
        }
        _ => o.push(0),
    }
}

fn map_value(v: ValueOrContainer) -> LoroValue {
    match v {
        ValueOrContainer::Value(v) => v,
        _ => LoroValue::Null,
    }
}

fn dump_map(o: &mut Vec<u8>, name: &str, m: &LoroMap) {
    o.push(b'M');
    put_str(o, name);
    let mut kv: Vec<(String, LoroValue)> = Vec::with_capacity(m.len());
    m.for_each(|k, v| kv.push((k.to_string(), map_value(v))));
    put_u32(o, kv.len() as u32);
    for (k, v) in &kv {
        put_str(o, k);
        put_value(o, v);
    }
}

fn list_ids(l: &LoroMovableList) -> Vec<String> {
    let mut out = Vec::with_capacity(l.len());
    for i in 0..l.len() {
        match l.get(i) {
            Some(ValueOrContainer::Value(LoroValue::String(s))) => out.push(s.to_string()),
            _ => out.push(String::new()),
        }
    }
    out
}

fn dump_list(o: &mut Vec<u8>, name: &str, l: &LoroMovableList) {
    let ids = list_ids(l);
    if ids.is_empty() {
        return;
    }
    o.push(b'L');
    put_str(o, name);
    put_u32(o, ids.len() as u32);
    for id in &ids {
        put_str(o, id);
    }
}

/// Reorder `list` so the ids in `target` appear in that relative order. Ids not in `target`
/// stay where they are; ids missing from the list are inserted; the longest run already in order
/// is kept, so a single drag becomes a single `mov` (concurrent moves of other items survive).
fn order_list(list: &LoroMovableList, target: &[&str]) -> loro::LoroResult<()> {
    let cur = list_ids(list);
    // positions of present targets, in target order
    let mut first_pos: HashMap<&str, usize> = HashMap::with_capacity(cur.len());
    for (i, x) in cur.iter().enumerate() {
        first_pos.entry(x.as_str()).or_insert(i);
    }
    let present: Vec<(usize, usize)> = target.iter().enumerate().filter_map(|(ti, t)| first_pos.get(*t).map(|&p| (ti, p))).collect();
    drop(first_pos);
    // LIS over list positions -> set of target indices to keep in place
    let n = present.len();
    let mut tails: Vec<usize> = Vec::new(); // indices into present
    let mut prev = vec![usize::MAX; n];
    for i in 0..n {
        let p = present[i].1;
        let k = tails.partition_point(|&j| present[j].1 < p);
        if k > 0 {
            prev[i] = tails[k - 1];
        }
        if k == tails.len() {
            tails.push(i);
        } else {
            tails[k] = i;
        }
    }
    let mut keep = HashSet::new();
    if let Some(&last) = tails.last() {
        let mut i = last;
        loop {
            keep.insert(present[i].0);
            if prev[i] == usize::MAX {
                break;
            }
            i = prev[i];
        }
    }
    // Walk the target; anchor = list index of the previous target id. `ids` mirrors the list.
    let mut ids = cur;
    // first-occurrence index, rebuilt only after a mutation (appending one id stays O(n))
    let index = |ids: &[String]| {
        let mut m: HashMap<String, usize> = HashMap::with_capacity(ids.len());
        for (i, x) in ids.iter().enumerate() {
            m.entry(x.clone()).or_insert(i);
        }
        m
    };
    let mut pos = index(&ids);
    let mut dirty = false;
    let mut anchor: Option<usize> = None;
    for (ti, t) in target.iter().enumerate() {
        if dirty {
            pos = index(&ids);
            dirty = false;
        }
        let at = pos.get(*t).copied();
        if keep.contains(&ti) {
            anchor = at;
            continue;
        }
        let want = anchor.map_or(0, |a| a + 1);
        match at {
            Some(p) if p == want => anchor = Some(p),
            Some(p) => {
                // `mov(from, to)`: `to` is the index after removal. With no anchor yet, put it
                // before the next kept target instead of at 0 (keeps foreign items in place).
                let to = if anchor.is_none() {
                    next_kept_pos(&ids, target, ti, &keep).map_or(if p < want { want - 1 } else { want }, |k| if p < k { k - 1 } else { k })
                } else if p < want {
                    want - 1
                } else {
                    want
                };
                list.mov(p, to)?;
                let v = ids.remove(p);
                ids.insert(to, v);
                dirty = true;
                anchor = Some(to);
            }
            None => {
                let to = if anchor.is_none() { next_kept_pos(&ids, target, ti, &keep).unwrap_or(ids.len()) } else { want };
                list.insert(to, *t)?;
                ids.insert(to, t.to_string());
                dirty = true;
                anchor = Some(to);
            }
        }
    }
    Ok(())
}

fn next_kept_pos(ids: &[String], target: &[&str], ti: usize, keep: &HashSet<usize>) -> Option<usize> {
    target[ti + 1..]
        .iter()
        .enumerate()
        .find(|(j, _)| keep.contains(&(ti + 1 + j)))
        .and_then(|(_, t)| ids.iter().position(|x| x == t))
}

fn apply_ops(doc: &LoroDoc, ops: &[u8], seen: &mut validate::Seen) -> Option<()> {
    let mut r = Rd { b: ops, p: 0 };
    while r.p < ops.len() {
        match r.u8()? {
            b'S' => {
                let map = r.str()?;
                let key = r.str()?;
                let v = r.value()?;
                if let Some(kind) = map.strip_prefix("idx:") {
                    if let Ok(id) = key.parse::<u64>() {
                        seen.ids.entry(kind.to_string()).or_default().insert(id);
                    }
                } else if map.starts_with("media:") && key == "id" {
                    if let LoroValue::I64(i) = v {
                        seen.media.insert(i);
                    }
                }
                doc.get_map(map).insert(key, v).ok()?;
            }
            b'O' => {
                let name = r.str()?;
                let n = r.u32()? as usize;
                let mut ids = Vec::with_capacity(n);
                for _ in 0..n {
                    ids.push(r.str()?);
                }
                order_list(&doc.get_movable_list(name), &ids).ok()?;
            }
            _ => return None,
        }
    }
    Some(())
}

// ---------------------------------------------------------------- helpers

unsafe fn cstr<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() { None } else { unsafe { CStr::from_ptr(p) }.to_str().ok() }
}

unsafe fn out_str(s: &str, buf: *mut c_char, cap: usize) -> i64 {
    if !buf.is_null() && cap > s.len() {
        unsafe {
            std::ptr::copy_nonoverlapping(s.as_ptr(), buf as *mut u8, s.len());
            *buf.add(s.len()) = 0;
        }
    }
    s.len() as i64
}

unsafe fn out_vec(v: Vec<u8>, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let b = v.into_boxed_slice();
    let n = b.len();
    unsafe {
        *out_len = n;
        *out = Box::into_raw(b) as *mut u8;
    }
    n as i64
}

unsafe fn bytes<'a>(p: *const u8, n: usize) -> &'a [u8] {
    if p.is_null() || n == 0 { &[] } else { unsafe { std::slice::from_raw_parts(p, n) } }
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex<const N: usize>(s: &str) -> Option<[u8; N]> {
    if s.len() != N * 2 {
        return None;
    }
    let mut o = [0u8; N];
    for i in 0..N {
        o[i] = u8::from_str_radix(s.get(i * 2..i * 2 + 2)?, 16).ok()?;
    }
    Some(o)
}

macro_rules! sess {
    ($p:expr) => {
        match unsafe { $p.as_ref() } {
            Some(s) => s,
            None => return E_ARG,
        }
    };
}

impl Session {
    fn ep(&self) -> Option<&Endpoint> {
        self.router.as_ref().map(|r| r.endpoint())
    }
}

// ---------------------------------------------------------------- C ABI: lifecycle

/// mode 0 = local-only (relays off, no address lookup); 1 = iroh N0 preset (n0 DNS + public
/// relays, A11); 2 = offline (no endpoint at all: in-process tests). `secret_key` = 32 bytes or
/// NULL (fresh identity). `blob_dir` = folder for the iroh-blobs store (created).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_open(mode: u32, secret_key: *const u8, blob_dir: *const c_char) -> *mut Session {
    let Some(blob_dir) = (unsafe { cstr(blob_dir) }).map(PathBuf::from) else { return std::ptr::null_mut() };
    let Ok(rt) = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build() else {
        return std::ptr::null_mut();
    };
    let doc = LoroDoc::new();
    doc.set_record_timestamp(false);
    let eph = EphemeralStore::new(30_000);
    let (tx, _) = broadcast::channel::<Msg>(4096);
    let sh = Arc::new(Shared {
        doc,
        eph,
        tx,
        version: AtomicU64::new(0),
        eph_version: AtomicU64::new(0),
        conn_seq: AtomicU64::new(0),
        peers: AtomicU64::new(0),
        edit: Mutex::new(()),
        auth: Mutex::new(None),
        authed: Mutex::new(HashSet::new()),
        me: OnceLock::new(),
        updates_in: AtomicU64::new(0),
        fetches: Mutex::new(HashMap::new()),
        shadow: Mutex::new(LoroDoc::new()),
        seen: Mutex::new(validate::Seen::default()),
        rules: Mutex::new(None),
        rejected: AtomicU64::new(0),
        last_reject: Mutex::new(String::new()),
        conns: Mutex::new(HashMap::new()),
        acked: Mutex::new(HashMap::new()),
        target: Mutex::new(None),
        link: AtomicI64::new(LINK_NONE),
        reconnects: AtomicU64::new(0),
        offline: AtomicBool::new(false),
        supervising: AtomicBool::new(false),
        blob_conns: Mutex::new(Vec::new()),
        declared: Mutex::new(validate::Rules::default()),
        local_caps: Mutex::new(LocalCaps::default()),
        peer_caps: Mutex::new(HashMap::new()),
        refusals: Mutex::new(Vec::new()),
    });
    let tx1 = sh.tx.clone();
    let shw = Arc::downgrade(&sh);
    let s1 = sh.doc.subscribe_local_update(Box::new(move |b| {
        if let Some(s) = shw.upgrade() {
            let _ = s.shadow.lock().unwrap().import(b); // keep the shadow in step
        }
        let _ = tx1.send((0, K_UPDATE, Arc::new(b.clone())));
        true
    }));
    let tx2 = sh.tx.clone();
    let sh2 = Arc::downgrade(&sh);
    let s2 = sh.eph.subscribe_local_updates(Box::new(move |b| {
        let _ = tx2.send((0, K_EPH, Arc::new(b.clone())));
        if let Some(s) = sh2.upgrade() {
            s.eph_version.fetch_add(1, Ordering::Release);
        }
        true
    }));
    let key = if secret_key.is_null() {
        SecretKey::generate()
    } else {
        let mut k = [0u8; 32];
        k.copy_from_slice(unsafe { bytes(secret_key, 32) });
        SecretKey::from_bytes(&k)
    };
    let built = rt.block_on(async {
        let store = FsStore::load(&blob_dir).await.ok()?;
        let ep = match mode {
            1 => Endpoint::builder(presets::N0).secret_key(key).alpns(vec![ALPN.to_vec(), iroh_blobs::ALPN.to_vec()]).bind().await,
            _ => Endpoint::builder(presets::Minimal)
                .secret_key(key)
                .relay_mode(RelayMode::Disabled)
                .alpns(vec![ALPN.to_vec(), iroh_blobs::ALPN.to_vec()])
                .bind()
                .await,
        }
        .ok()?;
        let _ = sh.me.set(ep.id());
        let downloader = store.downloader(&ep);
        let router = if mode == 2 {
            ep.close().await;
            None
        } else {
            let blobs = BlobsProtocol::new(&store, None);
            Some(
                Router::builder(ep)
                    .accept(ALPN, Handler(sh.clone()))
                    .accept(iroh_blobs::ALPN, GatedBlobs(sh.clone(), blobs))
                    .spawn(),
            )
        };
        Some((store, router, downloader))
    });
    let Some((store, router, downloader)) = built else { return std::ptr::null_mut() };
    Box::into_raw(Box::new(Session { rt, sh, router, store, downloader, undo: Mutex::new(HashMap::new()), eph_last: Mutex::new(HashMap::new()), _subs: vec![s1, s2] }))
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_close(s: *mut Session) {
    if s.is_null() {
        return;
    }
    let s = unsafe { Box::from_raw(s) };
    let Session { rt, router, store, undo, _subs, .. } = *s;
    drop(undo);
    drop(_subs);
    rt.block_on(async move {
        if let Some(r) = router {
            let _ = tokio::time::timeout(Duration::from_secs(2), r.shutdown()).await;
        }
        let _ = tokio::time::timeout(Duration::from_secs(2), store.shutdown()).await;
    });
    rt.shutdown_timeout(Duration::from_millis(200));
}

/// 32-byte device secret key (persist it to keep the same endpoint id across runs).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_secret_key(s: *mut Session, out: *mut u8) -> i64 {
    let s = sess!(s);
    let Some(ep) = s.ep() else { return E_ARG };
    unsafe { std::ptr::copy_nonoverlapping(ep.secret_key().to_bytes().as_ptr(), out, 32) };
    0
}

/// Endpoint id (hex) of this peer.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_endpoint_id(s: *mut Session, buf: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    let id = s.sh.me.get().map(|m| m.to_string()).unwrap_or_default();
    unsafe { out_str(&id, buf, cap) }
}

/// Loro peer id (used by Zig to namespace new entity ids).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_peer_id(s: *mut Session) -> u64 {
    match unsafe { s.as_ref() } {
        Some(s) => s.sh.doc.peer_id(),
        None => 0,
    }
}

/// Host: set the project key (16 bytes) and join secret (32 bytes). Rotating the secret revokes
/// old links for new joins.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_set_auth(s: *mut Session, project: *const u8, secret: *const u8) -> i64 {
    let s = sess!(s);
    if project.is_null() || secret.is_null() {
        return E_ARG;
    }
    let mut a = Auth { project: [0; 16], secret: [0; 32] };
    a.project.copy_from_slice(unsafe { bytes(project, 16) });
    a.secret.copy_from_slice(unsafe { bytes(secret, 32) });
    *s.sh.auth.lock().unwrap() = Some(a);
    0
}

/// Share ticket: `3daw1.<iroh endpoint ticket>.<project hex>.<join secret hex>`. Waits (up to
/// 5 s) for a direct address or relay URL so the ticket is dialable.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_share_ticket(s: *mut Session, buf: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    let Some(ep) = s.ep().cloned() else { return E_ARG };
    let Some(a) = *s.sh.auth.lock().unwrap() else { return E_ARG };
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
    let t = format!("3daw1.{}.{}.{}", EndpointTicket::new(addr).encode_string(), hex(&a.project), hex(&a.secret));
    unsafe { out_str(&t, buf, cap) }
}

/// Join with a share ticket: dial, prove the join secret, then wait (up to `timeout_ms`) until
/// the host's state has arrived. Returns 0, or E_REJECTED for a wrong secret.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_join(s: *mut Session, ticket: *const c_char, timeout_ms: u32) -> i64 {
    let s = sess!(s);
    let Some(t) = (unsafe { cstr(ticket) }) else { return E_ARG };
    let parts: Vec<&str> = t.trim().split('.').collect();
    if parts.len() != 4 || parts[0] != "3daw1" {
        return E_TICKET;
    }
    let (Ok(et), Some(project), Some(secret)) = (EndpointTicket::decode_string(parts[1]), unhex::<16>(parts[2]), unhex::<32>(parts[3])) else {
        return E_TICKET;
    };
    let auth = Auth { project, secret };
    *s.sh.auth.lock().unwrap() = Some(auth);
    let Some(ep) = s.ep().cloned() else { return E_ARG };
    let sh = s.sh.clone();
    let addr = et.endpoint_addr().clone();
    let res: Result<(), i64> = s.rt.block_on(async move {
        let before = sh.updates_in.load(Ordering::Acquire);
        dial(&sh, &ep, addr.clone(), auth).await?;
        *sh.target.lock().unwrap() = Some((addr, auth));
        sh.link.store(LINK_UP, Ordering::Release);
        if !sh.supervising.swap(true, Ordering::AcqRel) {
            tokio::spawn(supervise(sh.clone(), ep.clone()));
        }
        // initial sync: the host answers our HELLO with one UPDATE
        let deadline = tokio::time::Instant::now() + Duration::from_millis(timeout_ms as u64);
        while sh.updates_in.load(Ordering::Acquire) == before {
            if tokio::time::Instant::now() > deadline {
                return Err(E_TIMEOUT);
            }
            tokio::time::sleep(Duration::from_millis(2)).await;
        }
        Ok(())
    });
    match res {
        Ok(()) => 0,
        Err(e) => e,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_peer_count(s: *mut Session) -> i64 {
    sess!(s).sh.peers.load(Ordering::Relaxed) as i64
}

/// Document revision: bumped by every local batch, import and undo/redo.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_version(s: *mut Session) -> i64 {
    sess!(s).sh.version.load(Ordering::Acquire) as i64
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_eph_version(s: *mut Session) -> i64 {
    sess!(s).sh.eph_version.load(Ordering::Acquire) as i64
}

// ---------------------------------------------------------------- C ABI: document

/// Apply an op batch as one commit with `origin` ("u:<user>" for undoable edits, "sys:*" for
/// seeding/migrations, excluded from every undo stack).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_apply(s: *mut Session, ops: *const u8, len: usize, origin: *const c_char) -> i64 {
    let s = sess!(s);
    let origin = unsafe { cstr(origin) }.unwrap_or("sys:");
    let _g = s.sh.edit.lock().unwrap();
    let ok = apply_ops(&s.sh.doc, unsafe { bytes(ops, len) }, &mut s.sh.seen.lock().unwrap()).is_some();
    s.sh.doc.set_next_commit_origin(origin);
    s.sh.doc.commit();
    s.sh.version.fetch_add(1, Ordering::Release);
    if ok { 0 } else { E_LORO }
}

/// Consistent dump of the project (see module docs). Free with `c3d_free`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_dump(s: *mut Session, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    let _g = s.sh.edit.lock().unwrap();
    let doc = &s.sh.doc;
    let mut o = Vec::with_capacity(4096);
    dump_map(&mut o, "project", &doc.get_map("project"));
    // D200: dynamically union baseline kinds/subs with our own rules and any peer-declared
    // schemas so new Zig entity kinds & order lists round-trip without Rust rebuilds.
    let mut kind_set: HashSet<String> = KINDS.iter().map(|s| (*s).to_string()).collect();
    let mut sub_set: HashSet<String> = SUBS.iter().map(|s| (*s).to_string()).collect();
    if let Some(own) = s.sh.rules.lock().unwrap().as_ref() {
        kind_set.extend(own.entity_kinds());
        sub_set.extend(own.order_subs());
    }
    {
        let decl = s.sh.declared.lock().unwrap();
        kind_set.extend(decl.entity_kinds());
        sub_set.extend(decl.order_subs());
    }
    let mut kinds: Vec<String> = kind_set.into_iter().collect();
    kinds.sort();
    let mut subs: Vec<String> = sub_set.into_iter().collect();
    subs.sort();
    for kind in &kinds {
        let idx = doc.get_map(format!("idx:{kind}").as_str());
        let mut keys: Vec<String> = idx.keys().map(|k| k.to_string()).collect();
        keys.sort();
        for k in &keys {
            let name = format!("{kind}:{k}");
            dump_map(&mut o, &name, &doc.get_map(name.as_str()));
        }
        if kind == "scene" {
            dump_list(&mut o, "order:scenes", &doc.get_movable_list("order:scenes"));
        }
        if kind == "track" {
            dump_list(&mut o, "order:tracks", &doc.get_movable_list("order:tracks"));
            for k in &keys {
                for sub in &subs {
                    let name = format!("order:{sub}:{k}");
                    dump_list(&mut o, &name, &doc.get_movable_list(name.as_str()));
                }
            }
        }
    }
    unsafe { out_vec(o, out, out_len) }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_free(p: *mut u8, len: usize) {
    if !p.is_null() {
        drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(p, len)) });
    }
}

/// mode 0 = full snapshot (project.loro), 1 = all updates.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_export(s: *mut Session, mode: u32, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    let _g = s.sh.edit.lock().unwrap();
    let r = if mode == 0 { s.sh.doc.export(ExportMode::Snapshot) } else { s.sh.doc.export(ExportMode::all_updates()) };
    match r {
        Ok(v) => unsafe { out_vec(v, out, out_len) },
        Err(_) => E_LORO,
    }
}

/// Import a snapshot or updates (from a file or another in-process peer). Broadcast to peers.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_import(s: *mut Session, p: *const u8, len: usize) -> i64 {
    let s = sess!(s);
    let b = unsafe { bytes(p, len) };
    if !import_remote(&s.sh, b, false) {
        return E_LORO;
    }
    let _ = s.sh.tx.send((0, K_UPDATE, Arc::new(b.to_vec())));
    0
}

// ---------------------------------------------------------------- C ABI: per-user undo

fn with_undo<R>(s: &Session, user: &str, f: impl FnOnce(&mut UndoManager) -> R) -> R {
    let mut map = s.undo.lock().unwrap();
    if !map.contains_key(user) {
        let mut um = UndoManager::new(&s.sh.doc);
        um.set_merge_interval(0);
        um.add_exclude_origin_prefix("sys:");
        um.add_exclude_origin_prefix("remote");
        for (other, m) in map.iter_mut() {
            um.add_exclude_origin_prefix(&format!("u:{other}\u{1f}"));
            m.add_exclude_origin_prefix(&format!("u:{user}\u{1f}"));
        }
        map.insert(user.to_string(), um);
    }
    f(map.get_mut(user).unwrap())
}

/// Register a local user's undo stack before their first edit (`c3d_apply` origin must then be
/// "u:<user>\x1f"). Undo/redo only revert that user's own commits (R6 U1).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_undo_user(s: *mut Session, user: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(u) = (unsafe { cstr(user) }) else { return E_ARG };
    with_undo(s, u, |_| 0)
}

fn undo_redo(s: &Session, user: &str, redo: bool) -> i64 {
    let _g = s.sh.edit.lock().unwrap();
    s.sh.doc.commit();
    let r = with_undo(s, user, |um| {
        s.sh.doc.set_next_commit_origin(&format!("u:{user}\u{1f}"));
        if redo { um.redo() } else { um.undo() }
    });
    s.sh.doc.commit();
    match r {
        Ok(true) => {
            s.sh.version.fetch_add(1, Ordering::Release);
            1
        }
        Ok(false) => 0,
        Err(_) => E_LORO,
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_undo(s: *mut Session, user: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(u) = (unsafe { cstr(user) }) else { return E_ARG };
    undo_redo(s, u, false)
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_redo(s: *mut Session, user: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(u) = (unsafe { cstr(user) }) else { return E_ARG };
    undo_redo(s, u, true)
}

/// bit 0 = can undo, bit 1 = can redo.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_undo_state(s: *mut Session, user: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(u) = (unsafe { cstr(user) }) else { return E_ARG };
    with_undo(s, u, |um| (um.can_undo() as i64) | ((um.can_redo() as i64) << 1))
}

// ---------------------------------------------------------------- C ABI: ephemeral

/// Set (len > 0) or delete (len == 0) an ephemeral key: "presence/<user>", "drag/<user>".
#[unsafe(no_mangle)]
pub extern "C" fn c3d_eph_set(s: *mut Session, key: *const c_char, p: *const u8, len: usize) -> i64 {
    let s = sess!(s);
    let Some(k) = (unsafe { cstr(key) }) else { return E_ARG };
    // EphemeralStore is LWW by millisecond timestamp and ignores a remote write with an equal
    // timestamp, so two writes to one key in the same ms would lose the second (e.g. a drag's last
    // value and its delete). Wait for the clock to move on.
    {
        let mut last = s.eph_last.lock().unwrap();
        let prev = last.get(k).copied().unwrap_or(0);
        let mut now = now_ns() / 1_000_000;
        while now <= prev {
            std::thread::sleep(Duration::from_micros(200));
            now = now_ns() / 1_000_000;
        }
        last.insert(k.to_string(), now);
    }
    if len == 0 {
        s.sh.eph.delete(k);
    } else {
        s.sh.eph.set(k, LoroValue::from(unsafe { bytes(p, len) }.to_vec()));
    }
    0
}

/// All live ephemeral entries: u32 n, n * (str key, bytes value). Free with `c3d_free`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_eph_dump(s: *mut Session, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    s.sh.eph.remove_outdated();
    let mut all: Vec<(String, LoroValue)> = s.sh.eph.get_all_states().into_iter().collect();
    all.sort_by(|a, b| a.0.cmp(&b.0));
    let mut o = Vec::new();
    let mut n = 0u32;
    put_u32(&mut o, 0);
    for (k, v) in &all {
        if let LoroValue::Binary(b) = v {
            put_str(&mut o, k);
            put_bytes(&mut o, b);
            n += 1;
        }
    }
    o[0..4].copy_from_slice(&n.to_le_bytes());
    unsafe { out_vec(o, out, out_len) }
}

// ---------------------------------------------------------------- C ABI: media blobs (M6, S1–S2)

/// Hash a file with BLAKE3 and add it to the blob store by reference. Writes the 32-byte hash
/// and the size. Blocking (hashing runs at disk speed).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_blob_add(s: *mut Session, path: *const c_char, out_hash: *mut u8, out_size: *mut u64) -> i64 {
    let s = sess!(s);
    let Some(p) = (unsafe { cstr(path) }) else { return E_ARG };
    let Ok(abs) = std::fs::canonicalize(p) else { return E_IO };
    let store = s.store.clone();
    let r = s.rt.block_on(async move {
        let tag = store
            .blobs()
            .add_path_with_opts(AddPathOptions { path: abs, format: BlobFormat::Raw, mode: ImportMode::TryReference })
            .temp_tag()
            .await?;
        let mut tag = tag;
        tag.leak(); // keep it: the project references it
        let h = tag.hash();
        let size = match store.blobs().status(h).await? {
            iroh_blobs::api::proto::BlobStatus::Complete { size } => size,
            _ => 0,
        };
        anyhow::Ok((h, size))
    });
    match r {
        Ok((h, size)) => {
            unsafe {
                std::ptr::copy_nonoverlapping(h.as_bytes().as_ptr(), out_hash, 32);
                if !out_size.is_null() {
                    *out_size = size;
                }
            }
            0
        }
        Err(_) => E_IO,
    }
}

/// 1 if the blob is complete locally, 0 if not.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_blob_has(s: *mut Session, hash: *const u8) -> i64 {
    let s = sess!(s);
    let mut h = [0u8; 32];
    h.copy_from_slice(unsafe { bytes(hash, 32) });
    let store = s.store.clone();
    s.rt.block_on(async move { store.blobs().has(Hash::from_bytes(h)).await.unwrap_or(false) }) as i64
}

/// Start fetching a blob from the authenticated peers (verified BLAKE3 streaming), then export it
/// to `dest` (parent folders created). Non-blocking; poll `c3d_blob_status`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_blob_fetch(s: *mut Session, hash: *const u8, size: u64, dest: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(dest) = (unsafe { cstr(dest) }).map(PathBuf::from) else { return E_ARG };
    let mut h = [0u8; 32];
    h.copy_from_slice(unsafe { bytes(hash, 32) });
    {
        let mut f = s.sh.fetches.lock().unwrap();
        if matches!(f.get(&h), Some(x) if x.state == 1 || x.state == 2) {
            return 0;
        }
        f.insert(h, Fetch { done: 0, total: size, state: 1 });
    }
    let sh = s.sh.clone();
    let store = s.store.clone();
    let dl = s.downloader.clone();
    s.rt.spawn(async move {
        let hash = Hash::from_bytes(h);
        let set = |done: Option<u64>, state: Option<i32>| {
            let mut f = sh.fetches.lock().unwrap();
            let e = f.entry(h).or_default();
            if let Some(d) = done {
                e.done = d;
            }
            if let Some(st) = state {
                e.state = st;
            }
        };
        let ok: anyhow::Result<()> = async {
            if !store.blobs().has(hash).await? {
                let providers: Vec<EndpointId> = sh.authed.lock().unwrap().iter().copied().collect();
                anyhow::ensure!(!providers.is_empty(), "no peers");
                let mut st = dl.download(hash, providers).stream().await?;
                while let Some(item) = st.next().await {
                    match item {
                        DownloadProgressItem::Progress(n) => set(Some(n), None),
                        DownloadProgressItem::Error(e) => anyhow::bail!("{e}"),
                        DownloadProgressItem::DownloadError => anyhow::bail!("download error"),
                        _ => {}
                    }
                }
                anyhow::ensure!(store.blobs().has(hash).await?, "incomplete");
            }
            if let Some(parent) = dest.parent() {
                tokio::fs::create_dir_all(parent).await?;
            }
            let abs = std::path::absolute(&dest)?;
            store.blobs().export(hash, abs).finish().await?;
            Ok(())
        }
        .await;
        match ok {
            Ok(()) => {
                let total = sh.fetches.lock().unwrap().get(&h).map(|f| f.total).unwrap_or(0);
                set(Some(total), Some(2))
            }
            Err(_) => set(None, Some(-1)),
        }
    });
    0
}

/// Fetch state: 0 unknown, 1 running, 2 done, -1 failed. out[0] = bytes done, out[1] = total.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_blob_status(s: *mut Session, hash: *const u8, out: *mut u64) -> i64 {
    let s = sess!(s);
    let mut h = [0u8; 32];
    h.copy_from_slice(unsafe { bytes(hash, 32) });
    let f = s.sh.fetches.lock().unwrap().get(&h).copied().unwrap_or_default();
    if !out.is_null() {
        unsafe {
            *out = f.done;
            *out.add(1) = f.total;
        }
    }
    f.state as i64
}

/// Write a full snapshot (history included) to `path` (project.loro, R6 M8).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_save(s: *mut Session, path: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(p) = (unsafe { cstr(path) }) else { return E_ARG };
    let snap = {
        let _g = s.sh.edit.lock().unwrap();
        match s.sh.doc.export(ExportMode::Snapshot) {
            Ok(v) => v,
            Err(_) => return E_LORO,
        }
    };
    let tmp = format!("{p}.tmp");
    if std::fs::write(&tmp, &snap).is_err() || std::fs::rename(&tmp, p).is_err() {
        return E_IO;
    }
    snap.len() as i64
}

/// Load a snapshot written by `c3d_save` (merges into the current doc). 1 = loaded, 0 = no file.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_load(s: *mut Session, path: *const c_char) -> i64 {
    let s = sess!(s);
    let Some(p) = (unsafe { cstr(path) }) else { return E_ARG };
    let Ok(b) = std::fs::read(p) else { return 0 };
    if import_remote(&s.sh, &b, true) { 1 } else { E_LORO }
}

/// Cryptographic random bytes (project keys, join secrets).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_random(out: *mut u8, len: usize) {
    let mut filled = 0;
    while filled < len {
        let k = SecretKey::generate().to_bytes();
        let n = (len - filled).min(32);
        unsafe { std::ptr::copy_nonoverlapping(k.as_ptr(), out.add(filled), n) };
        filled += n;
    }
}

/// Validation rules for incoming ops (format in validate.rs). Without rules nothing is checked.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_set_rules(s: *mut Session, p: *const u8, len: usize) -> i64 {
    let s = sess!(s);
    match validate::Rules::parse(unsafe { bytes(p, len) }) {
        Some(r) => {
            *s.sh.rules.lock().unwrap() = Some(r);
            0
        }
        None => E_ARG,
    }
}

/// Merge a declaration blob (`validate` declaration format) into our **own** rules: test-only, to
/// simulate a newer build's schema (fields, enum values, kinds, lists) without changing core.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_extend_rules(s: *mut Session, p: *const u8, len: usize) -> i64 {
    let s = sess!(s);
    let Some(extra) = validate::Rules::parse_decl(unsafe { bytes(p, len) }) else { return E_ARG };
    match &mut *s.sh.rules.lock().unwrap() {
        Some(r) => {
            r.merge(&extra);
            0
        }
        None => E_ARG,
    }
}

/// Our app version and build id, sent in CAPS and the schema declaration. NUL-terminated.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_set_caps(s: *mut Session, version: *const c_char, build: *const c_char) -> i64 {
    let s = sess!(s);
    let v = unsafe { cstr(version) }.unwrap_or("").chars().take(64).collect();
    let b = unsafe { cstr(build) }.unwrap_or("").chars().take(128).collect();
    let mut lc = s.sh.local_caps.lock().unwrap();
    lc.version = v;
    lc.build = b;
    0
}

/// Tests: speak another protocol range / epoch, or (legacy = 1) behave like a build from before
/// the version handshake.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_test_compat(s: *mut Session, proto_min: u16, proto_max: u16, epoch: u16, legacy: u32) -> i64 {
    let s = sess!(s);
    let mut lc = s.sh.local_caps.lock().unwrap();
    lc.proto_min = proto_min;
    lc.proto_max = proto_max;
    lc.epoch = epoch;
    lc.legacy = legacy != 0;
    0
}

/// Write our schema declaration into the document now (normally done when a link opens).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_declare(s: *mut Session) -> i64 {
    declare(&sess!(s).sh);
    0
}

/// 32-byte schema id (BLAKE3 of our declared rules).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_schema_id(s: *mut Session, out: *mut u8) -> i64 {
    let id = schema_id(&sess!(s).sh);
    unsafe { std::ptr::copy_nonoverlapping(id.as_ptr(), out, 32) };
    0
}

/// Live peers' CAPS: u32 n, per peer: [32] endpoint, u16 proto_min, u16 proto_max, u16 epoch,
/// u8 same schema, str version, str build, u32 ncaps, n × str. Free with `c3d_free`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_peer_caps(s: *mut Session, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    let mine = schema_id(&s.sh);
    let pcs = s.sh.peer_caps.lock().unwrap().clone();
    let mut o = Vec::new();
    put_u32(&mut o, pcs.len() as u32);
    for (ep, pc) in &pcs {
        o.extend_from_slice(ep.as_bytes());
        o.extend_from_slice(&pc.proto_min.to_le_bytes());
        o.extend_from_slice(&pc.proto_max.to_le_bytes());
        o.extend_from_slice(&pc.epoch.to_le_bytes());
        o.push((pc.schema == mine) as u8);
        put_str(&mut o, &pc.version);
        put_str(&mut o, &pc.build);
        put_u32(&mut o, pc.caps.len() as u32);
        for c in &pc.caps {
            put_str(&mut o, c);
        }
    }
    unsafe { out_vec(o, out, out_len) }
}

/// Peers refused for their version, oldest first: u32 n, per refusal: [32] endpoint, u8 kind
/// (R_*), str version, i64 unix ms. Free with `c3d_free`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_refusals(s: *mut Session, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    let rs = s.sh.refusals.lock().unwrap().clone();
    let mut o = Vec::new();
    put_u32(&mut o, rs.len() as u32);
    for r in &rs {
        o.extend_from_slice(&r.peer);
        o.push(r.kind);
        put_str(&mut o, &r.version);
        o.extend_from_slice(&r.at_ms.to_le_bytes());
    }
    unsafe { out_vec(o, out, out_len) }
}

/// One raw value of a root map, whatever this build knows about it (tests: unknown data is kept).
/// Dump-format value into `out` (free with `c3d_free`); returns its length, 0 = no such key.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_raw_get(s: *mut Session, map: *const c_char, key: *const c_char, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    let (Some(map), Some(key)) = (unsafe { cstr(map) }, unsafe { cstr(key) }) else { return E_ARG };
    let _g = s.sh.edit.lock().unwrap();
    let Some(v) = plain(s.sh.doc.get_map(map).get(key)) else { return 0 };
    let mut o = Vec::new();
    put_value(&mut o, &v);
    unsafe { out_vec(o, out, out_len) }
}

/// Ids in a movable list, as a dump `'L'` body (u32 n, n × str). Free with `c3d_free`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_raw_list(s: *mut Session, name: *const c_char, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    let Some(name) = (unsafe { cstr(name) }) else { return E_ARG };
    let _g = s.sh.edit.lock().unwrap();
    let ids = list_ids(&s.sh.doc.get_movable_list(name));
    let mut o = Vec::new();
    put_u32(&mut o, ids.len() as u32);
    for id in &ids {
        put_str(&mut o, id);
    }
    unsafe { out_vec(o, out, out_len) }
}

/// Number of remote updates rejected by validation; the last reason goes to `buf`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_rejected(s: *mut Session, buf: *mut c_char, cap: usize) -> i64 {
    let s = sess!(s);
    let why = s.sh.last_reject.lock().unwrap().clone();
    unsafe { out_str(&why, buf, cap) };
    s.sh.rejected.load(Ordering::Acquire) as i64
}

/// Connection to `peer` (32-byte endpoint id): 0 not connected / unknown, 1 direct (IP path
/// selected), 2 relay. `out_rtt_ms` = RTT of the selected path from iroh's path stats.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_conn_info(s: *mut Session, peer: *const u8, out_rtt_ms: *mut f64) -> i64 {
    let s = sess!(s);
    let mut k = [0u8; 32];
    k.copy_from_slice(unsafe { bytes(peer, 32) });
    let Ok(id) = EndpointId::from_bytes(&k) else { return E_ARG };
    let Some(conn) = s.sh.conns.lock().unwrap().get(&id).cloned() else { return 0 };
    let paths = conn.paths();
    let Some(p) = paths.iter().find(|p| p.is_selected()) else { return 0 };
    if !out_rtt_ms.is_null() {
        unsafe { *out_rtt_ms = p.rtt().as_secs_f64() * 1000.0 };
    }
    if p.is_relay() { 2 } else { 1 }
}

/// Endpoint ids (32 bytes each) of connected peers into `out` (cap entries). Returns the count.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_conn_peers(s: *mut Session, out: *mut u8, cap: usize) -> i64 {
    let s = sess!(s);
    let conns = s.sh.conns.lock().unwrap();
    for (i, id) in conns.keys().take(cap).enumerate() {
        unsafe { std::ptr::copy_nonoverlapping(id.as_bytes().as_ptr(), out.add(i * 32), 32) };
    }
    conns.len() as i64
}

/// This peer's endpoint id as 32 bytes.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_endpoint_bytes(s: *mut Session, out: *mut u8) -> i64 {
    let s = sess!(s);
    match s.sh.me.get() {
        Some(m) => {
            unsafe { std::ptr::copy_nonoverlapping(m.as_bytes().as_ptr(), out, 32) };
            0
        }
        None => E_ARG,
    }
}

/// Write bytes to a file (parent folders created), atomically.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_write_file(path: *const c_char, p: *const u8, len: usize) -> i64 {
    let Some(path) = (unsafe { cstr(path) }) else { return E_ARG };
    let path = std::path::Path::new(path);
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("tmp");
    if std::fs::write(&tmp, unsafe { bytes(p, len) }).is_err() || std::fs::rename(&tmp, path).is_err() {
        return E_IO;
    }
    0
}

// ---------------------------------------------------------------- C ABI: misc

static T0: AtomicI64 = AtomicI64::new(0);

/// Monotonic-enough wall clock in ns (for throttling drags; Zig 0.16 std time needs an Io).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_now_ns() -> i64 {
    let _ = T0.compare_exchange(0, 1, Ordering::Relaxed, Ordering::Relaxed);
    now_ns()
}

#[unsafe(no_mangle)]
pub extern "C" fn c3d_sleep_ms(ms: u32) {
    std::thread::sleep(Duration::from_millis(ms as u64));
}

/// BLAKE3 of a byte buffer (tests, small files).
#[unsafe(no_mangle)]
pub extern "C" fn c3d_blake3(p: *const u8, len: usize, out: *mut u8) {
    let h = blake3::hash(unsafe { bytes(p, len) });
    unsafe { std::ptr::copy_nonoverlapping(h.as_bytes().as_ptr(), out, 32) };
}

// ---------------------------------------------------------------- collab polish (docs/collab/polish.md)

/// One user gesture = one undo step (R6 U2): `begin` 1 starts a group on `user`'s stack, 0 ends
/// it. Loro closes a group early when a conflicting remote change lands inside it.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_undo_group(s: *mut Session, user: *const c_char, begin: u32) -> i64 {
    let s = sess!(s);
    let Some(u) = (unsafe { cstr(user) }) else { return E_ARG };
    let _g = s.sh.edit.lock().unwrap();
    s.sh.doc.commit();
    with_undo(s, u, |um| {
        if begin != 0 {
            if um.group_start().is_err() {
                return E_LORO;
            }
        } else {
            um.group_end();
        }
        0
    })
}

/// Work offline (1) or go back online (0). Offline closes every live link and refuses new ones;
/// edits keep going into the document and sync when the link comes back.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_set_offline(s: *mut Session, on: u32) -> i64 {
    let s = sess!(s);
    s.sh.offline.store(on != 0, Ordering::Release);
    if on != 0 {
        let mut conns: Vec<Connection> = s.sh.conns.lock().unwrap().drain().map(|(_, c)| c).collect();
        conns.extend(s.sh.blob_conns.lock().unwrap().drain(..));
        for c in conns {
            c.close(3u32.into(), b"offline");
        }
        s.sh.link.store(LINK_OFFLINE, Ordering::Release);
    } else if s.sh.target.lock().unwrap().is_none() {
        s.sh.link.store(LINK_NONE, Ordering::Release);
    }
    0
}

/// Link state: LINK_NONE (host / not joined), LINK_UP, LINK_RECONNECTING, LINK_OFFLINE.
/// out (may be null): successful reconnects so far.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_link_state(s: *mut Session, out_reconnects: *mut u64) -> i64 {
    let s = sess!(s);
    if !out_reconnects.is_null() {
        unsafe { *out_reconnects = s.sh.reconnects.load(Ordering::Acquire) };
    }
    if s.sh.offline.load(Ordering::Acquire) {
        return LINK_OFFLINE;
    }
    s.sh.link.load(Ordering::Acquire)
}

/// Offline queue: this peer's own ops that no live connection has confirmed yet (0 when every
/// local change has reached at least one peer). -1 when no peer has ever confirmed anything.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_pending_ops(s: *mut Session) -> i64 {
    let s = sess!(s);
    let me = s.sh.doc.peer_id();
    let mine = s.sh.doc.oplog_vv().get(&me).copied().unwrap_or(0) as i64;
    let acked = s.sh.acked.lock().unwrap();
    let best = acked.values().filter_map(|vv| vv.get(&me).copied()).max().map(|c| c as i64);
    match best {
        Some(b) => (mine - b).max(0),
        None if acked.is_empty() => mine,
        None => mine,
    }
}

/// Bytes of a blob already in the local store (a partial transfer resumes from here).
/// out[0] = local bytes, out[1] = 1 if complete. Returns 0, or E_IO.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_blob_local(s: *mut Session, hash: *const u8, out: *mut u64) -> i64 {
    let s = sess!(s);
    let mut h = [0u8; 32];
    h.copy_from_slice(unsafe { bytes(hash, 32) });
    let store = s.store.clone();
    let r = s.rt.block_on(async move { store.remote().local(Hash::from_bytes(h)).await });
    let Ok(info) = r else { return E_IO };
    if !out.is_null() {
        unsafe {
            *out = info.local_bytes();
            *out.add(1) = info.is_complete() as u64;
        }
    }
    0
}

/// Dump of the chat and notes maps (`notes`, `chat:<id>` sorted by id), same format as `c3d_dump`.
#[unsafe(no_mangle)]
pub extern "C" fn c3d_dump_extra(s: *mut Session, out: *mut *mut u8, out_len: *mut usize) -> i64 {
    let s = sess!(s);
    let _g = s.sh.edit.lock().unwrap();
    let doc = &s.sh.doc;
    let mut o = Vec::with_capacity(1024);
    dump_map(&mut o, "notes", &doc.get_map("notes"));
    let idx = doc.get_map("idx:chat");
    let mut keys: Vec<u64> = idx.keys().filter_map(|k| k.parse().ok()).collect();
    keys.sort();
    for k in keys {
        let name = format!("chat:{k}");
        dump_map(&mut o, &name, &doc.get_map(name.as_str()));
    }
    unsafe { out_vec(o, out, out_len) }
}
