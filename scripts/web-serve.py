#!/usr/bin/env python3
"""Serve zig-out/web locally with the headers 3DAW for the web needs (docs/web/README.md):
cross-origin isolation (COOP + COEP) for SharedArrayBuffer / wasm threads, and the wasm MIME type.

    zig build web && python3 scripts/web-serve.py [port]     # http://localhost:8090
    … --shots docs/web/shots    # dev only: accept PUT /__shots/<name>.png (README screenshots)
    … --report /tmp/report.jsonl  # dev only: pages opened with ?report append a status line
"""
import http.server, os, sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "zig-out", "web")

class H(http.server.SimpleHTTPRequestHandler):
    extensions_map = {**http.server.SimpleHTTPRequestHandler.extensions_map, ".wasm": "application/wasm", ".js": "text/javascript", ".json": "application/json"}

    def __init__(self, *a, **k):
        super().__init__(*a, directory=ROOT, **k)

    def end_headers(self):
        self.send_header("Cross-Origin-Opener-Policy", "same-origin")
        self.send_header("Cross-Origin-Embedder-Policy", "require-corp")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def do_PUT(self):
        shots = SHOTS
        name = os.path.basename(self.path)
        if self.path.startswith("/__report") and REPORT:
            n = int(self.headers.get("Content-Length", "0"))
            with open(REPORT, "ab") as f:
                f.write(self.rfile.read(n) + b"\n")
            self.send_response(201)
            self.end_headers()
            return
        if not shots or not self.path.startswith("/__shots/") or not name.endswith(".png"):
            self.send_error(403)
            return
        n = int(self.headers.get("Content-Length", "0"))
        os.makedirs(shots, exist_ok=True)
        with open(os.path.join(shots, name), "wb") as f:
            f.write(self.rfile.read(n))
        self.send_response(201)
        self.end_headers()

    def log_message(self, fmt, *args):
        if "--quiet" not in sys.argv:
            super().log_message(fmt, *args)

SHOTS = sys.argv[sys.argv.index("--shots") + 1] if "--shots" in sys.argv else None
# dev only: pages opened with ?report PUT a JSON status line here (browser checks without automation)
REPORT = sys.argv[sys.argv.index("--report") + 1] if "--report" in sys.argv else None

if __name__ == "__main__":
    port = int(next((a for a in sys.argv[1:] if a.isdigit()), "8090"))
    if SHOTS:
        print(f"dev: screenshots PUT to {SHOTS}")
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
    print(f"3DAW web: http://localhost:{port}  (serving {os.path.normpath(ROOT)})")
    srv.serve_forever()
