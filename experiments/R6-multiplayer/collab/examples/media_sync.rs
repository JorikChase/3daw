//! R6 media-sync check: peer A holds a 48 kHz/24-bit stereo "recording" (synthetic, 60 s);
//! the shared doc only carries its BLAKE3 hash; peer B fetches it with iroh-blobs (verified
//! streaming) from A over a local-only iroh endpoint and checks the hash.
//! Run: cargo run --release --example media_sync
use std::time::Instant;

use iroh::address_lookup::MemoryLookup;
use iroh::{Endpoint, RelayMode, endpoint::presets, protocol::Router};
use iroh_blobs::{BlobsProtocol, store::mem::MemStore};

fn local() -> iroh::endpoint::Builder {
    Endpoint::builder(presets::Minimal).relay_mode(RelayMode::Disabled)
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    // 60 s * 48000 * 2 ch * 3 bytes = 17.28 MB of pseudo-audio
    let n = 60 * 48_000 * 2 * 3;
    let mut audio = Vec::with_capacity(n);
    let mut x: u32 = 1;
    for _ in 0..n {
        x ^= x << 13; x ^= x >> 17; x ^= x << 5;
        audio.push((x >> 24) as u8);
    }

    // Peer A: provider
    let store_a = MemStore::new();
    let t = Instant::now();
    let tag = store_a.blobs().add_bytes(audio.clone()).await?;
    println!("A: hashed {} MB in {:?}; media ref = blake3:{}", n / 1_000_000, t.elapsed(), tag.hash);
    let ep_a = local().bind().await?;
    let router_a = Router::builder(ep_a).accept(iroh_blobs::ALPN, BlobsProtocol::new(&store_a, None)).spawn();
    let addr_a = loop {
        let a = router_a.endpoint().addr();
        if a.ip_addrs().next().is_some() { break a; }
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    };

    // Peer B: learns A's address the way a join ticket would provide it (no discovery service)
    let lookup = MemoryLookup::new();
    lookup.add_endpoint_info(addr_a.clone());
    let ep_b = local().address_lookup(lookup).bind().await?;
    let store_b = MemStore::new();
    let t = Instant::now();
    store_b.downloader(&ep_b).download(tag.hash, Some(addr_a.id)).await?;
    let dt = t.elapsed();
    let got = store_b.blobs().get_bytes(tag.hash).await?;
    let ok = got.as_ref() == audio.as_slice();
    println!(
        "B: fetched {} bytes in {:?} ({:.0} MB/s over loopback QUIC), verified={ok}",
        got.len(),
        dt,
        got.len() as f64 / dt.as_secs_f64() / 1e6
    );
    // Second request is a no-op: B already has it (content addressing = dedup).
    let t = Instant::now();
    store_b.downloader(&ep_b).download(tag.hash, Some(addr_a.id)).await?;
    println!("B: re-request of a blob it already has: {:?}", t.elapsed());
    ep_b.close().await;
    router_a.shutdown().await?;
    anyhow::ensure!(ok, "hash mismatch");
    Ok(())
}
