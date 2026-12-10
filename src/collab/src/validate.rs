//! Validation of incoming remote ops (R6 T2, M3 WS-M item 3).
//!
//! A remote update is imported into a shadow copy of the document first; the ops it adds are
//! exported as Loro JSON and every op is checked against rules that Zig derives from `core` at
//! session open (field types and enum names by reflection, value ranges from the same limits
//! `core.Project.apply` enforces). Only an update whose every op passes reaches the real document.
//!
//! Rules wire format (`c3d_set_rules`): u32 nkinds, per kind: str kind, u32 nrules, per rule:
//! str key pattern (digit runs written as `#`), u8 tag + payload:
//! 1 bool · 2 int i64 min, i64 max · 3 float f64 min, f64 max, u8 flags (1 min excl, 2 max excl)
//! · 4 enum u8 nullable, u32 n, n str · 5 str u32 maxlen · 6 ref u8 allow_zero, u32 n, n str kind
//! (`media_id` = a media entity's `id`) · 7 shape points (n×3 f32) · 8 param addr (u64 owner = a
//! track or device, u32 param) · 9 bytes of exact u32 length.
use std::collections::{HashMap, HashSet};

use loro::{ContainerID, ContainerType, JsonChange, JsonMapOp, JsonMovableListOp, JsonOpContent, LoroValue};

pub enum Rule {
    Bool,
    Int(i64, i64),
    Float(f64, f64, u8),
    Enum(bool, Vec<String>),
    Str(usize),
    Ref(bool, Vec<String>),
    Pts,
    Addr,
    Bytes(usize),
}

#[derive(Default)]
pub struct Rules {
    kinds: HashMap<String, HashMap<String, Rule>>,
}

/// Every entity id ever created in this document's history, per kind, plus media ids.
#[derive(Default)]
pub struct Seen {
    pub ids: HashMap<String, HashSet<u64>>,
    pub media: HashSet<i64>,
}

impl Seen {
    fn has(&self, kind: &str, id: u64) -> bool {
        self.ids.get(kind).is_some_and(|s| s.contains(&id))
    }
    pub fn merge(&mut self, o: Seen) {
        for (k, v) in o.ids {
            self.ids.entry(k).or_default().extend(v);
        }
        self.media.extend(o.media);
    }
}

struct Rd<'a> {
    b: &'a [u8],
    p: usize,
}
impl<'a> Rd<'a> {
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let s = self.b.get(self.p..self.p.checked_add(n)?)?;
        self.p += n;
        Some(s)
    }
    fn u8(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }
    fn u32(&mut self) -> Option<u32> {
        Some(u32::from_le_bytes(self.take(4)?.try_into().ok()?))
    }
    fn i64(&mut self) -> Option<i64> {
        Some(i64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
    fn f64(&mut self) -> Option<f64> {
        Some(f64::from_le_bytes(self.take(8)?.try_into().ok()?))
    }
    fn str(&mut self) -> Option<String> {
        let n = self.u32()? as usize;
        Some(std::str::from_utf8(self.take(n)?).ok()?.to_string())
    }
    fn strs(&mut self) -> Option<Vec<String>> {
        let n = self.u32()?;
        (0..n).map(|_| self.str()).collect()
    }
}

impl Rules {
    pub fn parse(b: &[u8]) -> Option<Rules> {
        let mut r = Rd { b, p: 0 };
        let mut kinds = HashMap::new();
        for _ in 0..r.u32()? {
            let kind = r.str()?;
            let mut m = HashMap::new();
            for _ in 0..r.u32()? {
                let key = r.str()?;
                let rule = match r.u8()? {
                    1 => Rule::Bool,
                    2 => Rule::Int(r.i64()?, r.i64()?),
                    3 => Rule::Float(r.f64()?, r.f64()?, r.u8()?),
                    4 => Rule::Enum(r.u8()? != 0, r.strs()?),
                    5 => Rule::Str(r.u32()? as usize),
                    6 => Rule::Ref(r.u8()? != 0, r.strs()?),
                    7 => Rule::Pts,
                    8 => Rule::Addr,
                    9 => Rule::Bytes(r.u32()? as usize),
                    _ => return None,
                };
                m.insert(key, rule);
            }
            kinds.insert(kind, m);
        }
        (r.p == b.len()).then_some(Rules { kinds })
    }
}

/// `eq12.gain_db` -> `eq#.gain_db`
fn pattern(key: &str) -> String {
    let mut out = String::with_capacity(key.len());
    let mut in_digits = false;
    for c in key.chars() {
        if c.is_ascii_digit() {
            if !in_digits {
                out.push('#');
            }
            in_digits = true;
        } else {
            out.push(c);
            in_digits = false;
        }
    }
    out
}

fn digits(s: &str) -> bool {
    !s.is_empty() && s.len() <= 20 && s.bytes().all(|c| c.is_ascii_digit())
}
fn hexn(s: &str, n: usize) -> bool {
    s.len() == n && s.bytes().all(|c| c.is_ascii_hexdigit())
}

/// Which entity a root map belongs to: ("project", "") or (kind, id) or ("idx", kind).
fn classify_map<'a>(rules: &Rules, name: &'a str) -> Option<(&'a str, &'a str)> {
    if name == "project" {
        return Some(("project", ""));
    }
    if name == "notes" {
        return Some(("notes", ""));
    }
    let (a, b) = name.split_once(':')?;
    if a == "idx" {
        return (rules.kinds.contains_key(b) || b == "chat").then_some(("idx", b));
    }
    if a == "chat" {
        return digits(b).then_some(("chat", b));
    }
    if !rules.kinds.contains_key(a) || a == "project" {
        return None;
    }
    let ok = match a {
        "media" => hexn(b, 64) || (b.starts_with("id") && digits(&b[2..])),
        "blob" => hexn(b, 32),
        _ => digits(b),
    };
    ok.then_some((a, b))
}

