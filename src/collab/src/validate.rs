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
//!
//! ## Mixed versions (R32, docs/SPEC.md §9 "Compatibility")
//! Every peer declares its full rule set in the document (`schema:<id>` map, key `rules`, in the
//! length-prefixed *declaration* format below, plus `idx:schema`), before any of its data reaches
//! another peer. A receiver checks a value with its **own** rules first. A key, entity kind or order
//! list it does not know is checked with the **declared** rules of the other builds instead, and
//! kept untouched; so is a new enum value or a fixed blob of another length on a key it knows (the
//! Zig side shows such an entity as a "needs a newer 3DAW" placeholder). Only values no build
//! declared are offences.
//!
//! Declaration format: "3DR1", u32 nkinds, per kind: str kind, u32 nkeys, per key: str key pattern,
//! u32 nalts, per alt: u8 tag, u32 payload length, payload (tags as above, 10 = any bytes);
//! then u32 nlists, n × str order-list sub-kind. Unknown tags are skipped (they accept any value).
use std::collections::{HashMap, HashSet};

use loro::{ContainerID, ContainerType, JsonChange, JsonMapOp, JsonMovableListOp, JsonOpContent, LoroValue};

#[derive(Clone, PartialEq, Debug)]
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
    /// Builtin: bytes of any length (schema declarations).
    AnyBytes,
    /// A rule type from a newer build's declaration: accepts any value.
    Unknown,
}

/// Order lists every build since the first release knows (`order:<sub>:<track id>`).
pub const BASE_LISTS: [&str; 18] = ["clips", "devices", "lanes", "auto_lanes", "auto_points", "modulators", "routes", "midi_clips", "notes", "warp_markers", "playlists", "gain_points", "tune_notes", "zones", "pads", "transients", "blocks", "fx_clips"];

#[derive(Default, Clone)]
pub struct Rules {
    /// kind -> key pattern -> alternatives (one for our own rules; declared rules may add more)
    kinds: HashMap<String, HashMap<String, Vec<Rule>>>,
    /// order-list sub-kinds (`order:<sub>:<id>`)
    lists: HashSet<String>,
}

/// What a check sees: our own rules, the union of every build's declared rules, entity ids.
pub struct Ctx<'a> {
    pub own: &'a Rules,
    pub decl: &'a Rules,
    pub seen: &'a Seen,
}

