// Shoal engine implementation over libtorrent-rasterbar 2.x.
// Single-threaded by contract: the Swift side calls everything from one serial queue.

#include "shoal_core.h"

#include <libtorrent/add_torrent_params.hpp>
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
    static const std::set<std::string> winprog = {"exe", "scr", "bat", "cmd", "com", "pif", "msi", "vbs", "vbe", "js", "jse", "wsf", "ps1", "hta", "cpl"};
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
        if (video.count(e)) video_bytes += sz;
        if (audio.count(e)) audio_bytes += sz;
        if (e == "lnk") shortcut = path;
        if (winprog.count(e)) {
            // A media extension right before the program extension: "movie.mp4.exe"
            std::string stem = path.substr(0, path.size() - e.size() - 1);
            std::string inner = ext_of(stem);
            if (video.count(inner) || audio.count(inner)) { t.state = SHOAL_TRUST_BLOCKED; t.reason = SHOAL_REASON_DISGUISED_PROGRAM; t.detail = path; return t; }
            if (program.empty()) program = path;
        }
        if (archive.count(e) && archive_file.empty()) archive_file = path;
    }
    bool media = named_video || (total > 0 && (video_bytes + audio_bytes) * 2 > total);
    if (media && !program.empty()) { t.state = SHOAL_TRUST_BLOCKED; t.reason = SHOAL_REASON_DISGUISED_PROGRAM; t.detail = program; return t; }
    if (!shortcut.empty()) { t.state = SHOAL_TRUST_BLOCKED; t.reason = SHOAL_REASON_SHORTCUT; t.detail = shortcut; return t; }
    if (named_video && video_bytes == 0) {
        if (!archive_file.empty()) { t.state = SHOAL_TRUST_WARNING; t.reason = SHOAL_REASON_ARCHIVED_VIDEO; t.detail = archive_file; return t; }
        t.state = SHOAL_TRUST_BLOCKED; t.reason = SHOAL_REASON_NO_VIDEO; return t;
    }
    return t;
}

}  // namespace

struct shoal_session {
    std::unique_ptr<lt::session> ses;
    fs::path dir;
    std::map<std::string, lt::torrent_handle> handles;
    std::map<std::string, lt::torrent_status> status;
    std::map<std::string, Trust> trust;
    std::map<std::string, std::string> errors;
    int pending_resume = 0;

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
            std::vector<lt::download_priority_t> none(ti->num_files(), lt::dont_download);
            h.prioritize_files(none);
            h.pause();
        } else {
            h.unset_flags(lt::torrent_flags::upload_mode);
        }
    }

    void track(lt::torrent_handle const &h) {
        std::string id = id_of(h.info_hashes());
        handles[id] = h;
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
                for (auto const &st : su->status) status[id_of(st.info_hashes)] = st;
            } else if (auto *mr = lt::alert_cast<lt::metadata_received_alert>(a)) {
                std::string id = id_of(mr->handle.info_hashes());
                apply_trust(id, mr->handle);
                request_resume(mr->handle);
            } else if (auto *tf = lt::alert_cast<lt::torrent_finished_alert>(a)) {
                request_resume(tf->handle);
            } else if (auto *sr = lt::alert_cast<lt::save_resume_data_alert>(a)) {
                pending_resume--;
                std::string id = id_of(sr->params.info_hashes);
                fs::create_directories(dir / "resume");
                write_file(resume_path(id), lt::write_resume_data_buf(sr->params));
            } else if (lt::alert_cast<lt::save_resume_data_failed_alert>(a)) {
                pending_resume--;
            } else if (auto *rm = lt::alert_cast<lt::torrent_removed_alert>(a)) {
                std::string id = id_of(rm->info_hashes);
                handles.erase(id); status.erase(id); trust.erase(id); errors.erase(id);
                std::error_code ec;
                fs::remove(resume_path(id), ec);
            } else if (auto *te = lt::alert_cast<lt::torrent_error_alert>(a)) {
                errors[id_of(te->handle.info_hashes())] = te->error.message();
            } else if (auto *fe = lt::alert_cast<lt::file_error_alert>(a)) {
                errors[id_of(fe->handle.info_hashes())] = fe->error.message() + " (" + fe->filename() + ")";
            }
        }
    }
};

