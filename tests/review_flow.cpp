// Real loopback seed. All fixtures and session state live in a temporary directory.
#include "shoal_core.h"
#include <libtorrent/create_torrent.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/torrent_info.hpp>
#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <thread>

namespace lt = libtorrent;
namespace fs = std::filesystem;
using namespace std::chrono_literals;
static void require(bool ok, std::string const &why) { if (!ok) throw std::runtime_error(why); }

template<class Predicate> void until(Predicate check, char const *why) {
    for (int i = 0; i < 450; ++i) {
        if (check()) return;
        std::this_thread::sleep_for(100ms);
    }
    throw std::runtime_error(why);
}

int main(int argc, char **argv) try {
    require(argc == 2, "pass a temporary root");
    fs::path root = fs::canonical(argv[1]);
    auto seed_folder = root / "seed";
    auto dest = root / "download";
    fs::create_directories(seed_folder / "Season");
    fs::create_directories(dest / "Season");
    std::string episode(1024 * 1024 + 5, 'a');
    for (size_t i = 0; i < episode.size(); ++i) episode[i] = char((i / 16384 + i) % 251);
    for (auto name : {"01.mp4", "02.mp4", "03.mp4"})
        std::ofstream(seed_folder / "Season" / name, std::ios::binary) << episode;

    lt::file_storage storage;
    lt::add_files(storage, (seed_folder / "Season").string());
    lt::create_torrent creator(storage, 16384);
    lt::set_piece_hashes(creator, seed_folder.string());
    auto torrent = root / "season.torrent";
    auto encoded = creator.generate_buf();
    std::ofstream(torrent, std::ios::binary).write(encoded.data(), encoded.size());

    auto session = shoal_session_create((root / "state").c_str(), 0, "Shoal-test");
    char err[512]{}, id[65]{};
    require(shoal_prepare(session, 10, torrent.c_str(), false, err, sizeof err) == 0, err);
    shoal_file files[8]{};
    require(shoal_manifest(session, 10, files, 8, err, sizeof err) == 3, "file manifest");
    require(files[1].index > files[0].index + 1, "fixture missing hybrid padding");
    int wanted[] = {files[0].index, files[1].index};
    // First episode matches. Second has a correct prefix and a damaged tail of the same length.
    fs::copy_file(seed_folder / files[0].path, dest / files[0].path);
    auto damaged = episode;
    std::fill(damaged.begin() + 32768, damaged.end(), '!');
    std::ofstream(dest / files[1].path, std::ios::binary) << damaged;
    require(shoal_list(session, nullptr, 0) == 0, "draft entered live queue");
    require(shoal_start_selected(session, 10, dest.c_str(), wanted, 2, id, err, sizeof err) == 0, err);
    until([&] {
        shoal_poll(session);
        return shoal_files(session, id, files, 8) == 3 && files[0].done == int64_t(episode.size()) &&
            files[1].done == 32768 && files[1].verified_prefix == 32768 && files[2].priority == 0;
    }, "local pieces not hash checked or skip lost");
    require(shoal_download_next(session, id, files[1].index), "priority rejected");
    until([&] { shoal_poll(session); shoal_files(session, id, files, 8); return files[1].priority == 7; }, "priority not applied");
    require(shoal_download_next(session, id, -1), "cancel priority");
    until([&] { shoal_poll(session); shoal_files(session, id, files, 8); return files[1].priority == 4; }, "priority not restored");
    require(shoal_download_next(session, id, files[1].index), "priority rejected on retry");
    shoal_session_destroy(session, 3500);
    session = shoal_session_create((root / "state").c_str(), 0, "Shoal-test");
    shoal_status status{};
    until([&] {
        shoal_poll(session); shoal_list(session, &status, 1);
        return status.next_file == wanted[1] && shoal_files(session, id, files, 8) == 3 && files[1].priority == 7;
    }, "priority lost on restart");

    auto relocated = root / "moved";
    fs::create_directories(relocated / "Season");
    for (int n = 0; n < 2; ++n) fs::copy_file(seed_folder / files[n].path, relocated / files[n].path);
    require(shoal_recheck_folder(session, id, relocated.c_str(), err, sizeof err) == 0, err);
    until([&] {
        shoal_poll(session); shoal_list(session, &status, 1);
        return fs::path(status.save_path) == relocated && status.total_wanted_done == 2 * int64_t(episode.size()) &&
            status.next_file == -1;
    }, "relocated files or automatic priority restoration");
    require(shoal_take_download_completions(session, id) == 0, "relocation reported a download");
    require(fs::exists(dest / files[0].path), "relocation removed existing files");
    shoal_files(session, id, files, 8);
    require(files[1].priority == 4, "finished priority not restored");

    lt::settings_pack settings;
    settings.set_str(lt::settings_pack::listen_interfaces, "127.0.0.1:0");
    settings.set_bool(lt::settings_pack::enable_dht, false);
    settings.set_bool(lt::settings_pack::enable_upnp, false);
    settings.set_bool(lt::settings_pack::enable_natpmp, false);
    lt::session seed(settings);
    auto params = lt::load_torrent_file(torrent.string());
    params.save_path = seed_folder.string();
    auto handle = seed.add_torrent(std::move(params));
    until([&] { return seed.listen_port() != 0 && handle.status().is_seeding; }, "local seed unavailable");
    auto magnet = lt::make_magnet_uri(handle) + "&x.pe=127.0.0.1:" + std::to_string(seed.listen_port());
    auto magnet_dest = root / "magnet";
    fs::create_directories(magnet_dest / "Season");
    shoal_session_destroy(session, 3000);
    session = shoal_session_create((root / "magnet-state").c_str(), 0, "Shoal-test");
    require(shoal_prepare(session, 20, magnet.c_str(), true, err, sizeof err) == 0, err);
    until([&] { return shoal_manifest(session, 20, files, 8, err, sizeof err) == 3; }, "magnet metadata");
    require(shoal_list(session, nullptr, 0) == 0 && handle.status().all_time_upload == 0, "payload during review");
    shoal_cancel_review(session, 20);
    require(shoal_manifest(session, 20, files, 8, err, sizeof err) < 0, "cancelled draft survived");
    require(shoal_prepare(session, 21, magnet.c_str(), true, err, sizeof err) == 0, err);
    shoal_cancel_review(session, 20);
    until([&] { return shoal_manifest(session, 21, files, 8, err, sizeof err) == 3; }, "new draft cancelled");
    std::ofstream(magnet_dest / files[1].path, std::ios::binary) << damaged;
    require(shoal_start_selected(session, 21, magnet_dest.c_str(), wanted + 1, 1, id, err, sizeof err) == 0, err);
    until([&] {
        shoal_poll(session); shoal_list(session, &status, 1);
        return status.total_wanted == int64_t(episode.size()) && status.total_wanted_done == status.total_wanted;
    }, "selected episode not repaired from loopback seed");
    until([&] {
        shoal_poll(session); shoal_list(session, &status, 1);
        return shoal_take_download_completions(session, id) == 1;
    }, "missing network completion");
    shoal_poll(session); shoal_list(session, &status, 1);
    require(shoal_take_download_completions(session, id) == 0, "duplicate completion");
    std::ifstream repaired(magnet_dest / files[1].path, std::ios::binary);
    require(std::string(std::istreambuf_iterator<char>(repaired), {}) == episode, "repaired contents differ");
    require(status.all_time_download < int64_t(episode.size()), "verified prefix was downloaded again");
    shoal_session_destroy(session, 3000);
    session = shoal_session_create((root / "magnet-state").c_str(), 0, "Shoal-test");
    until([&] {
        shoal_poll(session);
        return shoal_list(session, &status, 1) == 1 &&
            (status.state == SHOAL_STATE_FINISHED || status.state == SHOAL_STATE_SEEDING);
    }, "completed transfer not restored");
    require(shoal_take_download_completions(session, id) == 0, "restart replayed completion");
    shoal_session_destroy(session, 3000);
    session = shoal_session_create((root / "import-state").c_str(), 0, "Shoal-test");
    require(shoal_import_existing(session, torrent.c_str(), seed_folder.c_str(), id, err, sizeof err) == 0, err);
    until([&] {
        shoal_poll(session);
        return shoal_list(session, &status, 1) == 1 && status.paused &&
            status.total_wanted_done == int64_t(3 * episode.size());
    }, "import failed to verify and pause");
    require(shoal_take_download_completions(session, id) == 0, "import reported a download");
    require(status.all_time_download == 0 && status.all_time_upload == 0, "import exchanged payload");
    require(shoal_import_existing(session, torrent.c_str(), seed_folder.c_str(), id, err, sizeof err) < 0, "duplicate import");
    shoal_session_destroy(session, 3000);
    session = shoal_session_create((root / "damaged-import-state").c_str(), 0, "Shoal-test");
    std::ofstream(seed_folder / files[1].path, std::ios::binary) << damaged;
    require(shoal_import_existing(session, torrent.c_str(), seed_folder.c_str(), id, err, sizeof err) == 0, err);
    until([&] {
        shoal_poll(session);
        return shoal_list(session, &status, 1) == 1 && status.paused && status.total_wanted_done > 0 &&
            status.total_wanted_done < int64_t(3 * episode.size());
    }, "same-size damaged import reported complete or active");
    shoal_session_destroy(session, 3000);
    std::cout << "PASS: one download completion, silent restore/import, draft, cancel/retry, selected files, priorities, restart, relocation, magnet and hash repair\n";
    return 0;
} catch (std::exception const &e) { std::cerr << e.what() << "\n"; return 1; }
