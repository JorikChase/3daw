// 3DAW (AGPL-3.0-or-later): what the Surge XT engine expects from the parts 3DAW does not build.
//
// * the patch database (SQLite) is replaced by an empty one: 3DAW keeps its own presets;
// * the platform paths point nowhere, so the engine never reads or writes the user's folders;
// * version strings; the lock-free node pool of tdaw_rt.h.
#include "tdaw_rt.h"

#include "PatchDB.h"
#include "sst/plugininfra/misc_platform.h"
#include "sst/plugininfra/paths.h"
#include "version.h"

// ---------------------------------------------------------------- node pool (Treiber stack, tagged)
namespace tdaw_rt
{
namespace
{
alignas(64) unsigned char nodes[NodePool::count][NodePool::node_bytes];
std::atomic<uint32_t> next_free[NodePool::count];
// low 32 bits: index + 1 of the first free node (0 = none); high 32 bits: change counter
std::atomic<uint64_t> head{0};
// nodes never handed out yet
std::atomic<uint32_t> fresh{0};
} // namespace

void *NodePool::get()
{
    uint64_t h = head.load(std::memory_order_acquire);
    while (uint32_t i = static_cast<uint32_t>(h))
    {
        const uint64_t n = ((h >> 32) + 1) << 32 | next_free[i - 1].load(std::memory_order_relaxed);
        if (head.compare_exchange_weak(h, n, std::memory_order_acq_rel, std::memory_order_acquire))
            return nodes[i - 1];
    }
    if (fresh.load(std::memory_order_relaxed) < count)
    {
        const uint32_t i = fresh.fetch_add(1, std::memory_order_relaxed);
        if (i < count)
            return nodes[i];
    }
    return nullptr;
}

bool NodePool::put(void *p)
{
    auto *b = static_cast<unsigned char *>(p);
    if (b < nodes[0] || b >= nodes[0] + sizeof(nodes))
        return false;
    const uint32_t i = static_cast<uint32_t>((b - nodes[0]) / node_bytes) + 1;
    uint64_t h = head.load(std::memory_order_relaxed);
    do
        next_free[i - 1].store(static_cast<uint32_t>(h), std::memory_order_relaxed);
    while (!head.compare_exchange_weak(h, ((h >> 32) + 1) << 32 | i, std::memory_order_acq_rel, std::memory_order_relaxed));
    return true;
}
} // namespace tdaw_rt

// ---------------------------------------------------------------- patch database: none
namespace Surge::PatchStorage
{
struct PatchDB::WriterWorker
{
};
PatchDB::PatchDB(SurgeStorage *s) : storage(s) {}
PatchDB::~PatchDB() = default;
void PatchDB::initialize() {}
void PatchDB::prepareForWrites() {}
void PatchDB::considerFXPForLoad(const fs::path &, const std::string &, const std::string &, const CatType) const {}
void PatchDB::addRootCategory(const std::string &, CatType) {}
void PatchDB::addSubCategory(const std::string &, const std::string &, CatType) {}
void PatchDB::addDebugMessage(const std::string &) {}
void PatchDB::setUserFavorite(const std::string &, bool) {}
void PatchDB::erasePatchByID(int) {}
void PatchDB::erasePatchByPath(const std::string &) {}
void PatchDB::doAfterCurrentQueueDrained(std::function<void()>) {}
int PatchDB::numberOfJobsOutstanding() { return 0; }
int PatchDB::waitForJobsOutstandingComplete(int) { return 0; }
std::vector<std::string> PatchDB::readUserFavorites() { return {}; }
std::unordered_map<std::string, std::pair<int, int64_t>> PatchDB::readAllPatchPathsWithIdAndModTime() { return {}; }
} // namespace Surge::PatchStorage

// ---------------------------------------------------------------- platform: nowhere
namespace sst::plugininfra
{
namespace paths
{
static const char *nowhere = "/dev/null/3daw-synth";
std::string CMAKE_INSTALL_PREFIX = nowhere;
fs::path homePath() { return nowhere; }
fs::path createTemporaryDirectory(const std::string &) { return nowhere; }
fs::path sharedLibraryBinaryPath() { return fs::path(nowhere) / "bin"; }
fs::path bestDocumentsVendorFolderPathFor(const std::string &, const std::string &) { return nowhere; }
fs::path bestLibrarySharedVendorFolderPathFor(const std::string &, const std::string &, bool) { return nowhere; }
} // namespace paths
namespace misc_platform
{
std::string getLastSystemError() { return ""; }
} // namespace misc_platform
} // namespace sst::plugininfra

namespace Surge
{
const char *Build::MajorVersionStr = "1";
const int Build::MajorVersionInt = 1;
const char *Build::SubVersionStr = "4";
const int Build::SubVersionInt = 4;
const char *Build::ReleaseNumberStr = "1";
const char *Build::ReleaseStr = "1.4.1";
const bool Build::IsRelease = true;
const bool Build::IsNightly = false;
const char *Build::GitHash = "0e34802f99ec";
const char *Build::GitBranch = "v1.4.1";
const char *Build::BuildNumberStr = "3daw";
const char *Build::FullVersionStr = "1.4.1.3daw";
const char *Build::BuildHost = "";
const char *Build::BuildArch = "";
const char *Build::BuildCompiler = "zig";
const char *Build::BuildLocation = "3DAW";
const char *Build::BuildDate = "";
const char *Build::BuildTime = "";
const char *Build::BuildYear = "2026";
const char *Build::CMAKE_INSTALL_PREFIX = "";
} // namespace Surge
