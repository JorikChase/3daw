# R21: Freenet "intelligent routing": what it actually is, and what 3DAW can take from it

Research date 2026-12-07. Sources: web pages plus freenet-core `main` (latest release v0.2.173, 2026-12-06) read via the GitHub API. Every claim has a URL. Source paths are under `https://github.com/freenet/freenet-core/blob/main/`.

**Short version.** The owner almost certainly means the **new Freenet** (Ian Clarke, freenet.org, formerly "Locutus"). Its routing is **not neural**. It is classic, cheap, online statistics:

- a **monotone (isotonic, PAV) regression** of outcome on ring distance,
- per-peer corrections. These started as EWMA and are now **hierarchical empirical-Bayes shrinkage**,
- an expected-cost formula used to pick the next hop.

Between March and October 2026 the routing also blended in a **k-NN learner called "Renegade"**. Clarke's July 2026 talk pitched it as "routing that learns … like a CPU's branch predictor". That is very likely the "predictive … ultra performant" thing the owner saw. Renegade was **removed in October 2026** and replaced by the empirical-Bayes estimator.

---

## 1. What the new Freenet is

- **Lineage.** Clarke began a successor called "Locutus" in 2019. In March 2023 the Freenet Project board gave the Freenet name to Locutus, and the original 1999–2023 Freenet was renamed **Hyphanet**. Sources: https://freenet.org/about/history/ and https://www.hyphanet.org/freenet-renamed-to-hyphanet.html
- **Launch.** The new network and its first app, **River** (group chat), launched around March 2026. Sources: https://tech.slashdot.org/story/26/03/15/0512246/ (dated 2026-03-15; it calls the new Freenet "like a full decentralized computer"). The earlier milestone, sub-second real-time chat on 2025-12-25, is at https://freenet.org/news/river-realtime-chat-milestone. River also has https://freenet.org/river/, https://github.com/freenet/river, and a browser demo at https://freenet.org/try.
- **Whitepaper.** Ian Clarke, 2026-05-24: *"Freenet: A Peer-to-Peer Platform for Real-Time Decentralized Applications — Idempotent Commutative Monoids and Adaptive Small-World Routing"*. Links: https://freenet.org/whitepaper/, PDF https://freenet.org/pdf/freenet-whitepaper.pdf, LaTeX https://github.com/freenet/paper-1 (section files `sections/05-routing.tex`, `04-updates.tex`, `07-status.tex`).
- **Contracts.** These are WebAssembly modules run in Wasmtime under time and memory limits. Each contract's state forms an application-defined join-semilattice: merge must be idempotent and commutative, which is CRDT-like. Peers sync with a summary/delta protocol. Each contract has a location on a 1-D ring, derived from the hash of its code and parameters. Source: whitepaper §3–4 and §7 table, https://github.com/freenet/paper-1/blob/main/sections/07-status.tex
- **Delegates.** These run locally and hold private or secret state; River uses them. Cross-device delegate sync is still "Open" (§7 table).
- **Transport.** UDP with hole-punching and authenticated encryption. Congestion control is a fixed-rate token bucket; LEDBAT++ and BBR are experimental and called "the least mature component" (§7).
- **Testing.** A deterministic simulation harness built on Turmoil (§7).
- **Repo.** https://github.com/freenet/freenet-core (~3.1k stars). Releases ship almost daily (v0.2.169–0.2.173 between 2026-11-30 and 2026-12-06): https://github.com/freenet/freenet-core/releases

## 2. Routing: the exact mechanism

### 2a. Data and targets

For each routing event the peer logs `(q, d, c, τ, b, f)`:

- `q` = the neighbour chosen
- `d` = ring distance from that neighbour's location to the request target
- `c` = contract location
- `τ` = time to first byte
- `b` = transfer rate
- `f` = failure flag (a miss or timeout counts as a failure of the whole onward route)