fn order_list_ok(name: &str) -> bool {
    if name == "order:tracks" || name == "order:scenes" {
        return true;
    }
    let mut it = name.splitn(3, ':');
    matches!((it.next(), it.next(), it.next()), (Some("order"), Some(sub), Some(id))
        if ["clips", "devices", "lanes", "auto_lanes", "auto_points", "modulators", "routes", "midi_clips", "notes", "warp_markers", "playlists", "gain_points", "tune_notes", "zones", "pads", "transients"].contains(&sub) && digits(id))
}

fn id_value(v: &LoroValue) -> bool {
    matches!(v, LoroValue::String(s) if digits(s))
}

fn pts_ok(b: &[u8]) -> bool {
    if b.len() % 12 != 0 || b.len() / 12 < 2 || b.len() / 12 > 32 {
        return false;
    }
    let mut prev = -1f32;
    for p in b.chunks_exact(12) {
        let f = |i: usize| f32::from_le_bytes(p[i..i + 4].try_into().unwrap());
        let (x, y, bend) = (f(0), f(4), f(8));
        if !((0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y) && (-1.0..=1.0).contains(&bend)) || x < prev {
            return false;
        }
        prev = x;
    }
    true
}

fn check(rule: &Rule, v: &LoroValue, seen: &Seen) -> bool {
    match (rule, v) {
        (Rule::Bool, LoroValue::Bool(_)) => true,
        (Rule::Int(lo, hi), LoroValue::I64(i)) => lo <= i && i <= hi,
        (Rule::Float(lo, hi, fl), LoroValue::Double(d)) => {
            d.is_finite() && (if fl & 1 != 0 { d > lo } else { d >= lo }) && (if fl & 2 != 0 { d < hi } else { d <= hi })
        }
        (Rule::Enum(true, _), LoroValue::Null) => true,
        (Rule::Enum(_, names), LoroValue::String(s)) => names.iter().any(|n| n == s.as_str()),
        (Rule::Str(max), LoroValue::String(s)) => s.len() <= *max,
        (Rule::Ref(zero, kinds), LoroValue::I64(i)) => {
            (*zero && *i == 0) || kinds.iter().any(|k| if k == "media_id" { seen.media.contains(i) } else { seen.has(k, *i as u64) })
        }
        (Rule::Pts, LoroValue::Binary(b)) => pts_ok(b),
        (Rule::Addr, LoroValue::Binary(b)) => {
            b.len() == 12 && {
                let owner = u64::from_le_bytes(b[0..8].try_into().unwrap());
                seen.has("track", owner) || seen.has("device", owner) || seen.has("pad", owner)
            }
        }
        (Rule::Bytes(n), LoroValue::Binary(b)) => b.len() == *n,
        _ => false,
    }
}

/// Entity creations (and media ids) in a batch of changes, valid or not.
pub fn collect(changes: &[JsonChange]) -> Seen {
    let mut s = Seen::default();
    for ch in changes {
        for op in &ch.ops {
            let ContainerID::Root { name, container_type: ContainerType::Map } = &op.container else { continue };
            let JsonOpContent::Map(JsonMapOp::Insert { key, value }) = &op.content else { continue };
            if let Some(kind) = name.strip_prefix("idx:") {
                if let Ok(id) = key.parse::<u64>() {
                    s.ids.entry(kind.to_string()).or_default().insert(id);
                }
            } else if name.starts_with("media:") && key == "id" {
                if let LoroValue::I64(i) = value {
                    s.media.insert(*i);
                }
            }
        }
    }
    s
}