/// Every entity id ever created in this document's history, per kind, plus media ids.
#[derive(Default)]
pub struct Seen {
    pub ids: HashMap<String, HashSet<u64>>,
    pub media: HashSet<i64>,
    /// Schema declarations found in a batch (`collect`); moved into the session's union.
    pub decls: Vec<Rules>,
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
        self.decls.extend(o.decls);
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

fn rule_payload(tag: u8, r: &mut Rd) -> Option<Rule> {
    Some(match tag {
        1 => Rule::Bool,
        2 => Rule::Int(r.i64()?, r.i64()?),
        3 => Rule::Float(r.f64()?, r.f64()?, r.u8()?),
        4 => Rule::Enum(r.u8()? != 0, r.strs()?),
        5 => Rule::Str(r.u32()? as usize),
        6 => Rule::Ref(r.u8()? != 0, r.strs()?),
        7 => Rule::Pts,
        8 => Rule::Addr,
        9 => Rule::Bytes(r.u32()? as usize),
        10 => Rule::AnyBytes,
        _ => return None,
    })
}

fn put_u32(o: &mut Vec<u8>, v: u32) {
    o.extend_from_slice(&v.to_le_bytes());
}
fn put_str(o: &mut Vec<u8>, s: &str) {
    put_u32(o, s.len() as u32);
    o.extend_from_slice(s.as_bytes());
}
fn put_strs(o: &mut Vec<u8>, v: &[String]) {
    put_u32(o, v.len() as u32);
    for s in v {
        put_str(o, s);
    }
}

fn encode_rule(o: &mut Vec<u8>, rule: &Rule) -> Option<()> {
    let mut p = Vec::new();
    let tag = match rule {
        Rule::Bool => 1,
        Rule::Int(a, b) => {
            p.extend_from_slice(&a.to_le_bytes());
            p.extend_from_slice(&b.to_le_bytes());
            2
        }
        Rule::Float(a, b, f) => {
            p.extend_from_slice(&a.to_le_bytes());
            p.extend_from_slice(&b.to_le_bytes());
            p.push(*f);
            3
        }
        Rule::Enum(n, v) => {
            p.push(*n as u8);
            put_strs(&mut p, v);
            4
        }
        Rule::Str(m) => {
            put_u32(&mut p, (*m).min(u32::MAX as usize) as u32);
            5
        }
        Rule::Ref(z, v) => {
            p.push(*z as u8);
            put_strs(&mut p, v);
            6
        }
        Rule::Pts => 7,
        Rule::Addr => 8,
        Rule::Bytes(n) => {
            put_u32(&mut p, (*n).min(u32::MAX as usize) as u32);
            9
        }
        Rule::AnyBytes => 10,
        Rule::Unknown => return None, // never re-declared
    };
    o.push(tag);
    put_u32(o, p.len() as u32);
    o.extend_from_slice(&p);
    Some(())
}

impl Rules {
    /// Our own rules from the Zig blob (`schema.rules`), plus the builtin side maps and lists.
    pub fn parse(b: &[u8]) -> Option<Rules> {
        let mut r = Rd { b, p: 0 };
        let mut kinds = HashMap::new();
        for _ in 0..r.u32()? {
            let kind = r.str()?;
            let mut m = HashMap::new();
            for _ in 0..r.u32()? {
                let key = r.str()?;
                let tag = r.u8()?;
                let rule = rule_payload(tag, &mut r)?;
                m.insert(key, vec![rule]);
            }
            kinds.insert(kind, m);
        }
        if r.p != b.len() {
            return None;
        }
        let mut rules = Rules { kinds, lists: BASE_LISTS.iter().map(|s| s.to_string()).collect() };
        rules.add_builtins();
        Some(rules)
    }

    /// Chat messages, project notes (polish §5) and schema declarations: not core entities.
    fn add_builtins(&mut self) {
        let one = |v: &[(&str, Rule)]| -> HashMap<String, Vec<Rule>> { v.iter().map(|(k, r)| (k.to_string(), vec![r.clone()])).collect() };
        self.kinds.insert("chat".into(), one(&[("user", Rule::Str(64)), ("name", Rule::Str(64)), ("text", Rule::Str(4000)), ("ts", Rule::Int(0, i64::MAX))]));
        self.kinds.insert("notes".into(), one(&[("by", Rule::Str(64)), ("text", Rule::Str(16_000)), ("ts", Rule::Int(0, i64::MAX))]));
        self.kinds.insert("schema".into(), one(&[("rules", Rule::AnyBytes), ("version", Rule::Str(64)), ("build", Rule::Str(128))]));
    }

    /// Union: every alternative of `o` that is not already here.
    pub fn merge(&mut self, o: &Rules) {
        for (kind, keys) in &o.kinds {
            let mine = self.kinds.entry(kind.clone()).or_default();
            for (key, alts) in keys {
                let m = mine.entry(key.clone()).or_default();
                for a in alts {
                    if !m.contains(a) {
                        m.push(a.clone());
                    }
                }
            }
        }
        self.lists.extend(o.lists.iter().cloned());
    }

