//! R6 CRDT scale benchmark: the same toy-project workload on Loro, Automerge and Yrs.
//! Usage: crdt-bench <loro|automerge|yrs> build <file>   -> builds project, writes snapshot
//!        crdt-bench <loro|automerge|yrs> load  <file>   -> load time, peak RSS, remote-apply cost
//! Each phase runs in its own process so peak RSS is per library and per phase.
use std::time::Instant;

const TRACKS: usize = 200;
const CLIPS: usize = 50; // per track -> 10k clips
const LANES: usize = 4; // automation lanes per track
const PTS: usize = 250; // points per lane -> 200k points
const KNOBS: usize = 20_000; // committed knob changes after the build (history growth)
const REMOTE: usize = 1_000; // single-knob remote updates applied to the loaded doc

fn rss_mb() -> f64 {
    let mut ru: libc::rusage = unsafe { std::mem::zeroed() };
    unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut ru) };
    ru.ru_maxrss as f64 / (1024.0 * 1024.0) // macOS: bytes
}

fn rnd(i: usize) -> usize {
    (i.wrapping_mul(2654435761)) % TRACKS
}

// ------------------------------------------------------------ Loro
mod l {
    use super::*;
    use loro::{ExportMode, LoroDoc, LoroMap, LoroValue, ValueOrContainer};
    pub fn track(doc: &LoroDoc, i: usize) -> LoroMap {
        match doc.get_movable_list("tracks").get(i) {
            Some(ValueOrContainer::Container(loro::Container::Map(m))) => m,
            _ => unreachable!(),
        }
    }
    pub fn knob(doc: &LoroDoc, i: usize) {
        let m = track(doc, rnd(i));
        let mixer = match m.get("mixer") {
            Some(ValueOrContainer::Container(loro::Container::Map(m))) => m,
            _ => unreachable!(),
        };
        mixer.insert("vol", -(i as f64 % 60.0)).unwrap();
        doc.commit();
    }
    pub fn build() -> Vec<u8> {
        let doc = LoroDoc::new();
        let tracks = doc.get_movable_list("tracks");
        for t in 0..TRACKS {
            let m = tracks.push_container(LoroMap::new()).unwrap();
            m.insert("name", format!("Track {t}")).unwrap();
            let mixer = m.insert_container("mixer", LoroMap::new()).unwrap();
            mixer.insert("vol", 0.0).unwrap();
            mixer.insert("pan", 0.0).unwrap();
            let clips = m.insert_container("clips", LoroMap::new()).unwrap();
            for c in 0..CLIPS {
                let cm = clips.insert_container(&format!("c{c}"), LoroMap::new()).unwrap();
                cm.insert("start", (c * 4) as f64).unwrap();
                cm.insert("len", 4.0).unwrap();
                cm.insert("media", "blake3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789ab").unwrap();
            }
            let auto = m.insert_container("automation", LoroMap::new()).unwrap();
            for ln in 0..LANES {
                let lane = auto.insert_container(&format!("p{ln}"), LoroMap::new()).unwrap();
                let flat = std::env::var("FLAT").is_ok();
                for p in 0..PTS {
                    if flat {
                        // point = immutable plain value [t, v]; edit = replace the entry (LWW)
                        let v: Vec<LoroValue> = vec![(p as f64 * 0.25).into(), ((p % 100) as f64 / 100.0).into()];
                        lane.insert(&format!("a{p}"), v).unwrap();
                        continue;
                    }
                    let pm = lane.insert_container(&format!("a{p}"), LoroMap::new()).unwrap();
                    pm.insert("t", p as f64 * 0.25).unwrap();
                    pm.insert("v", LoroValue::from((p % 100) as f64 / 100.0)).unwrap();
                }
            }
            doc.commit();
        }
        for i in 0..KNOBS {
            knob(&doc, i);
        }
        let shallow = doc.export(ExportMode::shallow_snapshot(&doc.oplog_frontiers())).unwrap();
        eprintln!("loro shallow snapshot (no history): {} bytes", shallow.len());
        doc.export(ExportMode::Snapshot).unwrap()
    }
    pub fn touch(d: &LoroDoc) -> usize {
        format!("{:?}", d.get_deep_value()).len()
    }
    pub fn load(b: &[u8]) -> LoroDoc {
        let d = LoroDoc::new();
        d.import(b).unwrap();
        d
    }
    pub fn remote(a: &LoroDoc, b: &LoroDoc) -> (f64, usize) {
        let mut t = 0.0;
        let mut bytes = 0;
        for i in 0..REMOTE {
            let vv = a.oplog_vv();
            knob(a, KNOBS + i);
            let u = a.export(ExportMode::updates(&vv)).unwrap();
            bytes += u.len();
            let s = Instant::now();
            b.import(&u).unwrap();
            t += s.elapsed().as_secs_f64();
        }
        (t, bytes)
    }
}

