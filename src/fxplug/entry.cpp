// clap-wrapper entry (D71): one translation unit per format, linked against the Zig static
// library libtdaw_fx_<kind>.a, which provides the three functions below.
#include <clap/clap.h>

extern "C" {
bool tdaw_fx_init(const char *plugin_path);
void tdaw_fx_deinit(void);
const void *tdaw_fx_get_factory(const char *factory_id);

CLAP_EXPORT const clap_plugin_entry_t clap_entry = {CLAP_VERSION, tdaw_fx_init, tdaw_fx_deinit, tdaw_fx_get_factory};
}
