// 3DAW: stands in for CMakeRC. The engine's few data files are embedded by root.zig.
#pragma once
#include <cstddef>
#include <stdexcept>
#include <string>

extern "C" bool tdaw_synth_resource(const char *name, const char **data, size_t *len);

namespace cmrc
{
struct file
{
    const char *b{nullptr};
    size_t n{0};
    const char *begin() const { return b; }
    const char *end() const { return b + n; }
};
struct embedded_filesystem
{
    bool is_file(const std::string &f) const
    {
        const char *p;
        size_t n;
        return tdaw_synth_resource(f.c_str(), &p, &n);
    }
    file open(const std::string &f) const
    {
        file r;
        if (!tdaw_synth_resource(f.c_str(), &r.b, &r.n))
            throw std::runtime_error(f);
        return r;
    }
};
namespace surge_common_binary
{
inline embedded_filesystem get_filesystem() { return {}; }
} // namespace surge_common_binary
} // namespace cmrc
#define CMRC_DECLARE(ns) struct tdaw_cmrc_unused