Three targets are predicted from this: failure probability `p`, response time `τ`, and throughput `b`. Sources: whitepaper §5 "Adaptive Routing" (https://github.com/freenet/paper-1/blob/main/sections/05-routing.tex) and the old docs page https://docs.freenet.org/architecture/irouting.html, which now 301-redirects to https://freenet.org/resources/manual/.

Only successes update the timing estimators; failures update only the failure estimator (docs/irouting). Timed GET successes are rare, about 4% of operations (comment in `crates/core/src/router.rs`, `predict_with_model`).

### 2b. Isotonic estimator

This was the original estimator. It still serves as the cold-start gate and as the fallback. File: `crates/core/src/router/isotonic_estimator.rs`. Crate: **`pav_regression`**, Ian Clarke's own pool-adjacent-violators implementation (https://github.com/sanity/pav.rs, created 2021).

- **Global curve `g(d)`.** A PAV isotonic regression of the outcome on ring distance `d`, over a rolling window of the last **500** events (`MAX_REGRESSION_POINTS = 500`). Since PR #5662 (https://github.com/freenet/freenet-core/pull/5662) it is rebuilt exactly on every event. The incremental `add_points`/`remove_points` in pav_regression 0.7 was found to be approximate and could produce impossible values such as `failure = -5.0`.
  - The curve is monotone: non-decreasing for failure and time, decreasing for speed.
  - Prediction interpolates within the fitted range.
- **Per-peer correction.** An EWMA of the residual against the current curve, with `EWMA_ALPHA = 0.1` (half-life ≈ 6.6 events): `s ← 0.1·r + 0.9·s`. The first observation sets `s` directly. A decayed effective count is kept as `n ← 1 + 0.9·n`.
  - **Additive mode** (failure): `r = y − g(d)`, prediction `g(d) + s`.
  - **Multiplicative mode** (time and speed): `r = ln y − ln g(d)`, prediction `g(d)·exp(s)`. This was justified by telemetry over 5.3 days and 631 peers: a peer's deviation is a near-constant ratio for about 88% of peers.
  - The correction is used only once the effective count is ≥ 5. Results are clamped to ≥ 0, and failure to [0, 1].
- **Re-anchoring.** Every 10% of window turnover (every 51st event once the window is full), all peer EWMAs are recomputed against the new curve and peers that left the window are pruned (`REFIT_STALENESS_PERCENT = 10`).
- **Cost.** Per event: PAV is O(n) on sorted data, so a refit over 500 points is microseconds. Prediction is a binary search plus interpolation plus a hash lookup, O(log n). The comments call the refit an "O(n log n) refit [that] amortises to a handful of operations per event". Memory is O(window + peers).

### 2c. Hierarchical empirical-Bayes estimator

This is what routing acts on by default since September/October 2026. File: `crates/core/src/router/hierarchical.rs`. It was added in shadow mode in PR #5655, enabled in #5682/#5708, and made the default with the legacy stack retired in **#5681 (merged 2026-10-04)**: https://github.com/freenet/freenet-core/pull/5681. The tracking issue is #4485: https://github.com/freenet/freenet-core/issues/4485.

- **Prior curve.** Isotonic (PAV) fit of the target on distance over the last **10,000** events (`WINDOW_EVENTS`). Each PAV block mean is shrunk toward the pooled mean using a one-way random-effects method-of-moments `τ²`, then PAV is re-run so the curve stays monotone.
  - Failure is modelled on the probability scale; time and speed in natural log.
- **Residual hierarchy.** `r = y − g(d)` is recomputed against the current curve at every refit. It is decomposed over three levels: root (network-wide), then peer, then (peer × one of 8 ring arcs, chosen by contract location).
  - Each level keeps exponentially forgotten sufficient statistics `(n, Σw², Σr, Σr²)`.
  - A prediction descends the levels with a normal-normal update. At each level the estimate moves from the parent toward the level's own mean by `B = P/(P+V)`, where `P` is the between-group variance and `V` is the sampling variance of that level's mean.
  - Evidence is counted by Kish effective size, `n_eff = n²/Σw²`.
  - In plain terms: a peer seen twice barely moves off the curve, while a peer seen a thousand times is predicted mostly from its own record.
- **Forgetting rate chosen online.** One hierarchy is kept per forgetting horizon:
  - failure: {∞, 1.5 h, 0.25 h, 0.05 h}
  - time and speed: {∞, 24 h, 6 h, 1.5 h}

  Whichever horizon has the lowest decayed **prequential** squared loss predicts. "Prequential" means each horizon is scored on its forecast for an event before that event is learned.
- **Contract term** (failure only). This "explains away" failures on contracts that nobody can serve, so they are not charged to the peer that was asked. It is estimated from *other* peers' outcomes on the same contract. Its own docs say it is "measured, not validated"; the gate verdict was INSUFFICIENT.
- **Expectations, not medians.**
  - Response time: `E[T] = exp(μ + (σ² + v)/2)`.
  - Speed: `exp(μ − (σ² + v)/2)`, so that `bytes/speed` is an expected transfer time.
  - `v` is the posterior variance of the peer's mean, which gives an automatic **cold-peer penalty**: an unknown peer is priced as slower.
- **Validation.** The structure was selected on a synthetic bake-off of 53 scenarios. Its worst ratio against the legacy stack was 0.971–1.002, and expected transfer times were 0.05–0.51× legacy's. On the recorded gateway soak, failure Brier was 0.989 [0.923, 1.064] relative to legacy. Source: the module docs of `hierarchical.rs`.
- **Offline evaluation tooling.**
  - `router/dataset.rs` records the router's inputs for prequential replay of candidate predictors against real traffic.
  - `router/skill.rs` does prequential skill scoring.

### 2d. Choosing the peer

Code: `crates/core/src/router.rs` → `predict_with_model`, `select_k_best_peers`.

1. **Cold start.** With fewer than **50** routing events (`MIN_EVENTS_FOR_PREDICTION`), neighbours are ordered by ring distance to the target, with not-yet-tried neighbours first so the node gathers evidence about each one (whitepaper §5 "Forwarding").
2. Otherwise, take the **25 closest neighbours** (`DEFAULT_CONSIDER_N_CLOSEST_PEERS = 25`, which equals `min_connections`; it was 5 until issue #4222). Compute for each: **`cost = τ̂ + s̄/b̂ + 3·τ̂·p̂`** (+ an optional packet-loss charge). Here `s̄` is the running mean transfer size, and a failure is charged as about three further response times.
3. If there is no timing estimate yet, `cost = 3·p̂`. Sort ascending and return the best k.
4. Every hop decrements HTL (max 10).
5. CONNECT messages do not use this model; they have a separate acceptance estimator (whitepaper §5).

### 2e. Measured results

From a 24-hour live snapshot ending 2026-05-24 (443 active peers, 604 seen):

| Operation | n | Median path length | Mean | p95 |
|---|---|---|---|---|
| GET | 1,302 | 7 peers (6 hops) | 6.84 | 11 (truncated by HTL) |
| PUT | 158 | 7 | 6.01 | 10 (truncated) |

These figures come from the era *before* the current estimator (isotonic + Renegade). The paper itself says there is **no baseline**, so the contribution of adaptive routing is not isolated, and it cannot tell O(log N) from other scaling with one network size (whitepaper §5.6 and §7 open problem 1). **I found no published latency or throughput benchmark showing the learned routing beats plain greedy routing.** "Ultra performant" is not substantiated by any number they publish.

## 3. Connection and topology management

Source: the module docs of `crates/core/src/topology.rs` and whitepaper §5.2.

- **Target.** Kleinberg 1/d long-range links, which give O(log² N) greedy routing, plus a nearest-neighbour lattice. Each peer always keeps its nearest successor and predecessor on the ring.
- **Gap targeting.** A new CONNECT aims at the midpoint of the **largest gap** in the peer's current connection distances in **log-distance space**, analysed separately clockwise and counter-clockwise (`small_world_rand::gap_target_directional`). Random Kleinberg samples are also drawn by inverse CDF, `d = d_min·(d_max/d_min)^U`.
  - Bootstrap (< 5 connections): target own location, then evenly spaced locations.
- **Acceptance.** Below 3 connections, accept everything. Below `min_connections`, accept with probability `floor + gap_score`, with the floor sliding from 0.9 to 0.3. At or above the minimum, a `ConnectionEvaluator` admits a candidate only if it beats every other candidate seen in a recent time window.
- **Add, remove, swap.**
  - Below the minimum, or with resource use < 50%: add a connection.
  - Resource use > 90%, or above the maximum: remove one.
  - Otherwise, swap with probability proportional to how much the largest gap exceeds `ln(k)/k`.
  - Pruning removes the lowest-scoring peer by `routing_value + β·topology_value`, where `routing_value = requests / bandwidth`. A peer is never pruned if removing it would open a gap larger than 2× the expected gap.
- **"Predictive" connection selection.** `topology/request_density_tracker.rs` builds a density map of request locations, with a `density/distance` score sampled stochastically. The code says this map **"is only consumed by tests; it does not influence targeting or acceptance."**
- **Subscriptions and caching** (whitepaper §4, https://github.com/freenet/paper-1/blob/main/sections/04-updates.tex):
  - Subscriptions are leased soft-state paths toward the contract location, renewed only while the contract is "in use".
  - Co-hosts form an update mesh. Each update carries the list of peers it has already been sent to, which suppresses duplicates.
  - Neighbours run periodic **anti-entropy** over a rotating subset of the contracts they share.
  - Eviction is demand-ordered within a memory-derived budget.
  - A keyed 64-bit hash records payloads already merged, skipping them for 15 minutes.
  - No pre-fetching or predictive caching was found.

## 4. Anything neural?

- **New Freenet: no neural networks.** The ML in routing is isotonic regression and empirical Bayes. From about March to October 2026 it also blended in **Renegade**, Clarke's zero-config **k-NN with a learned metric and a VP-tree index** (https://github.com/sanity/renegade, crate `renegade-ml`). Renegade's README quotes 2–56 µs inference for 100 to 100k points.
  - Clarke's FUTO talk of 2026-07-17 (https://freenet.org/presentations/2026-07-17-apps-without-platforms/) has a slide "Routing That Learns: Renegade". It says Renegade "predicts who will answer, and how fast" and compares it to a CPU branch predictor. Backup notes say it had been live since March 2026, blended conservatively, and learns only from a peer's own routed requests.
  - It was then retired. The `hierarchical.rs` docs say the legacy stack's 50% Renegade blend weight was not derived from evidence. It was removed in PR #5681 (https://github.com/freenet/freenet-core/pull/5681).
- **Clarke and ML.** His first project was "The C Neural Network Construction Kit" (1993). He studied AI and CS at Edinburgh. SenseArray (2006) was an ad-targeting engine. Source: https://en.wikipedia.org/wiki/Ian_Clarke_(computer_scientist). He has done no neural Freenet routing that I could find.
- **Old Freenet 0.5 "Next Generation Routing" (NGR), July 2003.** Announced by Clarke ("Sanity") on 2003-07-20: https://developers.slashdot.org/story/03/07/20/2147203/making-freenet-find-stuff-faster. The design page `freenetproject.org/index.php?page=ngrouting` is dead and was not reachable.
  - Mechanism, in Clarke's own 2006 words: each node collected data on other nodes' performance (how long they took to retrieve particular keys) and predicted which node would respond fastest for a key. He admits "we never got that to work too well": https://www.mail-archive.com/devl@freenetproject.org/msg15863.html
  - Readers on Slashdot described per-node curves of "time vs. keyspace" built from "reference points".
  - On the dev list in July 2003, Rudi Cilibrasi proposed per-host SVM pairs (one predicting success, one predicting latency): https://www.mail-archive.com/devl@freenetproject.org/msg09150.html. That is the closest the project came to "neural/ML routing". It was a proposal, not shipped.
  - Freenet 0.7 (2008) dropped NGR for darknet small-world routing with Metropolis–Hastings location swapping: https://en.wikipedia.org/wiki/Freenet
  - The new Freenet's isotonic-curve-plus-per-peer-correction is effectively **NGR done right**: monotone in distance, shrunk by evidence.

## 5. Could he mean something else? Ranked

1. **New Freenet (freenet.org)**: very likely. "Decentralised": ring locations, not IPs. "Predictive data/connection algorithms": the Renegade talk slide, adaptive routing, and the gap-targeted connection manager. Sources above.
2. **Yggdrasil**: best literal match for "decentralised IP". IPv6 addresses are derived from a public-key hash (200::/7), with spanning-tree greedy routing plus a DHT. No ML. https://yggdrasil-network.github.io/about.html, https://yggdrasil-network.github.io/implementation.html
3. **cjdns**: also public-key-derived IPv6 (fc00::/8) with DHT routing; older. https://github.com/cjdelisle/cjdns
4. **iroh (n0)**, which 3DAW already uses. Iroh 1.0 shipped 2026-06-15 and v1.6.0 on 2026-12-02 (https://github.com/n0-computer/iroh/releases). The slogan is "dial keys, not IPs". Its path selection is a simple biased-RTT selector (`iroh/src/socket/biased_rtt_path_selector.rs`):
   - lowest biased RTT wins,
   - IPv6 gets a 3 ms advantage,
   - relay is a backup tier,
   - it only switches between same-tier paths when the new one is ≥ 5 ms better.

   QUIC multipath: https://iroh.computer/blog/iroh-on-QUIC-multipath
5. **Holepunch / Pear / Hyperswarm** (Kademlia DHT, key-addressed): https://docs.holepunch.to/
6. **Reticulum**: key-addressed mesh, no IP: https://reticulum.network/
7. **IPFS / libp2p**: content addressing, Kademlia: https://docs.ipfs.tech/
8. **Hyphanet** (the old Freenet; 0.5 NGR history above): https://www.hyphanet.org/
9. "Predictive connection" generics such as **Happy Eyeballs v2** (RFC 8305: race candidate addresses with staggered delays, keep the fastest): https://www.rfc-editor.org/rfc/rfc8305

## 6. What carries over to 3DAW, honestly

### (a) Real-time pitch tracking / autotune

- **Isotonic calibration of detector confidence → voicing probability: YES, a good fit.**
  - Fit a monotone map from raw confidence (YIN aperiodicity, CREPE/PESTO peak, harmonicity) to P(voiced) offline on labelled data. Use PAV, or `pav_regression` itself (Rust).
  - At runtime it is a lookup table plus interpolation: O(log k), allocation-free, RT-safe.
  - It is the textbook use of isotonic regression (Zadrozny & Elkan-style calibration), and Freenet uses it for exactly this kind of "monotone in one feature, unknown shape" prior.
  - Calibrate per detector, and optionally per input class (voice / instrument), with an empirical-Bayes-style shrink toward the global curve when a class has few labels. That is the same structure as the router's curve plus hierarchy.
- **Online per-singer adaptation: a modest YES.**
  - An EWMA or empirical-Bayes offset per singer or session on the calibration, e.g. a voicing-threshold bias. Freenet's lesson applies: weight the correction by evidence (Kish `n_eff`), don't use a fixed blend, and pick the forgetting rate by prequential loss among a few horizons.
  - All of this is O(1) per frame.
- **Predicting pitch continuation to hide detector latency: mostly NO from Freenet.**
  - Nothing in Freenet predicts a time series. Their models map distance → outcome, not a temporal extrapolation.
  - Use DSP or short-horizon models instead:
    - a constant-velocity Kalman or alpha-beta filter on log-f0,
    - linear prediction over the last 10–30 ms,
    - a tiny GRU/TCN (e.g. a low-latency PESTO/CREPE variant).
  - The Freenet ideas that do transfer are the *method*: score candidate predictors prequentially on recorded real takes (their `dataset.rs` + `skill.rs` pattern), and add an uncertainty penalty (their `E[T]` with posterior variance) so the corrector hesitates when the predictor is unsure.

### (b) P2P collaboration layer (iroh/QUIC + Loro CRDT)

- **Transfer-time prediction for blob sync: YES.** Copy the router's cost model per peer:
  - `E[time] = τ̂ + size·E[1/b̂] + k·τ̂·p̂`,
  - log-scale estimates with a posterior-variance cold-peer penalty,
  - per-peer empirical-Bayes shrinkage toward a global prior.

  There is no ring distance in iroh, so replace the isotonic x-axis with something monotone that you do have: path RTT (isotonic fit of throughput on RTT), or relay vs. direct tier. Use it to pick which peer or replica to fetch a sample or stem blob from, and to order chunk requests.
- **Peer and relay choice: partly.** iroh already does biased-RTT path selection with hysteresis. Don't re-implement it. A learned layer belongs *above* iroh:
  - which collaborator's node to pull blobs from,
  - when to prefetch,
  - when to fall back to the relay for large transfers.

  The EWMA-plus-evidence-gate pattern (with a minimum number of events before trusting the model, Freenet's 50) is enough.
- **Topology and Kleinberg: NO** for 2–20-person sessions. A full mesh or a star through a relay is fine; small-world routing only matters at hundreds of peers or more.
- **Subscriptions and anti-entropy: YES, conceptually.** Freenet's design maps almost one-to-one onto Loro: summary/delta sync (version vector → delta export), periodic digest-based anti-entropy over a rotating subset of documents, leased interest, and demand-ordered eviction of cached blobs. Freenet's merge-law conformance verifier (property testing for idempotence, commutativity, and healing associativity) is a good model for testing any custom merge we write on top of Loro.
- **Don't import:**
  - the contract-term machinery (it is unvalidated even upstream),
  - Renegade k-NN (retired upstream as unjustified complexity),
  - any claim of "ultra performance": upstream publishes no baseline comparison.
