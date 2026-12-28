// Compile the engine directly so the tests can inspect both libtorrent sessions
// without adding inspection endpoints to Shoal's public API.
#include "../Engine/shoal_core.cpp"
#include <iostream>
#include <stdexcept>

#define CHECK(x) do { if (!(x)) throw std::runtime_error(std::string(#x) + " at " + std::to_string(__LINE__)); } while (0)

namespace {
std::string b(std::string const& s) { return std::to_string(s.size()) + ":" + s; }

// Tiny inert torrents, no trackers or executable data.
std::string fixture(fs::path dir, std::string name, std::vector<std::string> paths) {
    std::string entries;
    for (auto const& path : paths) {
        entries += "d6:lengthi4096e4:pathl";
        for (auto const& part : fs::path(path)) entries += b(part.string());
        entries += "ee";
    }
    std::string encoded = "d4:infod5:filesl" + entries + "e4:name" + b(name)
        + "12:piece lengthi16384e6:pieces20:012345678901234567897:privatei1eee";
    auto path = dir / "example.torrent";
    std::ofstream(path, std::ios::binary) << encoded;
    return path.string();
}

void check_session(shoal_session *s) {
    CHECK(s && s->ses->is_paused());
    using sp = lt::settings_pack;
    CHECK(s->ses->get_settings().get_str(sp::outgoing_interfaces) == "127.0.0.1");
    CHECK(!s->ses->get_settings().get_bool(sp::enable_dht));
    CHECK(!shoal_session_suspended(s->dir.c_str(), 54871, "test", 1) && errno == EBUSY);
    auto list = s->dir / "filter.txt";
    std::ofstream(list) << "example:192.0.2.4-192.0.2.8\n";
    CHECK(shoal_set_ip_filter(s, list.c_str()) == 1);
    shoal_set_encryption(s, true);
    char error[512]{};
    CHECK(shoal_prepare(s, 1, "magnet:?xt=urn:btih:0123456789012345678901234567890123456789", true,
                        error, sizeof error) == 0);
    auto &draft = *s->draft->metadata_session;
    CHECK(draft.is_paused());
    auto settings = draft.get_settings();
    CHECK(settings.get_str(sp::outgoing_interfaces) == "127.0.0.1");
    CHECK(settings.get_str(sp::listen_interfaces) == "127.0.0.1:0");
    CHECK(!settings.get_bool(sp::enable_dht) && !settings.get_bool(sp::enable_lsd));
    CHECK(settings.get_int(sp::out_enc_policy) == sp::pe_forced);
    std::ofstream(list) << "empty replacement\n";
    CHECK(shoal_set_ip_filter(s, list.c_str()) == 0);
    auto address = lt::make_address("192.0.2.5");
    CHECK(draft.get_ip_filter().access(address) & lt::ip_filter::blocked);
    CHECK(s->ses->get_ip_filter().access(address) & lt::ip_filter::blocked);
    shoal_set_ip_filter(s, nullptr);
    CHECK(!draft.get_ip_filter().access(address));
    shoal_set_encryption(s, false);
    CHECK(draft.get_settings().get_int(sp::out_enc_policy) == sp::pe_enabled);
    shoal_bind_interface(s, "127.0.0.1");
    shoal_pause_all(s, false);
    CHECK(!draft.is_paused() && !s->ses->is_paused());
    shoal_pause_all(s, true);
    CHECK(draft.is_paused() && s->ses->is_paused());
    shoal_cancel_review(s, 1);
    CHECK(!s->draft);
    std::cout << "PASS startup, lock, magnet routing, encryption, filter replacement, hold and resume\n";
}

void check_files(shoal_session *s) {
    char error[512]{}, id[65]{};
    int token = 1;
    auto review = [&](std::string name, std::vector<std::string> paths, int trust, int reason) {
        auto file = fixture(s->dir, name, paths);
        ++token;
        CHECK(shoal_prepare(s, token, file.c_str(), false, error, sizeof error) == 0);
        shoal_cancel_review(s, token - 1);
        CHECK(shoal_manifest(s, token, nullptr, 0, error, sizeof error) == int(paths.size()));
        shoal_contents result{};
        CHECK(shoal_review_contents(s, token, &result, error, sizeof error) == 0);
        CHECK(result.trust == trust && result.reason == reason);
        auto label = trust == SHOAL_TRUST_OK ? "ok-" : "flag-";
        fs::copy_file(file, s->dir / (label + std::to_string(token) + ".torrent"));
        return std::string(result.detail);
    };
    review("Release", {"Shoal.dmg", "Notes.txt"}, SHOAL_TRUST_OK, SHOAL_REASON_NONE);
    review("Editor", {"Editor.app/Contents/MacOS/Editor"}, SHOAL_TRUST_OK, SHOAL_REASON_NONE);
    review("Editor", {"Editor.app/Contents/Resources/Intro.mp4"}, SHOAL_TRUST_OK, SHOAL_REASON_NONE);
    review("Reels", {"One.MP4", "One.srt"}, SHOAL_TRUST_OK, SHOAL_REASON_NONE);
    review("Demo.1080p", {"One.zip"}, SHOAL_TRUST_WARNING, SHOAL_REASON_ARCHIVED_VIDEO);
    review("Demo.1080p", {"One.txt"}, SHOAL_TRUST_BLOCKED, SHOAL_REASON_NO_VIDEO);
    review("Demo", {"One.LNK"}, SHOAL_TRUST_BLOCKED, SHOAL_REASON_SHORTCUT);
    for (auto path : {"One.MP4.COMMAND", "One.mkv.exe", "One.mp3.pkg", "One.mov.dmg", "One.mkv.sh"})
        review("Demo", {path}, SHOAL_TRUST_BLOCKED, SHOAL_REASON_DISGUISED_PROGRAM);
    auto detail = review("Demo", {"One.mov.app/Contents/MacOS/One"}, SHOAL_TRUST_BLOCKED, SHOAL_REASON_DISGUISED_PROGRAM);
    CHECK(detail == "Demo/One.mov.app");
    int selected = 0;
    CHECK(shoal_start_selected(s, token, s->dir.c_str(), &selected, 1, id, error, sizeof error) == 0);
    shoal_resume(s, id);
    CHECK(s->trust.at(id).state == SHOAL_TRUST_BLOCKED);
    auto status = s->find(id).status();
    CHECK(status.flags & lt::torrent_flags::paused);
    CHECK(status.flags & lt::torrent_flags::upload_mode);
    CHECK(status.total_payload_download == 0);
    review("Set", {"Part 1.txt", "Part 2.txt"}, SHOAL_TRUST_OK, SHOAL_REASON_NONE);
    selected = 2;
    CHECK(shoal_start_selected(s, token, s->dir.c_str(), &selected, 1, id, error, sizeof error) < 0);
    selected = 1;
    CHECK(shoal_start_selected(s, token, s->dir.c_str(), &selected, 1, id, error, sizeof error) == 0);
    auto priorities = s->find(id).get_file_priorities();
    CHECK(priorities.size() == 2 && priorities[0] == lt::dont_download && priorities[1] == lt::default_priority);
    CHECK(!s->draft);
    std::cout << "PASS contents checks, blocked payload, review tokens and selected files\n";
}
void check_playback(shoal_session *s) {
    // The video starts 4096 bytes into piece 0, so the verified 8 MiB
    // prefix needs pieces 0 through 32 inclusive. Piece 33 is not part of it.
    auto file = s->dir / "preview.torrent";
    auto info = "d4:infod5:filesld6:lengthi4096e4:pathl9:Cover.jpgeed6:lengthi12582912e4:pathl8:Clip.mp4eee"
                "4:name7:Preview12:piece lengthi262144e6:pieces" + b(std::string(49 * 20, 'p')) + "7:privatei1eee";
    std::ofstream(file, std::ios::binary) << info;
    char error[512]{}, id[65]{};
    int selected = 1;
    CHECK(shoal_prepare(s, 100, file.c_str(), false, error, sizeof error) == 0);
    CHECK(shoal_start_selected(s, 100, s->dir.c_str(), &selected, 1, id, error, sizeof error) == 0);
    auto h = s->find(id);
    auto wait = [&](auto ready) {
        for (int i = 0; i < 250; ++i) {
            shoal_poll(s);
            if (ready()) return;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        CHECK(ready());
    };
    wait([&] { return h.status({}).state == lt::torrent_status::downloading; });
    CHECK(!shoal_download_next(s, id, 0));
    CHECK(shoal_download_next(s, id, 1));
    auto boosted = [&] {
        return h.file_priority(lt::file_index_t(1)) == shoal_session::next_priority
            && h.piece_priority(lt::piece_index_t(0)) == lt::top_priority
            && h.piece_priority(lt::piece_index_t(32)) == lt::top_priority
            && h.piece_priority(lt::piece_index_t(33)) == shoal_session::next_priority;
    };
    wait(boosted);
    shoal_set_file_priority(s, id, 0, 4);
    wait([&] { return h.file_priority(lt::file_index_t(0)) == lt::default_priority && boosted(); });
    CHECK(shoal_download_next(s, id, -1));
    wait([&] { return h.piece_priority(lt::piece_index_t(32)) == lt::default_priority; });
    CHECK(!s->next.count(id) && !fs::exists(s->boost_path(id)));
    std::cout << "PASS playback prefix, changed selection, cancellation and restored priorities\n";
}
}

int main(int argc, char **argv) {
    if (argc != 2) return 2;
    auto s = shoal_session_suspended(argv[1], 54870, "test", 1);
    try {
        check_session(s);
        check_files(s);
        check_playback(s);
        shoal_session_destroy(s, 2000);
        return 0;
    } catch (std::exception const& error) {
        std::cerr << error.what() << "\n";
        shoal_session_destroy(s, 2000);
        return 1;
    }
}
