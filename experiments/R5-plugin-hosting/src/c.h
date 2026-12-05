/* What Zig translates from C (build.zig addTranslateC): only the shim ABI.
   CLAP headers are translated separately (src/clap_inc.h, flattened by clang -E);
   libc calls are declared by hand in src/sys.zig (macOS mach headers don't translate). */
#include "tdaw_pluginhost.h"
