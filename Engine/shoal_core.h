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
    char path[1024];
    int64_t size;
    int64_t done;
    int priority;              // 0 = skip, 4 = normal, 7 = top
} shoal_file;

// Creates a session. state_dir holds resume data and the session state; it is created if missing.
shoal_session *shoal_session_create(const char *state_dir, int listen_port, const char *user_agent);
// Saves resume data for every torrent (waits up to timeout_ms), saves the session state, frees it.
void shoal_session_destroy(shoal_session *s, int timeout_ms);

// Returns 0 on success and writes the id. On failure returns -1 and writes a message to err.
int shoal_add_magnet(shoal_session *s, const char *uri, const char *save_path, char out_id[65], char *err, size_t err_len);
int shoal_add_torrent_file(shoal_session *s, const char *path, const char *save_path, char out_id[65], char *err, size_t err_len);

// Pumps libtorrent alerts and refreshes cached status. Call about once a second.
void shoal_poll(shoal_session *s);
// Copies up to max statuses into out and returns how many torrents exist.
int shoal_list(shoal_session *s, shoal_status *out, int max);
// Copies up to max files of one torrent; returns the file count, or -1 if unknown.
int shoal_files(shoal_session *s, const char *id, shoal_file *out, int max);

void shoal_pause(shoal_session *s, const char *id);
void shoal_resume(shoal_session *s, const char *id);
void shoal_remove(shoal_session *s, const char *id, bool delete_files);
void shoal_set_file_priority(shoal_session *s, const char *id, int file_index, int priority);
void shoal_set_sequential(shoal_session *s, const char *id, bool on);
// Releases a blocked torrent the user chose to download anyway.
void shoal_override_trust(shoal_session *s, const char *id);
// Bytes per second; 0 means unlimited.
void shoal_set_rate_limits(shoal_session *s, int download, int upload);
void shoal_pause_all(shoal_session *s, bool paused);
const char *shoal_version(void);

#ifdef __cplusplus
}
#endif
#endif
