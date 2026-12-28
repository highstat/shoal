// Shoal engine implementation over libtorrent-rasterbar 2.x.
// Single-threaded by contract: the Swift side calls everything from one serial queue.

#include "shoal_core.h"

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/address.hpp>
#include <libtorrent/ip_filter.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/read_resume_data.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>
#include <libtorrent/write_resume_data.hpp>

#include <fcntl.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/syslimits.h>
#include <unistd.h>
#include <optional>
#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace fs = std::filesystem;
namespace lt = libtorrent;

namespace {

struct Trust {
    int state = SHOAL_TRUST_PENDING;
    int reason = SHOAL_REASON_NONE;
    std::string detail;
    bool overridden = false;
};

std::string id_of(lt::info_hash_t const &ih) {
    std::ostringstream os;
    os << ih.get_best();
    return os.str();
}

void copy_str(char *dst, size_t cap, std::string const &src) {
    size_t n = std::min(cap - 1, src.size());
    std::memcpy(dst, src.data(), n);
    dst[n] = 0;
}

void set_err(char *err, size_t len, std::string const &msg) {
    if (err && len) copy_str(err, len, msg);
}

std::string lower(std::string s) {
    std::transform(s.begin(), s.end(), s.begin(), [](unsigned char c) { return (char)std::tolower(c); });
    return s;
}

std::string ext_of(std::string const &path) {
    auto dot = path.find_last_of('.');
    auto slash = path.find_last_of('/');
    if (dot == std::string::npos || (slash != std::string::npos && dot < slash)) return "";
    return lower(path.substr(dot + 1));
}

std::vector<char> read_file(fs::path const &p) {
    std::ifstream in(p, std::ios::binary);
    return std::vector<char>((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
}

bool write_file(fs::path const &p, std::vector<char> const &buf) {
    auto tmp = p;
    tmp += ".tmp";
    {
        std::ofstream out(tmp, std::ios::binary | std::ios::trunc);
        if (!out) return false;
        out.write(buf.data(), (std::streamsize)buf.size());
        if (!out) return false;
    }
    std::error_code ec;
    fs::rename(tmp, p, ec);
    return !ec;
}

// The contents check. Runs on the file list only, before any payload is requested.
Trust check_contents(lt::torrent_info const &ti) {
    static const std::set<std::string> video = {"mkv", "mp4", "avi", "mov", "m4v", "wmv", "webm", "ts", "m2ts", "mpg", "mpeg", "flv"};
    static const std::set<std::string> audio = {"mp3", "flac", "m4a", "aac", "ogg", "opus", "wav", "alac", "ape"};
    static const std::set<std::string> programs = {"exe", "scr", "bat", "cmd", "com", "pif", "msi", "vbs", "vbe", "js", "jse", "wsf", "ps1", "hta", "cpl",
        "command", "sh", "bash", "zsh", "scpt", "applescript", "pkg", "mpkg", "app", "workflow", "scptd"};
    static const std::set<std::string> archive = {"rar", "zip", "7z", "tar", "gz"};
    static const char *video_hints[] = {"1080p", "720p", "2160p", "4k", "x264", "x265", "h264", "h265", "hevc", "bluray", "blu-ray", "bdrip", "webrip", "web-dl", "hdtv", "dvdrip", "hdrip", "camrip", ".mkv", ".mp4", ".avi"};

    Trust t;
    t.state = SHOAL_TRUST_OK;
    auto const &fs_ = ti.layout();
    std::string tname = lower(ti.name());
    bool named_video = false;
    for (auto h : video_hints) if (tname.find(h) != std::string::npos) { named_video = true; break; }

    int64_t video_bytes = 0, audio_bytes = 0, total = 0;
    std::string program, archive_file, shortcut;
    for (lt::file_index_t i : fs_.file_range()) {
        if (fs_.pad_file_at(i)) continue;
        std::string path = fs_.file_path(i);
        std::string e = ext_of(path);
        int64_t sz = fs_.file_size(i);
        total += sz;
        if (e == "lnk") shortcut = path;
        // Finder hides bundle contents. Inspect the displayed package name, not its resources.
        std::string candidate = path;
        for (auto slash = path.find('/'); slash != std::string::npos; slash = path.find('/', slash + 1)) {
            auto dot = path.rfind('.', slash);
            if (dot == std::string::npos || slash - dot > 9) continue;
            auto ext = lower(path.substr(dot + 1, slash - dot - 1));
            if (ext == "app" || ext == "workflow" || ext == "scptd" || ext == "pkg" || ext == "mpkg") {
                candidate = path.substr(0, slash);
                break;
            }
        }
        auto ext = ext_of(candidate);
        if (video.count(ext)) video_bytes += sz;
        if (audio.count(ext)) audio_bytes += sz;
        if (programs.count(ext) || ext == "dmg") {
            auto inner = ext_of(candidate.substr(0, candidate.find_last_of('.')));
            if (video.count(inner) || audio.count(inner)) {
                t.state = SHOAL_TRUST_BLOCKED;
                t.reason = SHOAL_REASON_DISGUISED_PROGRAM;
                t.detail = candidate;
                return t;
            }
            if (program.empty() && ext != "dmg") program = candidate;
        }
        if (archive.count(ext) && archive_file.empty()) archive_file = path;
    }
    bool media = named_video || (total > 0 && video_bytes + audio_bytes > total / 2);
    if (media && !program.empty()) { t.state = SHOAL_TRUST_BLOCKED; t.reason = SHOAL_REASON_DISGUISED_PROGRAM; t.detail = program; return t; }
    if (!shortcut.empty()) { t.state = SHOAL_TRUST_BLOCKED; t.reason = SHOAL_REASON_SHORTCUT; t.detail = shortcut; return t; }
    if (named_video && video_bytes == 0) {
        if (!archive_file.empty()) { t.state = SHOAL_TRUST_WARNING; t.reason = SHOAL_REASON_ARCHIVED_VIDEO; t.detail = archive_file; return t; }
        t.state = SHOAL_TRUST_BLOCKED; t.reason = SHOAL_REASON_NO_VIDEO; return t;
    }
    return t;
}

}  // namespace

namespace {
struct StateLock {
    int fd = -1;
    ~StateLock() { if (fd >= 0) close(fd); }
};

struct Limits { int connections, files, per_transfer, active; };

// GUI apps start with a soft limit of 256 descriptors. Every TCP peer and open file needs one.
void raise_descriptor_limit() {
    rlimit descriptors{};
    if (getrlimit(RLIMIT_NOFILE, &descriptors) != 0) return;
    rlim_t want = std::min<rlim_t>(descriptors.rlim_max, OPEN_MAX);
    int per_process = 0;
    size_t size = sizeof per_process;
    if (sysctlbyname("kern.maxfilesperproc", &per_process, &size, nullptr, 0) == 0 && per_process > 0)
        want = std::min<rlim_t>(want, rlim_t(per_process));
    if (want > descriptors.rlim_cur) {
        descriptors.rlim_cur = want;
        setrlimit(RLIMIT_NOFILE, &descriptors);
    }
}

// SHOAL_TCP_FIRST=0 turns the preference off, for comparisons.
bool tcp_first_wanted(int profile) {
    char const *env = getenv("SHOAL_TCP_FIRST");
    if (env && *env) return std::strcmp(env, "0") != 0;
    return profile != 0;
}

Limits profile_limits(int profile) {
    static constexpr Limits profiles[] = {{80, 24, 32, 2}, {240, 64, 120, 4}, {600, 128, 240, 8}};
    auto limits = profiles[std::clamp(profile, 0, 2)];
    rlimit descriptors{};
    if (getrlimit(RLIMIT_NOFILE, &descriptors) == 0) {
        int available = int(std::min<rlim_t>(descriptors.rlim_cur, 8192));
        available = std::max(4, available - std::max(32, available / 4));
        limits.files = std::min(limits.files, std::max(1, available / 4));
        limits.connections = std::min(limits.connections, available - limits.files);
    }
    limits.per_transfer = std::min(limits.per_transfer, limits.connections);
    return limits;
}

bool configure(lt::settings_pack &p, int profile, Limits limits) {
    p.set_int(lt::settings_pack::connections_limit, limits.connections);
    p.set_int(lt::settings_pack::file_pool_size, limits.files);
    p.set_int(lt::settings_pack::active_downloads, limits.active);
    p.set_int(lt::settings_pack::disk_write_mode, lt::settings_pack::always_pwrite);
    // Stock Homebrew libtorrent also builds Shoal. The bundled library adds this preference.
    int tcp_first = lt::setting_by_name("prefer_tcp_connections");
    if (tcp_first < 0) return false;
    bool on = tcp_first_wanted(profile);
    p.set_bool(tcp_first, on);
    return on;
}

int disk_issue(lt::error_code const &e) {
    if (e.category() != lt::generic_category() && e.category() != lt::system_category()) return 0;
    switch (e.value()) {
        case ENOSPC: case EDQUOT: return SHOAL_DISK_FULL;
        case EACCES: case EPERM: case EROFS: return SHOAL_DISK_PERMISSION;
        case EMFILE: case ENFILE: return SHOAL_DISK_FILES_LIMIT;
        default: return 0;
    }
}

// A sparse or partially downloaded file is only expected if at least one
// verified piece overlaps it. Unselected files can live in the part file.
int restored_storage(lt::add_torrent_params const &a) {
    std::error_code ec;
    if (!fs::is_directory(a.save_path, ec))
        return ec && ec != std::errc::no_such_file_or_directory ? 0 : SHOAL_DISK_UNAVAILABLE;
    if (!a.ti || !a.renamed_files.empty()) return 0;
    auto const &layout = a.ti->layout();
    for (auto i : layout.file_range()) {
        if (layout.pad_file_at(i) || layout.file_size(i) == 0 ||
            (int(i) < int(a.file_priorities.size()) && a.file_priorities[int(i)] == lt::dont_download)) continue;
        auto path = fs::path(a.save_path) / layout.file_path(i);
        if (fs::exists(path, ec) || ec) continue;
        if (a.flags & lt::torrent_flags::seed_mode) return SHOAL_DISK_MISSING_FILES;
        auto first = layout.map_file(i, 0, 1).piece;
        auto last = layout.map_file(i, layout.file_size(i) - 1, 1).piece;
        for (auto piece = first; piece <= last && int(piece) < a.have_pieces.size(); ++piece)
            if (a.have_pieces[piece]) return SHOAL_DISK_MISSING_FILES;
    }
    return 0;
}
} // namespace

struct shoal_session {
    StateLock lock; // Released after the libtorrent session and all disk jobs.
    Limits limits = profile_limits(1);
    std::map<std::string, int> disk_issues;
    using MapKey = std::tuple<lt::address, lt::portmap_transport, lt::port_mapping_t>;
    std::map<MapKey, int> mapped_ports;
    bool mapping_failed = false;
    std::chrono::steady_clock::time_point mapping_since = std::chrono::steady_clock::now();
    bool mapping_enabled = true;
    bool loopback = false;

    void apply_network(lt::settings_pack const &settings) {
        ses->apply_settings(settings);
        if (draft && draft->metadata_session) draft->metadata_session->apply_settings(settings);
    }

    void apply_filter(lt::ip_filter const &filter) {
        ses->set_ip_filter(filter);
        if (draft && draft->metadata_session) draft->metadata_session->set_ip_filter(filter);
    }
    bool tcp_first = false;
    std::unique_ptr<lt::session> ses;
    fs::path dir;
    std::map<std::string, lt::torrent_handle> handles;
    std::map<std::string, lt::torrent_status> status;
    std::map<lt::torrent_handle, std::string> ids;
    std::string stable_id(lt::torrent_handle const &h, lt::info_hash_t const &hashes) const {
        auto it = ids.find(h);
        return it == ids.end() ? id_of(hashes) : it->second;
    }
    std::map<std::string, Trust> trust;
    std::map<std::string, std::string> errors;
    struct Draft {
        uint64_t token;
        lt::add_torrent_params params;
        std::unique_ptr<lt::session> metadata_session;
        lt::torrent_handle magnet;
    };
    std::unique_ptr<Draft> draft;
    struct Boost { int file; int original; };
    std::map<std::string, Boost> next;
    std::set<lt::torrent_handle> received_piece;
    std::map<lt::torrent_handle, unsigned> pending_completions;
    // Extra DHT announces shortly after a torrent is added (see retry_dht).
    std::map<lt::torrent_handle, std::pair<std::chrono::steady_clock::time_point, int>> dht_retry;
    int download_limit = 0;
    int listen_port = 51413;
    std::set<std::string> relocating;
    int pending_resume = 0;

    // Reserve priority 7 for the playback buffer. Giving the entire file
    // the same priority lets ordinary requests compete with its first pieces.
    static constexpr lt::download_priority_t next_priority{6};
    static constexpr int64_t buffer_bytes = 8 * 1024 * 1024;

    void schedule_buffer(lt::torrent_handle const &h, int file) {
        auto ti = h.torrent_file();
        if (!ti || file < 0 || file >= ti->num_files() || h.status({}).is_seeding) return;
        lt::file_index_t index(file);
        auto const &layout = ti->layout();
        auto size = layout.file_size(index);
        if (size <= 0 || layout.pad_file_at(index) || h.file_priority(index) == lt::dont_download) return;
        auto first = layout.map_file(index, 0, 1).piece;
        auto last = layout.map_file(index, std::min(size, buffer_bytes) - 1, 1).piece;
        for (int p = int(first); p <= int(last); ++p)
            h.set_piece_deadline(lt::piece_index_t(p), (p - int(first) + 1) * 100);
    }

    fs::path boost_path(std::string const &id) const { return dir / "resume" / (id + ".next"); }
    void clear_boost(std::string const &id, lt::torrent_handle const &h) {
        auto it = next.find(id);
        if (it == next.end()) return;
        h.clear_piece_deadlines();
        h.file_priority(lt::file_index_t(it->second.file), lt::download_priority_t(it->second.original));
        next.erase(it);
        std::error_code ec;
        fs::remove(boost_path(id), ec);
        request_resume(h);
    }

    fs::path resume_path(std::string const &id) const { return dir / "resume" / (id + ".resume"); }

    lt::torrent_handle find(char const *id) const {
        auto it = handles.find(id ? id : "");
        return it == handles.end() ? lt::torrent_handle() : it->second;
    }

    void request_resume(lt::torrent_handle const &h) {
        if (!h.is_valid()) return;
        h.save_resume_data(lt::torrent_handle::save_info_dict | lt::torrent_handle::only_if_modified);
        pending_resume++;
    }

    // Decide what a torrent may do once its file list is known.
    void apply_trust(std::string const &id, lt::torrent_handle const &h) {
        auto ti = h.torrent_file();
        if (!ti) return;
        Trust &t = trust[id];
        if (t.overridden) { t.state = SHOAL_TRUST_OK; h.unset_flags(lt::torrent_flags::upload_mode); return; }
        Trust r = check_contents(*ti);
        t.state = r.state; t.reason = r.reason; t.detail = r.detail;
        if (r.state == SHOAL_TRUST_BLOCKED) {
            h.unset_flags(lt::torrent_flags::auto_managed);
            h.set_flags(lt::torrent_flags::upload_mode);
            h.pause();
        } else {
            if (h.flags() & lt::torrent_flags::upload_mode && !(h.flags() & lt::torrent_flags::paused))
                h.set_flags(lt::torrent_flags::auto_managed);
            h.unset_flags(lt::torrent_flags::upload_mode);
        }
    }

    void track(lt::torrent_handle const &h) {
        std::string id = stable_id(h, h.info_hashes());
        if (handles.count(id)) return;
        h.set_max_connections(limits.per_transfer);
        dht_retry[h] = {std::chrono::steady_clock::now(), 0};
        ids[h] = id;
        handles[id] = h;
        Boost b;
        auto ti = h.torrent_file();
        if (ti && std::ifstream(boost_path(id)) >> b.file >> b.original &&
            b.file >= 0 && b.file < ti->num_files() && b.original > 0 && b.original <= 7 &&
            !ti->layout().pad_file_at(lt::file_index_t(b.file)) &&
            h.file_priority(lt::file_index_t(b.file)) != lt::dont_download) {
            next[id] = b;
            h.file_priority(lt::file_index_t(b.file), next_priority);
            schedule_buffer(h, b.file);
        }
        status[id] = h.status();
        if (!trust.count(id)) trust[id] = Trust{};
        if (h.torrent_file()) apply_trust(id, h);
    }

    void handle_alerts() {
        std::vector<lt::alert *> alerts;
        ses->pop_alerts(&alerts);
        for (lt::alert *a : alerts) {
            if (auto *ta = lt::alert_cast<lt::add_torrent_alert>(a)) {
                if (ta->error) continue;
                track(ta->handle);
            } else if (auto *su = lt::alert_cast<lt::state_update_alert>(a)) {
                for (auto const &st : su->status) {
                    auto it = ids.find(st.handle);
                    if (it != ids.end()) status[it->second] = st;
                }
            } else if (auto *mr = lt::alert_cast<lt::metadata_received_alert>(a)) {
                std::string id = stable_id(mr->handle, mr->handle.info_hashes());
                apply_trust(id, mr->handle);
                request_resume(mr->handle);
            } else if (auto *fp = lt::alert_cast<lt::file_prio_alert>(a)) {
                // A completed asynchronous file update resets per-piece priorities.
                auto it = ids.find(fp->handle);
                if (it == ids.end() || !fp->handle.is_valid() || fp->error) continue;
                auto boost = next.find(it->second);
                if (boost != next.end()) schedule_buffer(fp->handle, boost->second.file);
                request_resume(fp->handle);
            } else if (auto *piece = lt::alert_cast<lt::piece_finished_alert>(a)) {
                received_piece.insert(piece->handle);
            } else if (auto *change = lt::alert_cast<lt::state_changed_alert>(a)) {
                // Disk verification also emits piece alerts. Discard those on every
                // state boundary and only announce a finish reached from downloading.
                bool had_piece = received_piece.erase(change->handle) != 0;
                if (had_piece && change->prev_state == lt::torrent_status::downloading &&
                    change->state == lt::torrent_status::finished)
                    ++pending_completions[change->handle];
            } else if (auto *tf = lt::alert_cast<lt::torrent_finished_alert>(a)) {
                request_resume(tf->handle);
            } else if (auto *sr = lt::alert_cast<lt::save_resume_data_alert>(a)) {
                pending_resume--;
                auto it = ids.find(sr->handle);
                if (it == ids.end()) continue;
                auto const &id = it->second;
                fs::create_directories(dir / "resume");
                write_file(resume_path(id), lt::write_resume_data_buf(sr->params));
            } else if (lt::alert_cast<lt::save_resume_data_failed_alert>(a)) {
                pending_resume--;
            } else if (auto *rm = lt::alert_cast<lt::torrent_removed_alert>(a)) {
                std::string id = stable_id(rm->handle, rm->info_hashes);
                ids.erase(rm->handle);
                disk_issues.erase(id);
                handles.erase(id); status.erase(id); trust.erase(id); errors.erase(id);
                std::error_code ec;
                fs::remove(dir / "resume" / (id + ".missing"), ec);
                fs::remove(resume_path(id), ec);
                fs::remove(boost_path(id), ec);
                next.erase(id); relocating.erase(id); pending_completions.erase(rm->handle); received_piece.erase(rm->handle); dht_retry.erase(rm->handle);
            } else if (auto *moved = lt::alert_cast<lt::storage_moved_alert>(a)) {
                auto id = stable_id(moved->handle, moved->handle.info_hashes());
                relocating.erase(id);
                disk_issues.erase(id);
                std::error_code ec; fs::remove(dir / "resume" / (id + ".missing"), ec);
                errors.erase(id);
                request_resume(moved->handle);
            } else if (auto *failed = lt::alert_cast<lt::storage_moved_failed_alert>(a)) {
                auto id = stable_id(failed->handle, failed->handle.info_hashes());
                relocating.erase(id);
                errors[id] = failed->error.message();
            } else if (auto *mapped = lt::alert_cast<lt::portmap_alert>(a)) {
                MapKey key{mapped->local_address, mapped->map_transport, mapped->mapping};
                if (mapping_enabled && mapped->external_port > 0)
                    mapped_ports[key] = mapped->external_port;
                else mapped_ports.erase(key);
            } else if (auto *failed = lt::alert_cast<lt::portmap_error_alert>(a)) {
                mapped_ports.erase(MapKey{failed->local_address, failed->map_transport, failed->mapping});
                mapping_failed = true;
            } else if (auto *te = lt::alert_cast<lt::torrent_error_alert>(a)) {
                auto id = stable_id(te->handle, te->handle.info_hashes());
                if (int issue = disk_issue(te->error)) disk_issues[id] = issue;
                errors[id] = te->error.message();
            } else if (auto *fe = lt::alert_cast<lt::file_error_alert>(a)) {
                auto id = stable_id(fe->handle, fe->handle.info_hashes());
                if (int issue = disk_issue(fe->error)) disk_issues[id] = issue;
                errors[id] = fe->error.message() + " (" + fe->filename() + ")";
            }
        }
        retry_dht();
    }

    // The first DHT announce happens while the routing table is still empty, often before the
    // bootstrap routers' DNS lookups finish. It finds nothing, and the next regular announce is
    // up to 15 minutes away. Ask again a few times while the torrent has no peers.
    void retry_dht() {
        static constexpr std::chrono::seconds steps[] = {std::chrono::seconds(1), std::chrono::seconds(3), std::chrono::seconds(6), std::chrono::seconds(12)};
        auto now = std::chrono::steady_clock::now();
        for (auto it = dht_retry.begin(); it != dht_retry.end();) {
            auto &[start, step] = it->second;
            if (now - start < steps[step]) { ++it; continue; }
            lt::torrent_handle const &h = it->first;
            if (h.is_valid()) {
                auto st = h.status({});
                bool wants_peers = st.state == lt::torrent_status::downloading_metadata || st.state == lt::torrent_status::downloading;
                if (wants_peers && st.num_peers == 0 && !(st.flags & (lt::torrent_flags::paused | lt::torrent_flags::upload_mode)))
                    h.force_dht_announce();
            }
            if (++step == int(std::size(steps))) it = dht_retry.erase(it); else ++it;
        }
    }
};

extern "C" {

shoal_session *shoal_session_create(const char *state_dir, int listen_port, const char *user_agent) {
    return shoal_session_open(state_dir, listen_port, user_agent, 1, false);
}

static shoal_session *open_session(const char *state_dir, int listen_port, const char *user_agent,
                                   int profile, bool loopback, bool suspended) {
    auto owner = std::make_unique<shoal_session>();
    auto *s = owner.get();
    s->dir = state_dir;
    std::error_code ec;
    fs::create_directories(s->dir, ec);
    if (ec) { errno = ec.value(); return nullptr; }
    s->lock.fd = open((s->dir / "session.lock").c_str(), O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (s->lock.fd < 0) {
        if (errno == EWOULDBLOCK) errno = EBUSY;  // another Shoal holds this state folder
        return nullptr;
    }
    if (ftruncate(s->lock.fd, 0) != 0 || dprintf(s->lock.fd, "%d", getpid()) < 0) return nullptr;
    fs::create_directories(s->dir / "resume", ec);
    if (ec) { errno = ec.value(); return nullptr; }
    lt::session_params params;
    auto state = read_file(s->dir / "session.state");
    if (!state.empty()) {
        try { params = lt::read_session_params(state, lt::session_handle::save_dht_state); } catch (...) {}
    }
    auto &sp = params.settings;
    s->listen_port = listen_port > 0 ? listen_port : 51413;
    std::string port = std::to_string(s->listen_port);
    raise_descriptor_limit();
    s->limits = profile_limits(profile);
    s->tcp_first = configure(sp, profile, s->limits);
    s->loopback = loopback;
    if (suspended) {
        params.flags |= lt::session::paused;
        loopback = true; // No external listeners, peer discovery or port mapping during app startup.
    }
    s->mapping_enabled = !loopback;
    sp.set_str(lt::settings_pack::listen_interfaces, loopback ? "127.0.0.1:" + port : "0.0.0.0:" + port + ",[::]:" + port);
    if (loopback) sp.set_str(lt::settings_pack::outgoing_interfaces, "127.0.0.1");
    sp.set_str(lt::settings_pack::user_agent, user_agent ? user_agent : "Shoal");
    sp.set_str(lt::settings_pack::peer_fingerprint, lt::generate_fingerprint("SH", 0, 3));
    sp.set_int(lt::settings_pack::alert_mask, lt::alert_category::status | lt::alert_category::error | lt::alert_category::storage | lt::alert_category::port_mapping | lt::alert_category::piece_progress);
    sp.set_bool(lt::settings_pack::enable_dht, !loopback);
    sp.set_bool(lt::settings_pack::enable_lsd, !loopback);
    sp.set_bool(lt::settings_pack::enable_upnp, !loopback);
    sp.set_bool(lt::settings_pack::enable_natpmp, !loopback);
    s->ses = std::make_unique<lt::session>(std::move(params));

    // Bring back everything from the last run.
    for (auto const &entry : fs::directory_iterator(s->dir / "resume", ec)) {
        if (entry.path().extension() != ".resume") continue;
        auto buf = read_file(entry.path());
        lt::error_code rec;
        lt::add_torrent_params atp = lt::read_resume_data(buf, rec);
        if (rec) continue;
        auto id = id_of(atp.info_hashes);
        auto marker = s->dir / "resume" / (id + ".missing");
        int issue = restored_storage(atp);
        if (!issue && fs::exists(marker, ec)) issue = SHOAL_DISK_MISSING_FILES;
        if (issue) {
            s->disk_issues[id] = issue;
            if (issue == SHOAL_DISK_MISSING_FILES) write_file(marker, {});
            atp.flags |= lt::torrent_flags::paused;
            atp.flags &= ~lt::torrent_flags::auto_managed;
        }
        // Re-evaluate old resume records before rejoining the swarm. A new release may
        // recognize a file type the previous contents check did not know about.
        if (!atp.ti || check_contents(*atp.ti).state == SHOAL_TRUST_BLOCKED) {
            atp.flags |= lt::torrent_flags::upload_mode;
            atp.flags &= ~lt::torrent_flags::auto_managed;
            if (atp.ti) atp.flags |= lt::torrent_flags::paused;
        }
        s->ses->async_add_torrent(std::move(atp));
    }
    return owner.release();
}

shoal_session *shoal_session_open(const char *dir, int port, const char *agent, int profile, bool loopback) {
    return open_session(dir, port, agent, profile, loopback, false);
}

shoal_session *shoal_session_suspended(const char *dir, int port, const char *agent, int profile) {
    return open_session(dir, port, agent, profile, false, true);
}

void shoal_session_destroy(shoal_session *s, int timeout_ms) {
    if (!s) return;
    s->ses->pause();
    for (auto &kv : s->handles) {
        if (kv.second.is_valid() && kv.second.need_save_resume_data()) {
            kv.second.save_resume_data(lt::torrent_handle::save_info_dict);
            s->pending_resume++;
        }
    }
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    while (s->pending_resume > 0 && std::chrono::steady_clock::now() < deadline) {
        s->ses->wait_for_alert(std::chrono::milliseconds(100));
        s->handle_alerts();
    }
    write_file(s->dir / "session.state", lt::write_session_params_buf(s->ses->session_state(lt::session_handle::save_dht_state)));
    delete s;
}

static int add_params(shoal_session *s, lt::add_torrent_params atp, const char *save_path, char out_id[65], char *err, size_t err_len) {
    atp.save_path = save_path ? save_path : ".";
    // Hold payload back until the contents check has seen the file list.
    atp.flags |= lt::torrent_flags::upload_mode;
    atp.flags &= ~lt::torrent_flags::paused;
    atp.flags &= ~lt::torrent_flags::auto_managed;
    atp.flags |= lt::torrent_flags::duplicate_is_error;
    std::string id = id_of(atp.info_hashes.has_v1() || atp.info_hashes.has_v2() ? atp.info_hashes : (atp.ti ? atp.ti->info_hashes() : atp.info_hashes));
    if (s->handles.count(id)) { set_err(err, err_len, "This torrent is already in the list."); copy_str(out_id, 65, id); return -1; }
    lt::error_code ec;
    lt::torrent_handle h = s->ses->add_torrent(std::move(atp), ec);
    if (ec) { set_err(err, err_len, ec.message()); return -1; }
    s->track(h);
    copy_str(out_id, 65, id_of(h.info_hashes()));
    s->request_resume(h);
    return 0;
}

int shoal_add_magnet(shoal_session *s, const char *uri, const char *save_path, char out_id[65], char *err, size_t err_len) {
    lt::error_code ec;
    lt::add_torrent_params atp = lt::parse_magnet_uri(uri ? uri : "", ec);
    if (ec) { set_err(err, err_len, "Not a valid magnet link: " + ec.message()); return -1; }
    return add_params(s, std::move(atp), save_path, out_id, err, err_len);
}

int shoal_add_torrent_file(shoal_session *s, const char *path, const char *save_path, char out_id[65], char *err, size_t err_len) {
    try {
        lt::add_torrent_params atp = lt::load_torrent_file(path ? path : "");
        return add_params(s, std::move(atp), save_path, out_id, err, err_len);
    } catch (std::exception const &e) {
        set_err(err, err_len, std::string("Could not read the torrent file: ") + e.what());
        return -1;
    }
}

void shoal_cancel_review(shoal_session *s, uint64_t token) {
    if (s->draft && s->draft->token == token) s->draft.reset();
}

int shoal_prepare(shoal_session *s, uint64_t token, const char *source, bool magnet, char *err, size_t len) {
    try {
        auto draft = std::make_unique<shoal_session::Draft>();
        draft->token = token;
        if (magnet) {
            lt::error_code ec;
            draft->params = lt::parse_magnet_uri(source, ec);
            if (ec) throw std::runtime_error(ec.message());
            auto request = draft->params;
            request.flags |= lt::torrent_flags::upload_mode | lt::torrent_flags::default_dont_download;
            request.flags &= ~(lt::torrent_flags::auto_managed | lt::torrent_flags::paused);
            request.save_path = (s->dir / "metadata").string();
            // A draft uses a separate session but follows the same routing, encryption and IP policy.
            auto params = s->ses->session_state(lt::session_handle::save_dht_state
                | lt::session_handle::save_settings | lt::session_handle::save_ip_filter);
            if (s->ses->is_paused()) params.flags |= lt::session::paused;
            auto device = s->ses->get_settings().get_str(lt::settings_pack::outgoing_interfaces);
            params.settings.set_str(lt::settings_pack::listen_interfaces, device.empty()
                ? "0.0.0.0:0,[::]:0" : device + ":0");
            params.settings.set_bool(lt::settings_pack::enable_upnp, false);
            params.settings.set_bool(lt::settings_pack::enable_natpmp, false);
            draft->metadata_session = std::make_unique<lt::session>(std::move(params));
            draft->magnet = draft->metadata_session->add_torrent(std::move(request), ec);
            if (ec) throw std::runtime_error(ec.message());
        } else {
            draft->params = lt::load_torrent_file(source);
        }
        s->draft = std::move(draft);
        return 0;
    } catch (std::exception const &e) { set_err(err, len, e.what()); return -1; }
}

int shoal_manifest(shoal_session *s, uint64_t token, shoal_file *out, int max, char *err, size_t len) {
    if (!s->draft || s->draft->token != token) { set_err(err, len, "Review expired."); return -1; }
    auto &d = *s->draft;
    if (!d.params.ti) {
        auto status = d.magnet.status();
        if (status.errc) { set_err(err, len, status.errc.message()); return -1; }
        if (!status.has_metadata) return 0;
        d.params.ti = std::make_shared<lt::torrent_info>(*d.magnet.torrent_file());
        d.params.info_hashes = d.params.ti->info_hashes();
    }
    auto const &layout = d.params.ti->layout();
    int count = 0;
    for (auto i : layout.file_range()) {
        if (layout.pad_file_at(i)) continue;
        auto path = layout.file_path(i);
        if (path.empty() || path.size() >= sizeof(shoal_file::path) || fs::path(path).is_absolute() ||
            layout.file_flags(i) & lt::file_storage::flag_symlink) {
            set_err(err, len, "Unsupported file path in torrent."); return -1;
        }
        if (count < max) {
            auto &f = out[count];
            f = {};
            f.index = int(i);
            copy_str(f.path, sizeof f.path, path);
            f.size = layout.file_size(i);
            f.priority = 4;
        }
        ++count;
    }
    if (!count) { set_err(err, len, "The torrent has no files."); return -1; }
    return count;
}

int shoal_review_contents(shoal_session *s, uint64_t token, shoal_contents *out, char *err, size_t len) {
    if (!s->draft || s->draft->token != token || !s->draft->params.ti || !out) {
        set_err(err, len, "The file list is not ready."); return -1;
    }
    auto const &info = *s->draft->params.ti;
    auto result = check_contents(info);
    *out = {};
    copy_str(out->name, sizeof out->name, info.name());
    copy_str(out->detail, sizeof out->detail, result.detail);
    out->trust = result.state;
    out->reason = result.reason;
    return 0;
}

static fs::path checked_destination(fs::path const &root, lt::file_storage const &layout, lt::file_index_t index) {
    auto relative = fs::path(layout.file_path(index)).lexically_normal();
    if (relative.empty() || relative.is_absolute() || *relative.begin() == ".." ||
        layout.file_flags(index) & lt::file_storage::flag_symlink)
        throw std::runtime_error("The torrent layout includes an unsafe path or symbolic link.");
    auto dest = root / relative;
    if (dest == root || fs::weakly_canonical(dest) != dest)
        throw std::runtime_error("The torrent layout includes an unsafe path or symbolic link.");
    return dest;
}

int shoal_import_existing(shoal_session *s, const char *path, const char *folder, char id[65], char *err, size_t len) {
    try {
        auto params = lt::load_torrent_file(path);
        auto const &layout = params.ti->layout();
        auto root = fs::canonical(folder);
        if (!fs::is_directory(root)) throw std::runtime_error("Choose an available folder.");
        auto findings = check_contents(*params.ti);
        if (findings.state != SHOAL_TRUST_OK)
            throw std::runtime_error("Review this torrent in Shoal before adding it.");
        for (auto index : layout.file_range()) {
            auto dest = checked_destination(root, layout, index);
            if (layout.pad_file_at(index) || layout.file_size(index) == 0) continue;
            if (!fs::is_regular_file(dest) || fs::file_size(dest) != std::uintmax_t(layout.file_size(index)))
                throw std::runtime_error("Some files are missing or have a different size.");
        }
        // Verify the existing data through libtorrent. Stop before requesting or seeding payload.
        params.flags |= lt::torrent_flags::stop_when_ready;
        return add_params(s, std::move(params), root.c_str(), id, err, len);
    } catch (std::exception const &e) { set_err(err, len, e.what()); return -1; }
}

int shoal_start_selected(shoal_session *s, uint64_t token, const char *folder, const int *files,
                         int count, char id[65], char *err, size_t len) {
    if (!s->draft || s->draft->token != token || !s->draft->params.ti || !files || count < 1) {
        set_err(err, len, "Select at least one file."); return -1;
    }
    try {
        auto params = s->draft->params;
        auto const &layout = params.ti->layout();
        params.file_priorities.assign(layout.num_files(), lt::dont_download);
        auto root = fs::canonical(folder);
        if (!fs::is_directory(root)) throw std::runtime_error("Choose an available folder.");
        for (auto index : layout.file_range()) checked_destination(root, layout, index);
        for (int n = 0; n < count; ++n) {
            if (files[n] < 0 || files[n] >= layout.num_files() || layout.pad_file_at(lt::file_index_t(files[n])))
                throw std::runtime_error("Invalid file selection.");
            params.file_priorities[files[n]] = lt::default_priority;
        }
        // A fresh add, without resume data or seed_mode, hashes existing files here.
        int result = add_params(s, std::move(params), root.c_str(), id, err, len);
        if (result == 0) s->draft.reset();
        return result;
    } catch (std::exception const &e) { set_err(err, len, e.what()); return -1; }
}

int shoal_recheck_folder(shoal_session *s, const char *id, const char *folder, char *err, size_t len) {
    auto h = s->find(id);
    if (!h.is_valid() || s->trust[id].state == SHOAL_TRUST_BLOCKED || s->relocating.count(id)) {
        set_err(err, len, "Cannot change the folder for this transfer."); return -1;
    }
    try {
        auto ti = h.torrent_file();
        if (!ti) throw std::runtime_error("Waiting for the file list.");
        auto root = fs::canonical(folder);
        if (!fs::is_directory(root)) throw std::runtime_error("Choose an available folder.");
        for (auto i : ti->layout().file_range()) {
            fs::path path = ti->layout().file_path(i);
            if (path.is_absolute() || *path.begin() == ".." ||
                fs::weakly_canonical(root / path) != root / path ||
                ti->layout().file_flags(i) & lt::file_storage::flag_symlink)
                throw std::runtime_error("Unsafe file path in destination.");
        }
        s->handle_alerts();
        s->received_piece.erase(h);
        if (fs::path(h.status(lt::torrent_handle::query_save_path).save_path).lexically_normal() == root) {
            s->disk_issues.erase(id);
            std::error_code ec;
            fs::remove(s->dir / "resume" / (std::string(id) + ".missing"), ec);
            h.clear_error();
            h.force_recheck();
        }
        else {
            s->relocating.insert(id);
            h.move_storage(root.string(), lt::move_flags_t::reset_save_path);
        }
        return 0;
    } catch (std::exception const &e) { set_err(err, len, e.what()); return -1; }
}

bool shoal_download_next(shoal_session *s, const char *id, int file) {
    auto h = s->find(id);
    if (!h.is_valid() || s->trust[id].state == SHOAL_TRUST_BLOCKED) return false;
    if (file == -1) { s->clear_boost(id, h); return true; }
    auto ti = h.torrent_file();
    if (!ti || file < 0 || file >= ti->num_files()) return false;
    lt::file_index_t index(file);
    auto const &layout = ti->layout();
    auto size = layout.file_size(index);
    auto progress = h.file_progress(lt::torrent_handle::piece_granularity);
    if (layout.pad_file_at(index) || !size || file >= int(progress.size()) || progress[file] >= size) return false;
    if (s->next.count(id) && s->next.at(id).file == file) return true;
    int original = static_cast<int>(static_cast<uint8_t>(h.file_priority(index)));
    if (original == 0) return false;
    s->clear_boost(id, h);
    auto record = std::to_string(file) + " " + std::to_string(original);
    if (!write_file(s->boost_path(id), {record.begin(), record.end()})) return false;
    s->next[id] = {file, original};
    h.file_priority(index, shoal_session::next_priority);
    s->schedule_buffer(h, file);
    s->request_resume(h);
    return true;
}

void shoal_poll(shoal_session *s) {
    s->ses->post_torrent_updates();
    s->handle_alerts();
    for (auto it = s->next.begin(); it != s->next.end();) {
        auto [id, boost] = *it++;
        auto h = s->find(id.c_str());
        if (!h.is_valid()) continue;
        auto ti = h.torrent_file();
        if (!ti) continue;
        auto progress = h.file_progress(lt::torrent_handle::piece_granularity);
        if (boost.file < int(progress.size()) && progress[boost.file] == ti->layout().file_size(lt::file_index_t(boost.file)))
            s->clear_boost(id, h);
    }
}

unsigned shoal_take_download_completions(shoal_session *s, const char *id) {
    auto event = s->pending_completions.extract(s->find(id));
    return event.empty() ? 0 : event.mapped();
}

int shoal_list(shoal_session *s, shoal_status *out, int max) {
    int i = 0;
    for (auto const &kv : s->status) {
        if (i >= max) { i++; continue; }
        lt::torrent_status const &st = kv.second;
        shoal_status &o = out[i];
        std::memset(&o, 0, sizeof o);
        copy_str(o.id, sizeof o.id, kv.first);
        copy_str(o.name, sizeof o.name, st.name.empty() ? kv.first : st.name);
        copy_str(o.save_path, sizeof o.save_path, st.save_path);
        auto er = s->errors.find(kv.first);
        std::string msg = er != s->errors.end() ? er->second : (st.errc ? st.errc.message() : "");
        auto issue = s->disk_issues.find(kv.first);
        o.disk_issue = issue == s->disk_issues.end() ? disk_issue(st.errc) : issue->second;
        o.storage_missing = o.disk_issue == SHOAL_DISK_UNAVAILABLE;
        copy_str(o.error, sizeof o.error, msg);
        if (!msg.empty() && !st.save_path.empty()) {
            std::error_code disk_error;
            auto exists = fs::exists(st.save_path, disk_error);
            o.storage_missing |= !exists && !disk_error;
        }
        switch (st.state) {
            case lt::torrent_status::downloading_metadata: o.state = SHOAL_STATE_METADATA; break;
            case lt::torrent_status::downloading: o.state = SHOAL_STATE_DOWNLOADING; break;
            case lt::torrent_status::finished: o.state = SHOAL_STATE_FINISHED; break;
            case lt::torrent_status::seeding: o.state = SHOAL_STATE_SEEDING; break;
            default: o.state = SHOAL_STATE_CHECKING; break;
        }
        auto tr = s->trust.find(kv.first);
        if (tr != s->trust.end()) {
            o.trust = tr->second.state; o.reason = tr->second.reason;
            copy_str(o.trust_detail, sizeof o.trust_detail, tr->second.detail);
        }
        if (s->relocating.count(kv.first)) o.state = SHOAL_STATE_CHECKING;
        o.queued = bool(st.flags & lt::torrent_flags::paused) && bool(st.flags & lt::torrent_flags::auto_managed);
        o.paused = bool(st.flags & lt::torrent_flags::paused) && !o.queued;
        o.next_file = s->next.count(kv.first) ? s->next.at(kv.first).file : -1;
        o.rate_limited = false;
        o.sequential = bool(st.flags & lt::torrent_flags::sequential_download);
        o.gated = bool(st.flags & lt::torrent_flags::upload_mode);
        o.has_metadata = st.has_metadata;
        o.progress = st.total_wanted > 0 ? float(double(st.total_wanted_done) / double(st.total_wanted)) : st.progress;
        o.total_wanted = st.total_wanted;
        o.total_wanted_done = st.total_wanted_done;
        o.total_size = st.total;
        o.all_time_upload = st.all_time_upload;
        o.all_time_download = st.all_time_download;
        o.download_rate = st.download_payload_rate;
        o.upload_rate = st.upload_payload_rate;
        o.num_peers = st.num_peers;
        o.num_seeds = st.num_seeds;
        o.swarm_seeds = st.num_complete;
        o.swarm_peers = st.num_incomplete;
        o.added_time = st.added_time;
        o.completed_time = st.completed_time;
        o.queue_position = static_cast<int>(st.queue_position);
        i++;
    }
    int64_t total_rate = 0;
    for (auto const &entry : s->status) total_rate += entry.second.download_payload_rate;
    for (int j = 0; j < std::min(i, max); ++j)
        out[j].rate_limited = s->download_limit > 0 && total_rate >= s->download_limit;
    return (int)s->status.size();
}

int shoal_files(shoal_session *s, const char *id, shoal_file *out, int max) {
    lt::torrent_handle h = s->find(id);
    if (!h.is_valid()) return -1;
    auto ti = h.torrent_file();
    if (!ti) return -1;
    auto const &files = ti->layout();
    if (!out) return int(files.num_files()); // upper bound including pad files
    auto progress = h.file_progress(lt::torrent_handle::piece_granularity);
    auto prios = h.get_file_priorities();
    auto pieces = h.status(lt::torrent_handle::query_pieces).pieces;
    int n = 0;
    for (lt::file_index_t i : files.file_range()) {
        if (files.pad_file_at(i)) continue;
        if (n < max) {
            shoal_file &f = out[n];
            copy_str(f.path, sizeof f.path, files.file_path(i));
            f.size = files.file_size(i);
            int idx = static_cast<int>(i);
            f.index = idx;
            f.verified_prefix = 0;
            if (f.size > 0) {
                auto start = files.file_offset(i);
                auto target = std::min<int64_t>(f.size, shoal_session::buffer_bytes);
                while (f.verified_prefix < target) {
                    auto offset = start + f.verified_prefix;
                    lt::piece_index_t piece(int(offset / ti->piece_length()));
                    if (int(piece) >= pieces.size() || !pieces[piece]) break;
                    f.verified_prefix += std::min<int64_t>(target - f.verified_prefix, ti->piece_length() - offset % ti->piece_length());
                }
            }
            f.done = idx < (int)progress.size() ? progress[idx] : 0;
            f.priority = idx < (int)prios.size() ? static_cast<int>(static_cast<std::uint8_t>(prios[idx])) : 4;
        }
        n++;
    }
    return n;
}

void shoal_pause(shoal_session *s, const char *id) {
    auto h = s->find(id);
    if (!h.is_valid()) return;
    h.unset_flags(lt::torrent_flags::auto_managed);
    h.pause();
    s->request_resume(h);
}

void shoal_move_to_front(shoal_session *s, const char *id) {
    auto h = s->find(id);
    if (h.is_valid() && s->trust[id].state != SHOAL_TRUST_BLOCKED) h.queue_position_top();
}

void shoal_refresh_peers(shoal_session *s, const char *id) {
    auto h = s->find(id);
    if (!h.is_valid() || s->trust[id].state == SHOAL_TRUST_BLOCKED) return;
    h.force_reannounce();
    auto ti = h.torrent_file();
    if (!ti || !ti->priv()) h.force_dht_announce();
}

void shoal_resume(shoal_session *s, const char *id) {
    auto h = s->find(id);
    if (!h.is_valid()) return;
    auto tr = s->trust.find(id);
    if (tr != s->trust.end() && tr->second.state == SHOAL_TRUST_BLOCKED && !tr->second.overridden) return;
    auto issue = s->disk_issues.find(id);
    if (issue != s->disk_issues.end()) {
        if (issue->second == SHOAL_DISK_UNAVAILABLE || issue->second == SHOAL_DISK_MISSING_FILES) {
            std::error_code ec;
            if (!fs::is_directory(h.status(lt::torrent_handle::query_save_path).save_path, ec)) return;
            fs::remove(s->dir / "resume" / (std::string(id) + ".missing"), ec);
            h.force_recheck();
        }
        s->disk_issues.erase(issue);
    }
    if (!(h.flags() & lt::torrent_flags::upload_mode)) h.set_flags(lt::torrent_flags::auto_managed);
    if (s->errors.erase(id) || h.status().errc) h.clear_error();
    h.resume();
}

void shoal_remove(shoal_session *s, const char *id, bool delete_files) {
    auto h = s->find(id);
    if (!h.is_valid()) return;
    s->ses->remove_torrent(h, delete_files ? lt::session_handle::delete_files : lt::remove_flags_t{});
}

void shoal_set_file_priority(shoal_session *s, const char *id, int file_index, int priority) {
    auto h = s->find(id);
    if (!h.is_valid()) return;
    auto ti = h.torrent_file();
    if (!ti || file_index < 0 || file_index >= ti->num_files() || s->trust[id].state == SHOAL_TRUST_BLOCKED) return;
    if (priority == 0) {
        s->handle_alerts();
        s->received_piece.erase(h);
    }
    if (s->next.count(id) && s->next.at(id).file == file_index) s->clear_boost(id, h);
    h.file_priority(lt::file_index_t(file_index), lt::download_priority_t(static_cast<std::uint8_t>(std::clamp(priority, 0, 7))));
    s->request_resume(h);
}

void shoal_set_sequential(shoal_session *s, const char *id, bool on) {
    auto h = s->find(id);
    if (!h.is_valid()) return;
    if (on) h.set_flags(lt::torrent_flags::sequential_download);
    else h.unset_flags(lt::torrent_flags::sequential_download);
}

void shoal_override_trust(shoal_session *s, const char *id) {
    auto h = s->find(id);
    if (!h.is_valid()) return;
    Trust &t = s->trust[id];
    t.overridden = true;
    t.state = SHOAL_TRUST_OK;
    // Older blocked sessions used zero priorities for every file.
    auto priorities = h.get_file_priorities();
    if (!priorities.empty() && std::all_of(priorities.begin(), priorities.end(), [](auto p){ return p == lt::dont_download; })) {
        std::fill(priorities.begin(), priorities.end(), lt::default_priority);
        h.prioritize_files(priorities);
    }
    h.unset_flags(lt::torrent_flags::upload_mode);
    h.set_flags(lt::torrent_flags::auto_managed);
    h.resume();
}

void shoal_set_rate_limits(shoal_session *s, int download, int upload) {
    s->download_limit = std::max(0, download);
    lt::settings_pack p;
    p.set_int(lt::settings_pack::download_rate_limit, std::max(0, download));
    p.set_int(lt::settings_pack::upload_rate_limit, std::max(0, upload));
    s->apply_network(p);
}

void shoal_set_profile(shoal_session *s, int profile) {
    s->limits = profile_limits(profile);
    lt::settings_pack settings;
    s->tcp_first = configure(settings, profile, s->limits);
    s->ses->apply_settings(std::move(settings));
    for (auto const &[id, h] : s->handles)
        if (h.is_valid()) h.set_max_connections(s->limits.per_transfer);
}

int shoal_mapped_port(shoal_session *s) {
    if (!s->mapping_enabled) return -2;
    if (!s->mapped_ports.empty()) return s->mapped_ports.begin()->second;
    // Routers without UPnP or NAT-PMP often never answer, so libtorrent reports no error.
    bool silent = std::chrono::steady_clock::now() - s->mapping_since > std::chrono::seconds(30);
    return s->mapping_failed || silent ? -1 : 0;
}

bool shoal_tcp_first(shoal_session *s) { return s->tcp_first; }
int shoal_connection_limit(shoal_session *s) { return s->limits.connections; }
int shoal_file_limit(shoal_session *s) { return s->limits.files; }

void shoal_pause_all(shoal_session *s, bool paused) {
    auto apply = [paused](lt::session &session) {
        if (paused) session.pause(); else session.resume();
    };
    apply(*s->ses);
    if (s->draft && s->draft->metadata_session) apply(*s->draft->metadata_session);
}

int shoal_move_storage(shoal_session *s, const char *id, const char *folder, char *err, size_t len) {
    auto h = s->find(id);
    if (!h.is_valid() || s->relocating.count(id)) { set_err(err, len, "This transfer can't be moved now."); return -1; }
    try {
        std::error_code ec;
        fs::create_directories(folder, ec);
        auto root = fs::canonical(folder);
        if (fs::path(h.status(lt::torrent_handle::query_save_path).save_path).lexically_normal() == root) return 0;
        s->relocating.insert(id);
        // Keeps any file already at the destination; libtorrent then verifies what it finds.
        h.move_storage(root.string(), lt::move_flags_t::dont_replace);
        return 0;
    } catch (std::exception const &e) { set_err(err, len, e.what()); return -1; }
}

void shoal_set_encryption(shoal_session *s, bool required) {
    lt::settings_pack p;
    int policy = required ? lt::settings_pack::pe_forced : lt::settings_pack::pe_enabled;
    p.set_int(lt::settings_pack::out_enc_policy, policy);
    p.set_int(lt::settings_pack::in_enc_policy, policy);
    p.set_int(lt::settings_pack::allowed_enc_level, required ? lt::settings_pack::pe_rc4 : lt::settings_pack::pe_both);
    p.set_bool(lt::settings_pack::prefer_rc4, required);
    s->apply_network(p);
}

void shoal_bind_interface(shoal_session *s, const char *interface_name) {
    std::string port = std::to_string(s->listen_port);
    std::string name = s->loopback ? "127.0.0.1" : (interface_name ? interface_name : "");
    bool const local = name == "127.0.0.1";
    s->mapped_ports.clear();
    s->mapping_failed = false;
    s->mapping_since = std::chrono::steady_clock::now();
    s->mapping_enabled = name.empty();
    auto configure_route = [&](lt::session &session, bool draft) {
        lt::settings_pack p;
        std::string listen = draft ? "0" : port;
        p.set_str(lt::settings_pack::listen_interfaces, name.empty()
            ? "0.0.0.0:" + listen + ",[::]:" + listen : name + ":" + listen);
        p.set_str(lt::settings_pack::outgoing_interfaces, name);
        p.set_bool(lt::settings_pack::enable_upnp, !draft && name.empty());
        p.set_bool(lt::settings_pack::enable_natpmp, !draft && name.empty());
        p.set_bool(lt::settings_pack::enable_lsd, name.empty());
        p.set_bool(lt::settings_pack::enable_dht, !local);
        session.apply_settings(std::move(p));
    };
    configure_route(*s->ses, false);
    if (s->draft && s->draft->metadata_session) configure_route(*s->draft->metadata_session, true);
}

namespace {
// "description:1.2.3.0-1.2.3.255" (P2P/PeerGuardian) or "1.2.3.0 - 1.2.3.255 , 000 , description" (eMule DAT).
bool parse_range(std::string line, lt::address &first, lt::address &last) {
    auto trim = [](std::string v) {
        auto b = v.find_first_not_of(" \t\r"), e = v.find_last_not_of(" \t\r");
        return b == std::string::npos ? std::string() : v.substr(b, e - b + 1);
    };
    line = trim(line);
    if (line.empty() || line[0] == '#' || line[0] == ';') return false;
    std::string range;
    if (auto comma = line.find(','); comma != std::string::npos && line.find('-') < comma) {
        range = line.substr(0, comma);
        if (auto rest = line.substr(comma + 1); !rest.empty()) {
            auto level = trim(rest.substr(0, rest.find(',')));
            if (!level.empty() && std::all_of(level.begin(), level.end(), ::isdigit) && std::stoi(level) > 127) return false;
        }
    } else {
        auto colon = line.rfind(':');
        // IPv6 ranges contain colons too; P2P lists are IPv4, so take the part after the last ':' that precedes a dot range.
        range = colon == std::string::npos ? line : line.substr(colon + 1);
        if (range.find('-') == std::string::npos) range = line;
    }
    auto dash = range.find('-');
    if (dash == std::string::npos) return false;
    lt::error_code ec1, ec2;
    auto a = trim(range.substr(0, dash)), b = trim(range.substr(dash + 1));
    // eMule lists zero-pad octets ("001.002.003.004"); strip the padding.
    auto unpad = [](std::string v) {
        std::string out; std::stringstream ss(v); std::string part; bool firstPart = true;
        while (std::getline(ss, part, '.')) {
            part.erase(0, std::min(part.find_first_not_of('0'), part.size() - 1));
            out += (firstPart ? "" : ".") + part; firstPart = false;
        }
        return out;
    };
    if (a.find('.') != std::string::npos) { a = unpad(a); b = unpad(b); }
    first = lt::make_address(a, ec1);
    last = lt::make_address(b, ec2);
    return !ec1 && !ec2 && first.is_v4() == last.is_v4() && first <= last;
}
}

int shoal_set_ip_filter(shoal_session *s, const char *path) {
    lt::ip_filter filter;
    if (!path || !*path) { s->apply_filter(filter); return 0; }
    std::ifstream in(path);
    if (!in) return -1;
    int ranges = 0;
    std::string line;
    while (std::getline(in, line)) {
        lt::address first, last;
        if (!parse_range(line, first, last)) continue;
        try { filter.add_rule(first, last, lt::ip_filter::blocked); ++ranges; } catch (...) {}
    }
    if (in.bad()) return -1;
    if (ranges > 0) s->apply_filter(filter);
    return ranges;
}

const char *shoal_version(void) { return LIBTORRENT_VERSION; }

}  // extern "C"