extern "C" {

shoal_session *shoal_session_create(const char *state_dir, int listen_port, const char *user_agent) {
    auto *s = new shoal_session();
    s->dir = state_dir;
    std::error_code ec;
    fs::create_directories(s->dir / "resume", ec);

    lt::session_params params;
    auto state = read_file(s->dir / "session.state");
    if (!state.empty()) {
        try { params = lt::read_session_params(state, lt::session_handle::save_dht_state); } catch (...) {}
    }
    auto &sp = params.settings;
    std::string port = std::to_string(listen_port > 0 ? listen_port : 51413);
    sp.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:" + port + ",[::]:" + port);
    sp.set_str(lt::settings_pack::user_agent, user_agent ? user_agent : "Shoal");
    sp.set_str(lt::settings_pack::peer_fingerprint, lt::generate_fingerprint("SH", 0, 1));
    sp.set_int(lt::settings_pack::alert_mask, lt::alert_category::status | lt::alert_category::error | lt::alert_category::storage);
    sp.set_bool(lt::settings_pack::enable_dht, true);
    sp.set_bool(lt::settings_pack::enable_lsd, true);
    sp.set_bool(lt::settings_pack::enable_upnp, true);
    sp.set_bool(lt::settings_pack::enable_natpmp, true);
    s->ses = std::make_unique<lt::session>(std::move(params));

    // Bring back everything from the last run.
    for (auto const &entry : fs::directory_iterator(s->dir / "resume", ec)) {
        if (entry.path().extension() != ".resume") continue;
        auto buf = read_file(entry.path());
        lt::error_code rec;
        lt::add_torrent_params atp = lt::read_resume_data(buf, rec);
        if (rec) continue;
        s->ses->async_add_torrent(std::move(atp));
    }
    return s;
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
    atp.flags |= lt::torrent_flags::auto_managed;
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

void shoal_poll(shoal_session *s) {
    s->ses->post_torrent_updates();
    s->handle_alerts();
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
        copy_str(o.error, sizeof o.error, msg);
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
        o.paused = bool(st.flags & lt::torrent_flags::paused);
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
    return (int)s->status.size();
}

int shoal_files(shoal_session *s, const char *id, shoal_file *out, int max) {
    lt::torrent_handle h = s->find(id);
    if (!h.is_valid()) return -1;
    auto ti = h.torrent_file();
    if (!ti) return -1;
    auto const &files = ti->layout();
    std::vector<std::int64_t> progress;
    h.file_progress(progress, lt::torrent_handle::piece_granularity);
    auto prios = h.get_file_priorities();
    int n = 0;
    for (lt::file_index_t i : files.file_range()) {
        if (files.pad_file_at(i)) continue;
        if (n < max) {
            shoal_file &f = out[n];
            copy_str(f.path, sizeof f.path, files.file_path(i));
            f.size = files.file_size(i);
            int idx = static_cast<int>(i);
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

void shoal_resume(shoal_session *s, const char *id) {
    auto h = s->find(id);
    if (!h.is_valid()) return;
    auto tr = s->trust.find(id);
    if (tr != s->trust.end() && tr->second.state == SHOAL_TRUST_BLOCKED && !tr->second.overridden) return;
    h.set_flags(lt::torrent_flags::auto_managed);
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
    if (auto ti = h.torrent_file()) {
        std::vector<lt::download_priority_t> all(ti->num_files(), lt::default_priority);
        h.prioritize_files(all);
    }
    h.unset_flags(lt::torrent_flags::upload_mode);
    h.set_flags(lt::torrent_flags::auto_managed);
    h.resume();
}

void shoal_set_rate_limits(shoal_session *s, int download, int upload) {
    lt::settings_pack p;
    p.set_int(lt::settings_pack::download_rate_limit, std::max(0, download));
    p.set_int(lt::settings_pack::upload_rate_limit, std::max(0, upload));
    s->ses->apply_settings(std::move(p));
}

void shoal_pause_all(shoal_session *s, bool paused) {
    if (paused) s->ses->pause(); else s->ses->resume();
}

const char *shoal_version(void) { return LIBTORRENT_VERSION; }

}  // extern "C"
