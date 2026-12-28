// 3DAW (AGPL-3.0-or-later): realtime helpers for the patched Surge XT engine (see ../patches).
//
// * NoLock: one 3DAW engine instance is only ever touched by one thread at a time (the control
//   thread builds it, then hands it to the audio thread), so the engine's own locks are no-ops.
// * Alloc: std::list nodes (voices, held notes) come from a fixed lock-free pool instead of the
//   heap, so a note-on never allocates on the audio thread.
#pragma once
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <new>

namespace tdaw_rt
{
struct NoLock
{
    void lock() {}
    bool try_lock() { return true; }
    void unlock() {}
};

struct NodePool
{
    static constexpr size_t node_bytes = 64;
    static constexpr uint32_t count = 16384;
    static void *get();
    // false = not one of ours
    static bool put(void *p);
};

template <class T> struct Alloc
{
    using value_type = T;
    Alloc() noexcept = default;
    template <class U> Alloc(const Alloc<U> &) noexcept {}
    T *allocate(size_t n)
    {
        if (n == 1 && sizeof(T) <= NodePool::node_bytes)
            if (void *p = NodePool::get())
                return static_cast<T *>(p);
        return static_cast<T *>(::operator new(n * sizeof(T)));
    }
    void deallocate(T *p, size_t) noexcept
    {
        if (!NodePool::put(p))
            ::operator delete(p);
    }
    template <class U> bool operator==(const Alloc<U> &) const noexcept { return true; }
};
} // namespace tdaw_rt
