// stb_truetype for the freestanding wasm build: no libc, so math/alloc come from Zig
// (src/web/main.zig exports web_* with the C ABI).
#include <stddef.h>
double web_floor(double), web_ceil(double), web_sqrt(double), web_pow(double, double), web_fmod(double, double);
double web_cos(double), web_acos(double), web_fabs(double);
void *web_malloc(size_t);
void web_free(void *);
size_t web_strlen(const char *);
void *memcpy(void *, const void *, size_t);
void *memset(void *, int, size_t);
#define STBTT_ifloor(x) ((int)web_floor(x))
#define STBTT_iceil(x) ((int)web_ceil(x))
#define STBTT_sqrt(x) web_sqrt(x)
#define STBTT_pow(x, y) web_pow(x, y)
#define STBTT_fmod(x, y) web_fmod(x, y)
#define STBTT_cos(x) web_cos(x)
#define STBTT_acos(x) web_acos(x)
#define STBTT_fabs(x) web_fabs(x)
#define STBTT_malloc(x, u) ((void)(u), web_malloc(x))
#define STBTT_free(x, u) ((void)(u), web_free(x))
#define STBTT_assert(x) ((void)0)
#define STBTT_strlen(x) web_strlen(x)
#define STBTT_memcpy memcpy
#define STBTT_memset memset
#define STB_TRUETYPE_IMPLEMENTATION
#include "stb_truetype.h"
