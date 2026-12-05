# R8 — MCP server + UX workflow test (experiment)

Stub 3DAW window (retained widget tree, software renderer, token-driven animations)
with a built-in MCP server on 127.0.0.1. See `docs/research/R8-mcp-testing.md`.

```bash
zig build test    # unit tests (PNG, bezier)
zig build e2e     # starts the server, drives it over MCP, checks motion against design/tokens.json
zig build run -- --port 7480 --discovery mcp.json
```

Threads: main = UI thread (120 Hz loop, drains MCP mailbox); one MCP I/O thread.
Tools: get_ui_tree, click, screenshot, get_motion_log, wait_for_idle, set_reduced_motion.
Auth: per-launch bearer token in the 0600 discovery file; Host/Origin must be loopback.