// ------------------------------------------------------------ Automerge
mod am {
    use super::*;
    use automerge::{AutoCommit, ObjType, ReadDoc, ROOT, transaction::Transactable};
    fn obj(doc: &AutoCommit, parent: &automerge::ObjId, key: impl Into<automerge::Prop>) -> automerge::ObjId {
        doc.get(parent, key).unwrap().unwrap().1
    }
    pub fn knob(doc: &mut AutoCommit, i: usize) {
        let tracks = obj(doc, &ROOT, "tracks");
        let t = obj(doc, &tracks, rnd(i));
        let mixer = obj(doc, &t, "mixer");
        doc.put(&mixer, "vol", -(i as f64 % 60.0)).unwrap();
        doc.commit();
    }
    pub fn build() -> Vec<u8> {
        let mut doc = AutoCommit::new();
        let tracks = doc.put_object(ROOT, "tracks", ObjType::List).unwrap();
        for t in 0..TRACKS {
            let m = doc.insert_object(&tracks, t, ObjType::Map).unwrap();
            doc.put(&m, "name", format!("Track {t}")).unwrap();
            let mixer = doc.put_object(&m, "mixer", ObjType::Map).unwrap();
            doc.put(&mixer, "vol", 0.0).unwrap();
            doc.put(&mixer, "pan", 0.0).unwrap();
            let clips = doc.put_object(&m, "clips", ObjType::Map).unwrap();
            for c in 0..CLIPS {
                let cm = doc.put_object(&clips, format!("c{c}"), ObjType::Map).unwrap();
                doc.put(&cm, "start", (c * 4) as f64).unwrap();
                doc.put(&cm, "len", 4.0).unwrap();
                doc.put(&cm, "media", "blake3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789ab").unwrap();
            }
            let auto = doc.put_object(&m, "automation", ObjType::Map).unwrap();
            for ln in 0..LANES {
                let lane = doc.put_object(&auto, format!("p{ln}"), ObjType::Map).unwrap();
                for p in 0..PTS {
                    let pm = doc.put_object(&lane, format!("a{p}"), ObjType::Map).unwrap();
                    doc.put(&pm, "t", p as f64 * 0.25).unwrap();
                    doc.put(&pm, "v", (p % 100) as f64 / 100.0).unwrap();
                }
            }
            doc.commit();
        }
        for i in 0..KNOBS {
            knob(&mut doc, i);
        }
        doc.save()
    }
    pub fn touch(d: &AutoCommit) -> usize {
        format!("{:?}", automerge::AutoSerde::from(d)).len()
    }
    pub fn load(b: &[u8]) -> AutoCommit {
        AutoCommit::load(b).unwrap()
    }
    pub fn remote(a: &mut AutoCommit, b: &mut AutoCommit) -> (f64, usize) {
        let mut t = 0.0;
        let mut bytes = 0;
        for i in 0..REMOTE {
            let heads = a.get_heads();
            knob(a, KNOBS + i);
            let u = a.save_after(&heads);
            bytes += u.len();
            let s = Instant::now();
            b.load_incremental(&u).unwrap();
            t += s.elapsed().as_secs_f64();
        }
        (t, bytes)
    }
}