/// What a failing op touched, so the session can repair the merged state (lib.rs `repair`).
pub enum Offence {
    /// A bad value at `key` of the root map `name` (or any key of an unknown map).
    Map { name: String, key: String },
    /// An order list holding a non-id, or a list that is not an order list.
    List { name: String },
    /// An op on an unexpected root container (not a map or movable list).
    Other { name: String, ty: ContainerType },
    /// An op inside a nested container; repairing the op that attached it is enough.
    Nested,
}

/// Is `value` allowed at `key` of root map `name`? (Same rules as `validate`.)
pub fn map_value_ok(rules: &Rules, seen: &Seen, name: &str, key: &str, value: &LoroValue) -> bool {
    let Some((kind, _)) = classify_map(rules, name) else { return false };
    if kind == "idx" {
        return matches!(value, LoroValue::Bool(true));
    }
    if kind != "project" && kind != "notes" && key == "del" {
        return matches!(value, LoroValue::Bool(_));
    }
    if let Some(r) = side_rule(kind, key) {
        return check(&r, value, seen);
    }
    match rules.kinds[kind].get(pattern(key).as_str()) {
        Some(r) => check(r, value, seen),
        None => false,
    }
}

/// Chat messages and project notes (polish §5): not core entities, fixed rules.
fn side_rule(kind: &str, key: &str) -> Option<Rule> {
    Some(match (kind, key) {
        ("chat", "user" | "name") | ("notes", "by") => Rule::Str(64),
        ("chat", "text") => Rule::Str(4000),
        ("chat", "ts") | ("notes", "ts") => Rule::Int(0, i64::MAX),
        ("notes", "text") => Rule::Str(16_000),
        ("chat" | "notes", _) => return Some(Rule::Bytes(usize::MAX)), // never matches a value
        _ => return None,
    })
}

/// Entity kind of a root map (`track:12` → "track"), None for project, idx and unknown maps.
pub fn entity_kind<'a>(rules: &Rules, name: &'a str) -> Option<(&'a str, &'a str)> {
    classify_map(rules, name).filter(|(k, _)| *k != "project" && *k != "idx")
}

pub fn is_known_map(rules: &Rules, name: &str) -> bool {
    classify_map(rules, name).is_some()
}

pub fn is_order_list(name: &str) -> bool {
    order_list_ok(name)
}

pub fn is_id_value(v: &LoroValue) -> bool {
    id_value(v)
}

fn check_op(rules: &Rules, seen: &Seen, op: &loro::JsonOp) -> Result<(), (String, Offence)> {
    let ContainerID::Root { name, container_type } = &op.container else {
        return Err((format!("nested container {}", op.container), Offence::Nested));
    };
    let name = name.to_string();
    match (container_type, &op.content) {
        (ContainerType::MovableList, JsonOpContent::MovableList(lop)) => {
            if !order_list_ok(&name) {
                return Err((format!("unknown list {name}"), Offence::List { name }));
            }
            let ok = match lop {
                JsonMovableListOp::Insert { value, .. } => value.iter().all(id_value),
                JsonMovableListOp::Set { value, .. } => id_value(value),
                _ => true,
            };
            if !ok {
                return Err((format!("bad id in {name}"), Offence::List { name }));
            }
        }
        (ContainerType::Map, JsonOpContent::Map(mop)) => {
            let key = match mop {
                JsonMapOp::Insert { key, .. } | JsonMapOp::Delete { key } => key.to_string(),
            };
            if classify_map(rules, &name).is_none() {
                return Err((format!("unknown map {name}"), Offence::Map { name, key }));
            }
            let JsonMapOp::Insert { value, .. } = mop else { return Ok(()) };
            if !map_value_ok(rules, seen, &name, &key, value) {
                return Err((format!("{name}.{key} = {value:?}"), Offence::Map { name, key }));
            }
        }
        (ty, _) => return Err((format!("unexpected op on {name}"), Offence::Other { name, ty: *ty })),
    }
    Ok(())
}

/// Every failing op of a remote batch (empty = valid) and the first reason. `seen` must already
/// include `collect(changes)`.
pub fn offences(rules: &Rules, seen: &Seen, changes: &[JsonChange]) -> (Vec<Offence>, String) {
    let mut out = Vec::new();
    let mut first = String::new();
    for ch in changes {
        for op in &ch.ops {
            if let Err((why, o)) = check_op(rules, seen, op) {
                if first.is_empty() {
                    first = why;
                }
                out.push(o);
            }
        }
    }
    (out, first)
}
