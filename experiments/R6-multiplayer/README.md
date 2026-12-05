# R6 experiment: multiplayer (Loro CRDT + iroh, driven from Zig)

Report: [`docs/research/R6-multiplayer.md`](../../docs/research/R6-multiplayer.md).

| Path | What |
|---|---|
| `collab/` | Rust staticlib `libcollab.a`: one Loro doc (project), one Loro `EphemeralStore` (presence, knob-drag previews), one iroh endpoint. C ABI in `include/collab.h`. |
| `peer.zig` | Zig process that links `libcollab.a` and runs a scripted concurrent-edit scenario as role A (host) or B (joiner). |
| `run.sh` | Starts A and B as two processes, B joins with A's ticket, both edit concurrently, then the final documents are compared byte-for-byte. |
| `collab/examples/media_sync.rs` | iroh-blobs check: B fetches a 17 MB "recording" from A by BLAKE3 hash, verified. |
| `bench/` | Same toy project (200 tracks, 10k clips, 200k automation points, 20k knob commits) on Loro, Automerge and Yrs. |

## Run

```sh
./build.sh                # cargo build --release + zig build-exe (Zig 0.16, Rust 1.93)
./run.sh                  # MODE=0: local-only, relays and address lookup off
MODE=1 ./run.sh           # iroh N0 preset: n0 DNS/pkarr + n0 public relays (outbound traffic)
(cd collab && cargo run --release --example media_sync)
bench/run.sh              # ~1 min; FLAT=1 bench/target/release/crdt-bench loro build x.bin for flat points
```

Scenario (both peers at once): add tracks; drag the same knob at 60 Hz then release at
different values; create the same automation lane; move the same track to different slots;
rename the same track; A moves device X under Y while B moves Y under X; add clips; B adds a clip
and undoes it while A edits; 200 latency probes; a 2000-commit burst. Each check prints PASS/FAIL.
