/* libcollab C ABI (3DAW M2 WS-M). Reference header; Zig binds it in ffi.zig.
 * Byte formats (op batch, dump, ephemeral dump) are documented at the top of src/lib.rs.
 * Buffers returned through (out, out_len) are freed with c3d_free. Negative return = error:
 * -2 arg, -3 ticket, -4 connect, -5 doc, -10 rejected (join secret), -11 timeout, -12 io. */
#ifndef C3D_COLLAB_H
#define C3D_COLLAB_H
#include <stddef.h>
#include <stdint.h>
typedef struct c3d_session c3d_session;

/* mode 0 local-only, 1 iroh N0 preset (n0 relays, A11), 2 offline. secret_key: 32 bytes or NULL. */
c3d_session *c3d_open(uint32_t mode, const uint8_t *secret_key, const char *blob_dir);
void    c3d_close(c3d_session *s);
int64_t c3d_secret_key(c3d_session *s, uint8_t out[32]);
int64_t c3d_endpoint_id(c3d_session *s, char *buf, size_t cap);
uint64_t c3d_peer_id(c3d_session *s);
int64_t c3d_set_auth(c3d_session *s, const uint8_t project[16], const uint8_t secret[32]);
int64_t c3d_share_ticket(c3d_session *s, char *buf, size_t cap); /* "3daw1.<iroh>.<proj>.<secret>" */
int64_t c3d_join(c3d_session *s, const char *ticket, uint32_t timeout_ms);
int64_t c3d_peer_count(c3d_session *s);
int64_t c3d_version(c3d_session *s);
int64_t c3d_eph_version(c3d_session *s);

int64_t c3d_apply(c3d_session *s, const uint8_t *ops, size_t len, const char *origin);
int64_t c3d_dump(c3d_session *s, uint8_t **out, size_t *out_len);
void    c3d_free(uint8_t *p, size_t len);
int64_t c3d_export(c3d_session *s, uint32_t mode, uint8_t **out, size_t *out_len); /* 0 snapshot, 1 updates */
int64_t c3d_import(c3d_session *s, const uint8_t *p, size_t len);
int64_t c3d_save(c3d_session *s, const char *path);
int64_t c3d_load(c3d_session *s, const char *path);

int64_t c3d_undo_user(c3d_session *s, const char *user); /* commits must use origin "u:<user>\x1f" */
int64_t c3d_undo(c3d_session *s, const char *user);
int64_t c3d_redo(c3d_session *s, const char *user);
int64_t c3d_undo_state(c3d_session *s, const char *user);   /* bit0 can undo, bit1 can redo */

int64_t c3d_eph_set(c3d_session *s, const char *key, const uint8_t *p, size_t len); /* len 0 = delete */
int64_t c3d_eph_dump(c3d_session *s, uint8_t **out, size_t *out_len);

int64_t c3d_blob_add(c3d_session *s, const char *path, uint8_t out_hash[32], uint64_t *out_size);
int64_t c3d_blob_has(c3d_session *s, const uint8_t hash[32]);
int64_t c3d_blob_fetch(c3d_session *s, const uint8_t hash[32], uint64_t size, const char *dest);
int64_t c3d_blob_status(c3d_session *s, const uint8_t hash[32], uint64_t out[2]); /* 0,1 running,2 done,-1 */

/* M3: validation of incoming ops (rules built by schema.zig, format in src/validate.rs) */
int64_t c3d_set_rules(c3d_session *s, const uint8_t *p, size_t len);
int64_t c3d_rejected(c3d_session *s, char *buf, size_t cap); /* count; last reason into buf */
/* M3: connection info. 0 unknown/not connected, 1 direct, 2 relay; RTT of the selected path */
int64_t c3d_conn_info(c3d_session *s, const uint8_t peer[32], double *out_rtt_ms);
int64_t c3d_conn_peers(c3d_session *s, uint8_t *out, size_t cap);
int64_t c3d_endpoint_bytes(c3d_session *s, uint8_t out[32]);
int64_t c3d_write_file(const char *path, const uint8_t *p, size_t len);

/* collab polish (docs/collab/polish.md) */
int64_t c3d_undo_group(c3d_session *s, const char *user, uint32_t begin); /* 1 start, 0 end: one undo step */
int64_t c3d_set_offline(c3d_session *s, uint32_t on);  /* close links, refuse/stop dialling */
int64_t c3d_link_state(c3d_session *s, uint64_t *out_reconnects); /* 0 none, 1 up, 2 reconnecting, 3 offline */
int64_t c3d_pending_ops(c3d_session *s);               /* own ops not yet confirmed by any peer */
int64_t c3d_blob_local(c3d_session *s, const uint8_t hash[32], uint64_t out[2]); /* local bytes, complete */
int64_t c3d_dump_extra(c3d_session *s, uint8_t **out, size_t *out_len); /* notes + chat maps */

int64_t c3d_now_ns(void);
void    c3d_sleep_ms(uint32_t ms);
void    c3d_blake3(const uint8_t *p, size_t len, uint8_t out[32]);
void    c3d_random(uint8_t *out, size_t len);
#endif