    /// The declaration blob (see the module docs), deterministic (sorted).
    pub fn encode_decl(&self) -> Vec<u8> {
        let mut o = b"3DR1".to_vec();
        let mut kinds: Vec<&String> = self.kinds.keys().collect();
        kinds.sort();
        put_u32(&mut o, kinds.len() as u32);
        for k in kinds {
            put_str(&mut o, k);
            let m = &self.kinds[k];
            let mut keys: Vec<&String> = m.keys().collect();
            keys.sort();
            put_u32(&mut o, keys.len() as u32);
            for key in keys {
                put_str(&mut o, key);
                let alts: Vec<&Rule> = m[key].iter().filter(|r| **r != Rule::Unknown).collect();
                put_u32(&mut o, alts.len() as u32);
                for a in alts {
                    encode_rule(&mut o, a);
                }
            }
        }
        let mut lists: Vec<&String> = self.lists.iter().collect();
        lists.sort();
        put_u32(&mut o, lists.len() as u32);
        for l in lists {
            put_str(&mut o, l);
        }
        o
    }

    /// Parse another build's declaration. Rule types this build does not know accept anything.
    pub fn parse_decl(b: &[u8]) -> Option<Rules> {
        if b.get(0..4)? != b"3DR1" {
            return None;
        }
        let mut r = Rd { b, p: 4 };
        let mut rules = Rules::default();
        for _ in 0..r.u32()? {
            let kind = r.str()?;
            let mut m: HashMap<String, Vec<Rule>> = HashMap::new();
            for _ in 0..r.u32()? {
                let key = r.str()?;
                let mut alts = Vec::new();
                for _ in 0..r.u32()? {
                    let tag = r.u8()?;
                    let n = r.u32()? as usize;
                    let payload = r.take(n)?;
                    let mut pr = Rd { b: payload, p: 0 };
                    alts.push(rule_payload(tag, &mut pr).unwrap_or(Rule::Unknown));
                }
                m.insert(key, alts);
            }
            rules.kinds.insert(kind, m);
        }
        for _ in 0..r.u32()? {
            rules.lists.insert(r.str()?);
        }
        Some(rules) // trailing bytes: a newer declaration format, ignored
    }

    pub fn has_kind(&self, k: &str) -> bool {
        self.kinds.contains_key(k)
    }

    /// D200: every entity kind declared here (excluding root/side maps), for dynamic `c3d_dump`.
    pub fn entity_kinds(&self) -> Vec<String> {
        self.kinds
            .keys()
            .filter(|k| !matches!(k.as_str(), "project" | "chat" | "notes" | "schema"))
            .cloned()
            .collect()
    }

    /// D200: every per-track order-list sub-kind declared here, for dynamic `c3d_dump`.
    pub fn order_subs(&self) -> Vec<String> {
        self.lists.iter().cloned().collect()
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

impl Ctx<'_> {
    fn knows_kind(&self, k: &str) -> bool {
        self.own.has_kind(k) || self.decl.has_kind(k)
    }
}

/// Which entity a root map belongs to: ("project", "") or (kind, id) or ("idx", kind).
fn classify_map<'a>(cx: &Ctx, name: &'a str) -> Option<(&'a str, &'a str)> {
    if name == "project" {
        return Some(("project", ""));
    }
    if name == "notes" {
        return Some(("notes", ""));
    }
    let (a, b) = name.split_once(':')?;
    if a == "idx" {
        return (cx.knows_kind(b) && b != "project" && b != "notes").then_some(("idx", b));
    }
    if !cx.knows_kind(a) || a == "project" || a == "notes" {
        return None;
    }
    let ok = match a {
        "media" => hexn(b, 64) || (b.starts_with("id") && digits(&b[2..])),
        "blob" => hexn(b, 32),
        "schema" => hexn(b, 64),
        _ => digits(b),
    };
    ok.then_some((a, b))
}

fn order_list_ok(cx: &Ctx, name: &str) -> bool {
    if name == "order:tracks" || name == "order:scenes" {
        return true;
    }
    let mut it = name.splitn(3, ':');
    matches!((it.next(), it.next(), it.next()), (Some("order"), Some(sub), Some(id))
        if (cx.own.lists.contains(sub) || cx.decl.lists.contains(sub)) && digits(id))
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
        (Rule::AnyBytes, LoroValue::Binary(_)) => true,
        (Rule::Unknown, _) => true,
        _ => false,
    }
}

