/* R6 experiment: C ABI of the 3DAW collaboration core (Rust staticlib `libcollab.a`).
 * All functions are thread-safe and never block on the network except c3d_open/c3d_ticket/c3d_join.
 * Strings out: write into buf if cap > len (NUL-terminated); always return the needed length.
 * Negative return = error. */
#ifndef C3D_COLLAB_H
#define C3D_COLLAB_H
#include <stddef.h>
#include <stdint.h>

typedef struct c3d_session c3d_session;

/* mode 0: local-only (no relays, no address lookup). mode 1: iroh N0 preset (n0 DNS + public relays). */
c3d_session *c3d_open(uint32_t mode);
void c3d_close(c3d_session *s);

int64_t c3d_ticket(c3d_session *s, char *buf, size_t cap);
int64_t c3d_join(c3d_session *s, const char *ticket);
int64_t c3d_peer_count(c3d_session *s);
int64_t c3d_changes(c3d_session *s);

/* project document */
int64_t c3d_set_project(c3d_session *s, const char *key, double v);
double  c3d_get_project(c3d_session *s, const char *key);
int64_t c3d_add_track(c3d_session *s, const char *name, char *out_id, size_t cap);
int64_t c3d_track_count(c3d_session *s);
int64_t c3d_track_id(c3d_session *s, uint32_t index, char *out_id, size_t cap);
int64_t c3d_move_track(c3d_session *s, uint32_t from, uint32_t to);
int64_t c3d_rename_track(c3d_session *s, const char *track, const char *name);
int64_t c3d_add_clip(c3d_session *s, const char *track, double start_beats, double len_beats,
                     const char *media_hash, char *out_id, size_t cap);
int64_t c3d_set_param(c3d_session *s, const char *track, const char *param, double v);
int64_t c3d_add_automation_point(c3d_session *s, const char *track, const char *param, double t, double v);
int64_t c3d_add_device(c3d_session *s, const char *track, const char *parent, const char *kind,
                       char *out_id, size_t cap);
int64_t c3d_device_id(c3d_session *s, uint32_t index, char *out_id, size_t cap);
int64_t c3d_move_device(c3d_session *s, const char *dev, const char *parent);

/* local-only undo/redo */
int64_t c3d_undo(c3d_session *s);
int64_t c3d_redo(c3d_session *s);

/* ephemeral: presence + knob-drag previews (v = NaN ends the drag) */
int64_t c3d_set_presence(c3d_session *s, const char *user, const char *json);
int64_t c3d_preview_param(c3d_session *s, const char *track, const char *param, double v, const char *user);
int64_t c3d_eph_get_json(c3d_session *s, const char *key, char *buf, size_t cap);

/* diagnostics */
int64_t c3d_state_json(c3d_session *s, uint32_t with_eph, char *buf, size_t cap);
int64_t c3d_snapshot_size(c3d_session *s);
int64_t c3d_probe(c3d_session *s);
int64_t c3d_latency_stats(c3d_session *s, double out[4]); /* n, p50 us, p99 us, max us */

#endif