// ------------------------------------------------------------ Yrs
mod y {
    use super::*;
    use yrs::updates::decoder::Decode;
    use yrs::{Array, Doc, Map, MapPrelim, MapRef, ReadTxn, StateVector, Transact, Update};
    fn mixer(tracks: &yrs::ArrayRef, txn: &impl ReadTxn, i: usize) -> MapRef {
        let Some(yrs::Out::YMap(t)) = tracks.get(txn, rnd(i) as u32) else { unreachable!() };
        let Some(yrs::Out::YMap(m)) = t.get(txn, "mixer") else { unreachable!() };
        m
    }
    pub fn knob(doc: &Doc, i: usize) {
        let tracks = doc.get_or_insert_array("tracks");
        let mx = { let txn = doc.transact(); mixer(&tracks, &txn, i) };
        let mut txn = doc.transact_mut();
        mx.insert(&mut txn, "vol", -(i as f64 % 60.0));
    }
    pub fn build() -> Vec<u8> {
        let doc = Doc::new();
        let tracks = doc.get_or_insert_array("tracks");
        for t in 0..TRACKS {
            let mut txn = doc.transact_mut();
            let m = tracks.push_back(&mut txn, MapPrelim::default());
            m.insert(&mut txn, "name", format!("Track {t}"));
            let mixer = m.insert(&mut txn, "mixer", MapPrelim::default());
            mixer.insert(&mut txn, "vol", 0.0);
            mixer.insert(&mut txn, "pan", 0.0);
            let clips = m.insert(&mut txn, "clips", MapPrelim::default());
            for c in 0..CLIPS {
                let cm = clips.insert(&mut txn, format!("c{c}"), MapPrelim::default());
                cm.insert(&mut txn, "start", (c * 4) as f64);
                cm.insert(&mut txn, "len", 4.0);
                cm.insert(&mut txn, "media", "blake3:0123456789abcdef0123456789abcdef0123456789abcdef0123456789ab");
            }
            let auto = m.insert(&mut txn, "automation", MapPrelim::default());
            for ln in 0..LANES {
                let lane = auto.insert(&mut txn, format!("p{ln}"), MapPrelim::default());
                for p in 0..PTS {
                    let pm = lane.insert(&mut txn, format!("a{p}"), MapPrelim::default());
                    pm.insert(&mut txn, "t", p as f64 * 0.25);
                    pm.insert(&mut txn, "v", (p % 100) as f64 / 100.0);
                }
            }
        }
        for i in 0..KNOBS {
            knob(&doc, i);
        }
        doc.transact().encode_state_as_update_v1(&StateVector::default())
    }
    pub fn touch(d: &Doc) -> usize {
        use yrs::types::ToJson;
        let arr = d.get_or_insert_array("tracks");
        let txn = d.transact();
        format!("{:?}", arr.to_json(&txn)).len()
    }
    pub fn load(b: &[u8]) -> Doc {
        let d = Doc::new();
        d.transact_mut().apply_update(Update::decode_v1(b).unwrap()).unwrap();
        d
    }
    pub fn remote(a: &Doc, b: &Doc) -> (f64, usize) {
        let mut t = 0.0;
        let mut bytes = 0;
        for i in 0..REMOTE {
            let sv = a.transact().state_vector();
            knob(a, KNOBS + i);
            let u = a.transact().encode_diff_v1(&sv);
            bytes += u.len();
            let s = Instant::now();
            b.transact_mut().apply_update(Update::decode_v1(&u).unwrap()).unwrap();
            t += s.elapsed().as_secs_f64();
        }
        (t, bytes)
    }
}

fn main() {
    let a: Vec<String> = std::env::args().collect();
    let (lib, phase, file) = (a[1].as_str(), a[2].as_str(), a[3].as_str());
    match phase {
        "build" => {
            let s = Instant::now();
            let bytes = match lib {
                "loro" => l::build(),
                "automerge" => am::build(),
                "yrs" => y::build(),
                _ => panic!("lib"),
            };
            let ms = s.elapsed().as_secs_f64() * 1e3;
            std::fs::write(file, &bytes).unwrap();
            println!("{lib} build: {ms:.0} ms, snapshot {} bytes, peak RSS {:.0} MB", bytes.len(), rss_mb());
        }
        "load" => {
            let bytes = std::fs::read(file).unwrap();
            let s = Instant::now();
            macro_rules! run {
                ($m:ident) => {{
                    #[allow(unused_mut)]
                    let mut b = $m::load(&bytes);
                    let ms = s.elapsed().as_secs_f64() * 1e3;
                    let s2 = Instant::now();
                    let n = $m::touch(&b);
                    let ms2 = s2.elapsed().as_secs_f64() * 1e3;
                    let rss = rss_mb();
                    #[allow(unused_mut)]
                    let mut src = $m::load(&bytes);
                    let (t, ub) = $m::remote(&mut src, &mut b);
                    println!(
                        "{lib} load: {ms:.0} ms + materialize full state {ms2:.0} ms ({n} chars), peak RSS {rss:.0} MB; remote knob update: {:.1} us avg apply, {:.0} B avg size",
                        t / REMOTE as f64 * 1e6,
                        ub as f64 / REMOTE as f64
                    );
                }};
            }
            match lib {
                "loro" => run!(l),
                "automerge" => run!(am),
                "yrs" => run!(y),
                _ => panic!("lib"),
            }
        }
        _ => panic!("phase"),
    }
}