/// Is `v` allowed at `key` of an entity of `kind`? Our own rule decides for a key we know, except
/// that a newer build may add enum values, resize a fixed blob or allow longer text (kept, shown as
/// a placeholder). A key we do not know is checked with the declared rules.
fn value_ok(cx: &Ctx, kind: &str, key: &str, v: &LoroValue) -> bool {
    let pat = pattern(key);
    let declared = || cx.decl.kinds.get(kind).and_then(|m| m.get(pat.as_str())).into_iter().flatten();
    match cx.own.kinds.get(kind).and_then(|m| m.get(pat.as_str())) {
        Some(alts) => {
            if alts.iter().any(|r| check(r, v, cx.seen)) {
                return true;
            }
            let growable = alts.iter().any(|r| matches!((r, v), (Rule::Enum(..), LoroValue::String(_)) | (Rule::Bytes(_), LoroValue::Binary(_)) | (Rule::Str(_), LoroValue::String(_))));
            growable && declared().any(|r| check(r, v, cx.seen))
        }
        None => declared().any(|r| check(r, v, cx.seen)),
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
            } else if name.starts_with("schema:") && key == "rules" {
                if let LoroValue::Binary(b) = value {
                    if let Some(r) = Rules::parse_decl(b) {
                        s.decls.push(r);
                    }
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
pub fn map_value_ok(cx: &Ctx, name: &str, key: &str, value: &LoroValue) -> bool {
    let Some((kind, _)) = classify_map(cx, name) else { return false };
    if kind == "idx" {
        return matches!(value, LoroValue::Bool(true));
    }
    if kind != "project" && kind != "notes" && key == "del" {
        return matches!(value, LoroValue::Bool(_));
    }
    value_ok(cx, kind, key, value)
}

/// Entity kind of a root map (`track:12` → "track"), None for project, idx and unknown maps.
pub fn entity_kind<'a>(cx: &Ctx, name: &'a str) -> Option<(&'a str, &'a str)> {
    classify_map(cx, name).filter(|(k, _)| *k != "project" && *k != "idx")
}

pub fn is_known_map(cx: &Ctx, name: &str) -> bool {
    classify_map(cx, name).is_some()
}

pub fn is_order_list(cx: &Ctx, name: &str) -> bool {
    order_list_ok(cx, name)
}

pub fn is_id_value(v: &LoroValue) -> bool {
    id_value(v)
}

fn check_op(cx: &Ctx, op: &loro::JsonOp) -> Result<(), (String, Offence)> {
    let ContainerID::Root { name, container_type } = &op.container else {
        return Err((format!("nested container {}", op.container), Offence::Nested));
    };
    let name = name.to_string();
    match (container_type, &op.content) {
        (ContainerType::MovableList, JsonOpContent::MovableList(lop)) => {
            if !order_list_ok(cx, &name) {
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
            if classify_map(cx, &name).is_none() {
                return Err((format!("unknown map {name}"), Offence::Map { name, key }));
            }
            let JsonMapOp::Insert { value, .. } = mop else { return Ok(()) };
            if !map_value_ok(cx, &name, &key, value) {
                return Err((format!("{name}.{key} = {value:?}"), Offence::Map { name, key }));
            }
        }
        (ty, _) => return Err((format!("unexpected op on {name}"), Offence::Other { name, ty: *ty })),
    }
    Ok(())
}

/// Every failing op of a remote batch (empty = valid) and the first reason. `cx.seen` must already
/// include `collect(changes)` and `cx.decl` its declarations.
pub fn offences(cx: &Ctx, changes: &[JsonChange]) -> (Vec<Offence>, String) {
    let mut out = Vec::new();
    let mut first = String::new();
    for ch in changes {
        for op in &ch.ops {
            if let Err((why, o)) = check_op(cx, op) {
                if first.is_empty() {
                    first = why;
                }
                out.push(o);
            }
        }
    }
    (out, first)
}
