// Shoal engine: a small C API over libtorrent-rasterbar.
// Every function must be called from one thread (the engine queue in Engine.swift).
#ifndef SHOAL_CORE_H
#define SHOAL_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct shoal_session shoal_session;

typedef enum {
    SHOAL_STATE_CHECKING = 0,       // checking files or resume data
    SHOAL_STATE_METADATA = 1,       // magnet link, waiting for the file list
    SHOAL_STATE_DOWNLOADING = 2,
    SHOAL_STATE_FINISHED = 3,       // selected files done, not sharing
    SHOAL_STATE_SEEDING = 4,
} shoal_state;

typedef enum {
    SHOAL_TRUST_PENDING = 0,        // no file list yet
    SHOAL_TRUST_OK = 1,
    SHOAL_TRUST_WARNING = 2,        // allowed, but worth a look
    SHOAL_TRUST_BLOCKED = 3,        // stopped before any payload was requested
} shoal_trust;

typedef enum {
    SHOAL_REASON_NONE = 0,
    SHOAL_REASON_DISGUISED_PROGRAM = 1,   // e.g. movie.mp4.exe, or a program inside a "video" torrent
    SHOAL_REASON_NO_VIDEO = 2,            // named like a video, holds no video
    SHOAL_REASON_ARCHIVED_VIDEO = 3,      // named like a video, holds an archive (warning)
    SHOAL_REASON_SHORTCUT = 4,            // Windows shortcut (.lnk) files
} shoal_reason;

typedef struct {
    char id[65];               // info-hash hex (v1, or truncated v2 when there is no v1)
    char name[512];
    char save_path[1024];
    char error[256];           // empty when fine
    char trust_detail[256];    // offending file name, if any
    int state;                 // shoal_state
    int trust;                 // shoal_trust
    int reason;                // shoal_reason
    bool paused;
    bool has_metadata;
    bool sequential;
    bool queued;
    bool rate_limited;
    bool storage_missing;
    int disk_issue;
    int next_file;
    bool gated;                // payload held back until the contents check passes
    float progress;            // 0...1 of wanted bytes
    int64_t total_wanted;
    int64_t total_wanted_done;
    int64_t total_size;
    int64_t all_time_upload;
    int64_t all_time_download;
    int download_rate;         // payload bytes/s
    int upload_rate;
    int num_peers;
    int num_seeds;
    int swarm_seeds;           // from trackers/DHT scrape, -1 if unknown
    int swarm_peers;
    int64_t added_time;        // unix seconds
    int64_t completed_time;
    int queue_position;
} shoal_status;

typedef struct {
    int index;
    int64_t verified_prefix;  // capped at the playback buffer target
    char path[4096];
    int64_t size;
    int64_t done;
    int priority;              // 0 = skip, 4 = normal, 7 = top
} shoal_file;

enum { SHOAL_DISK_OK, SHOAL_DISK_UNAVAILABLE, SHOAL_DISK_MISSING_FILES, SHOAL_DISK_FULL,
       SHOAL_DISK_PERMISSION, SHOAL_DISK_FILES_LIMIT };
// profile: 0 = Halo (light), 1 = Orbit, 2 = Nova. loopback keeps all traffic on 127.0.0.1 (tests).
// Returns NULL with errno set; EBUSY means another process holds state_dir.
shoal_session *shoal_session_open(const char *state_dir, int port, const char *agent, int profile, bool loopback);
// Start offline until the app has installed its network rules and resumed the session.
shoal_session *shoal_session_suspended(const char *state_dir, int port, const char *agent, int profile);
void shoal_set_profile(shoal_session *s, int profile);
int shoal_mapped_port(shoal_session *s);
// True when the bundled libtorrent tries TCP before uTP for this session.
bool shoal_tcp_first(shoal_session *s);
// Connection and open-file limits chosen for the profile and the process descriptor limit.
int shoal_connection_limit(shoal_session *s);
int shoal_file_limit(shoal_session *s);

// Creates a session. state_dir holds resume data and the session state; it is created if missing.
shoal_session *shoal_session_create(const char *state_dir, int listen_port, const char *user_agent);
// Saves resume data for every torrent (waits up to timeout_ms), saves the session state, frees it.
void shoal_session_destroy(shoal_session *s, int timeout_ms);

// Returns 0 on success and writes the id. On failure returns -1 and writes a message to err.
int shoal_add_magnet(shoal_session *s, const char *uri, const char *save_path, char out_id[65], char *err, size_t err_len);
int shoal_add_torrent_file(shoal_session *s, const char *path, const char *save_path, char out_id[65], char *err, size_t err_len);

// Check and keep a completed local download stopped after verifying its pieces.
int shoal_import_existing(shoal_session *s, const char *path, const char *folder, char id[65], char *err, size_t len);

typedef struct {
    char name[512];
    char detail[256];
    int trust;
    int reason;
} shoal_contents;

// One private metadata review at a time. Tokens protect a newer review from stale callbacks.
int shoal_prepare(shoal_session *s, uint64_t token, const char *source, bool magnet, char *err, size_t len);
int shoal_manifest(shoal_session *s, uint64_t token, shoal_file *out, int max, char *err, size_t len);
int shoal_review_contents(shoal_session *s, uint64_t token, shoal_contents *out, char *err, size_t len);
int shoal_start_selected(shoal_session *s, uint64_t token, const char *folder, const int *files, int count, char id[65], char *err, size_t len);
void shoal_cancel_review(shoal_session *s, uint64_t token);
int shoal_recheck_folder(shoal_session *s, const char *id, const char *folder, char *err, size_t len);
bool shoal_download_next(shoal_session *s, const char *id, int file);

// Pumps libtorrent alerts and refreshes cached status. Call about once a second.
void shoal_poll(shoal_session *s);
unsigned shoal_take_download_completions(shoal_session *s, const char *id);
// Copies up to max statuses into out and returns how many torrents exist.
int shoal_list(shoal_session *s, shoal_status *out, int max);
// Copies up to max files of one torrent; returns the file count, or -1 if unknown.
int shoal_files(shoal_session *s, const char *id, shoal_file *out, int max);

void shoal_pause(shoal_session *s, const char *id);
void shoal_move_to_front(shoal_session *s, const char *id);
void shoal_refresh_peers(shoal_session *s, const char *id);
void shoal_resume(shoal_session *s, const char *id);
void shoal_remove(shoal_session *s, const char *id, bool delete_files);
void shoal_set_file_priority(shoal_session *s, const char *id, int file_index, int priority);
void shoal_set_sequential(shoal_session *s, const char *id, bool on);
// Releases a blocked torrent the user chose to download anyway.
void shoal_override_trust(shoal_session *s, const char *id);
// Bytes per second; 0 means unlimited.
void shoal_set_rate_limits(shoal_session *s, int download, int upload);
void shoal_pause_all(shoal_session *s, bool paused);
// Moves a transfer's files to folder (created if missing) and keeps sharing from there.
int shoal_move_storage(shoal_session *s, const char *id, const char *folder, char *err, size_t len);
// Accept only encrypted peer connections (true) or prefer them but allow plain ones (false).
void shoal_set_encryption(shoal_session *s, bool required);
// Sends all traffic through one network device (e.g. "utun4"); NULL or "" uses every interface.
void shoal_bind_interface(shoal_session *s, const char *interface_name);
// Loads a P2P or eMule DAT blocklist; returns the number of blocked ranges, -1 if unreadable.
// NULL or "" clears the filter.
int shoal_set_ip_filter(shoal_session *s, const char *path);
const char *shoal_version(void);

#ifdef __cplusplus
}
#endif
#endif
