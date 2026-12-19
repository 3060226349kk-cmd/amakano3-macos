// AmakanoApp.mm — Native arm64 macOS shell (ANGLE Metal + CoreAudio DefaultOutput) for 甜蜜女友3.
//
// Strictly follows galgame-mac-port & verifying-game-ports conventions:
//   1. Native arm64 Mach-O entry point (no shell wrapper);
//   2. True Metal rendering via Google ANGLE (`ANGLE_DEFAULT_PLATFORM=metal` +
//      explicit `EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE` on `CAMetalLayer`);
//   3. Default 60 FPS lock on >65Hz ProMotion displays (`CADisplayLink` 60Hz
//      preferred range + `CLOCK_UPTIME_RAW`/`mach_wait_until` 16.6667ms pacer),
//      hardware `eglSwapInterval(1)` on 60Hz displays (never halved to 30 FPS);
//   4. Retina 2x physical-pixel backing (`NSHighResolutionCapable = true`),
//      1:1 logical point mouse mapping, bidirectional usable-screen window fit,
//      Notch fullscreen top safe-area deduction with bottom-up GL Y conversion,
//      4K logical stage preserved under 1080p lightweight render backing, and
//      sRGB color space preservation;
//   5. Full Simplified Chinese menu bar (`甜蜜女友3` / `编辑` / `显示` / `窗口`),
//      unique `⌃⌘F` fullscreen entry, `⌘V` paste in dialogs, physical `keyCode`
//      local event monitor preventing Chinese IME key swallowing, mutex-queued
//      frame-boundary lossless PNG screenshots (`⌘S`), and native UTF-8/CP932
//      manual viewer;
//   6. Read-only zero-copy asset mounting (`Amakano3.pfs` + `.000..097` +
//      `Amakano3_chs.xp3`), isolated `~/Library/Application Support/Amakano3/`
//      (`AMAKANO3_HOME` override for isolated QA), automatic atomic timestamped
//      ZIP backups (`ditto -c -k` -> `.tmp` -> `rename`) before any import/unlock,
//      `g.script`-only whitelist Full-CG unlock, and clean exit `saveconv` flush;
//   7. Opt-in windowless, zero-focus, zero-audio offscreen Metal EGL Pbuffer QA
//      driver (`AMAKANO3_QA_OFFSCREEN=1` / `--headless-qa`) requiring isolated
//      `AMAKANO3_HOME`.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <spawn.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <unistd.h>

#include "audio/audio.h"
#include "audio/audio_channels.h"
#include "config/ini.h"
#include "core/engine_context.h"
#include "log/logger.h"
#include "pack/pack_manager.h"
#include "render/compositor.h"
#include "script/asb_parser.h"
#include "script/dialog_request.h"
#include "script/lua_engine.h"
#include "util/encoding.h"
#include "util/save_storage.h"
#include "util/snapshot_image.h"

#include <algorithm>
#include <cerrno>
#include <charconv>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <deque>
#include <filesystem>
#include <fstream>
#include <limits>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <vector>

extern char **environ;

#ifndef EGL_PLATFORM_ANGLE_ANGLE
#define EGL_PLATFORM_ANGLE_ANGLE 0x3202
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_ANGLE 0x3203
#endif
#ifndef EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE 0x3489
#endif

namespace fs = std::filesystem;

@class AmakanoAppController;

namespace {

constexpr int kKeyTap = 1;
constexpr NSString *kPrefGameDir = @"Amakano3GameDirectory";
constexpr NSString *kPrefLimit60 = @"Amakano3Limit60FPS";
constexpr NSString *kPrefStageMode = @"Amakano3StageMode"; // 0 = 4K (3840x2160), 1 = 1080p render (1920x1080)

bool EnvTruthy(const char *name) {
    const char *v = std::getenv(name);
    return v && v[0] != '\0' && std::strcmp(v, "0") != 0;
}

std::string DefaultGameDirectory() {
    if (const char *home = std::getenv("HOME"); home && home[0]) {
        return std::string(home) + "/Projects/Gal/《甜蜜女友》/Amakano3/game";
    }
    return {};
}

fs::path RealPlayerAppHome() {
    NSString *appSup = [NSSearchPathForDirectoriesInDomains(
        NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
    if (appSup.length == 0) {
        appSup = [@"~/Library/Application Support" stringByExpandingTildeInPath];
    }
    NSString *homeNs = [appSup stringByAppendingPathComponent:@"Amakano3"];
    return fs::path([homeNs fileSystemRepresentation]);
}

bool PathEqualsOrInside(const fs::path &candidate, const fs::path &protected_root) {
    if (candidate.empty() || protected_root.empty()) return false;
    std::error_code ec1, ec2;
    const fs::path c = fs::weakly_canonical(candidate, ec1);
    const fs::path r = fs::weakly_canonical(protected_root, ec2);
    const std::string cs = (ec1 ? candidate.lexically_normal() : c).string();
    const std::string rs = (ec2 ? protected_root.lexically_normal() : r).string();
    if (cs == rs) return true;
    return cs.size() > rs.size() && cs.compare(0, rs.size(), rs) == 0 && cs[rs.size()] == '/';
}

BOOL g_dialog_open = NO;
BOOL g_host_suspended = NO;
volatile sig_atomic_t g_qa_sigterm_received = 0;

void HandleQaTerminationSignal(int) {
    g_qa_sigterm_received = 1;
}

std::mutex g_log_mutex;
FILE *g_log_file = nullptr;

void WriteLogLine(int level, const std::string &msg) {
    std::lock_guard<std::mutex> lk(g_log_mutex);
    if (!g_log_file) return;
    const char *tag = (level >= artc::kLogError) ? "ERR" :
                      (level >= artc::kLogWarn)  ? "WRN" :
                      (level >= artc::kLogInfo)  ? "INF" : "DBG";
    auto now = std::chrono::system_clock::now();
    std::time_t tt = std::chrono::system_clock::to_time_t(now);
    struct tm tmv{};
    localtime_r(&tt, &tmv);
    char ts[32]{};
    std::strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmv);
    std::fprintf(g_log_file, "[%s][%s] %s\n", ts, tag, msg.c_str());
    std::fflush(g_log_file);
}

NSString *AppDisplayName() {
    NSBundle *b = [NSBundle mainBundle];
    NSString *name = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (![name isKindOfClass:[NSString class]] || name.length == 0)
        name = [b objectForInfoDictionaryKey:@"CFBundleName"];
    if (![name isKindOfClass:[NSString class]] || name.length == 0)
        name = @"甜蜜女友3";
    return name;
}

std::string TimestampCompact() {
    std::time_t tt = std::time(nullptr);
    struct tm tmv{};
    localtime_r(&tt, &tmv);
    char buf[32]{};
    std::strftime(buf, sizeof(buf), "%Y%m%d-%H%M%S", &tmv);
    return buf;
}

void WaitUntilUptimeNs(uint64_t target_ns) {
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (target_ns <= now_ns) return;
    static int s_kq = -1;
    if (s_kq < 0) {
        s_kq = ::kqueue();
        if (s_kq >= 0) (void)::fcntl(s_kq, F_SETFD, FD_CLOEXEC);
    }
    constexpr uint64_t kTailSpinNs = 250000ULL;
    const uint64_t delta_ns = target_ns - now_ns;
    if (s_kq >= 0 && delta_ns > kTailSpinNs) {
        struct kevent kev{};
        EV_SET(&kev, 1, EVFILT_TIMER, EV_ADD | EV_ENABLE | EV_ONESHOT,
               NOTE_NSECONDS | NOTE_CRITICAL,
               static_cast<intptr_t>(delta_ns - kTailSpinNs), nullptr);
        struct kevent out{};
        struct timespec timeout{0, static_cast<long>(std::min<uint64_t>(999999999ULL, delta_ns + 5000000ULL))};
        (void)::kevent(s_kq, &kev, 1, &out, 1, &timeout);
    }
    while (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < target_ns) {
#if defined(__aarch64__)
        __builtin_arm_yield();
#endif
    }
}

class FramePacer60 {
public:
    void Pace(bool limit60_enabled, int screen_max_fps) {
        if (!limit60_enabled || screen_max_fps <= 65) {
            last_end_ns_ = 0;
            return;
        }
        constexpr uint64_t kPeriod60Ns = 16666667ULL;
        uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        const uint64_t target_ns = (last_end_ns_ > 0) ? (last_end_ns_ + kPeriod60Ns) : 0;
        if (target_ns > now_ns + 200000ULL && (target_ns - now_ns) < 17500000ULL) {
            WaitUntilUptimeNs(target_ns);
            now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        }
        if (target_ns > 0 && now_ns >= target_ns && (now_ns - target_ns) < 2500000ULL) {
            last_end_ns_ = target_ns;
        } else {
            last_end_ns_ = now_ns;
        }
    }
    void Reset() { last_end_ns_ = 0; }

private:
    uint64_t last_end_ns_ = 0;
};

CGFloat QueryScreenNotchTopPoints(NSScreen *screen) {
    if (!screen) return 0.0;
    static CGDirectDisplayID s_cached_id = 0;
    static int s_cached_h = 0;
    static CGFloat s_cached_notch = 0.0;

    NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
    const CGDirectDisplayID did = num ? static_cast<CGDirectDisplayID>(num.unsignedIntValue) : 0;
    const int sh = static_cast<int>(std::lround(screen.frame.size.height));

    CGFloat top = screen.safeAreaInsets.top;
    if (@available(macOS 12.0, *)) {
        top = std::max(top, screen.auxiliaryTopLeftArea.size.height);
        top = std::max(top, screen.auxiliaryTopRightArea.size.height);
    }
    if (top > 0.0) {
        s_cached_id = did;
        s_cached_h = sh;
        s_cached_notch = top;
        return top;
    }
    if (did != 0 && did == s_cached_id && sh == s_cached_h) {
        return s_cached_notch;
    }
    return 0.0;
}

bool AtomicWriteBytes(const fs::path &dst, const uint8_t *data, size_t len) {
    std::error_code ec;
    fs::create_directories(dst.parent_path(), ec);
    const std::string tmp_tpl = (dst.string() + ".tmp.XXXXXX");
    std::vector<char> tpl(tmp_tpl.begin(), tmp_tpl.end());
    tpl.push_back('\0');
    const int fd = ::mkstemp(tpl.data());
    if (fd < 0) return false;
    size_t done = 0;
    while (done < len) {
        const ssize_t n = ::write(fd, data + done, len - done);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) {
            ::close(fd);
            ::unlink(tpl.data());
            return false;
        }
        done += static_cast<size_t>(n);
    }
    if (::fsync(fd) != 0 || ::close(fd) != 0) {
        ::unlink(tpl.data());
        return false;
    }
    if (::rename(tpl.data(), dst.c_str()) != 0) {
        ::unlink(tpl.data());
        return false;
    }
    return true;
}

bool BackupSaveDirectoryZip(const fs::path &save_dir, const fs::path &backup_dir,
                            std::string &out_zip) {
    std::error_code ec;
    if (!fs::exists(save_dir, ec)) return true;
    bool any_file = false;
    for (const auto &entry : fs::directory_iterator(save_dir, ec)) {
        if (!ec && entry.is_regular_file(ec)) {
            any_file = true;
            break;
        }
    }
    if (!any_file) return true; // empty SaveData needs no zip

    fs::create_directories(backup_dir, ec);
    fs::path zip_path = backup_dir / ("SaveData-" + TimestampCompact() + ".zip");
    int suffix = 1;
    while (fs::exists(zip_path, ec)) {
        zip_path = backup_dir / ("SaveData-" + TimestampCompact() + "-" +
                                 std::to_string(suffix++) + ".zip");
    }

    const std::string src_s = save_dir.string();
    const std::string dst_s = zip_path.string();
    const std::string tmp_s = dst_s + ".tmp." + std::to_string(::getpid());
    ::unlink(tmp_s.c_str());

    const char *argv[] = {
        "/usr/bin/ditto", "-c", "-k", "--sequesterRsrc",
        src_s.c_str(), tmp_s.c_str(), nullptr
    };
    pid_t pid = 0;
    if (posix_spawn(&pid, "/usr/bin/ditto", nullptr, nullptr,
                    const_cast<char *const *>(argv), environ) != 0) {
        ::unlink(tmp_s.c_str());
        return false;
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        ::unlink(tmp_s.c_str());
        return false;
    }
    const auto zip_sz = fs::file_size(tmp_s, ec);
    if (ec || zip_sz == 0) {
        ::unlink(tmp_s.c_str());
        return false;
    }
    const int fd = ::open(tmp_s.c_str(), O_RDONLY);
    if (fd >= 0) {
        (void)::fsync(fd);
        ::close(fd);
    }
    if (::rename(tmp_s.c_str(), dst_s.c_str()) != 0) {
        ::unlink(tmp_s.c_str());
        return false;
    }
    out_zip = dst_s;
    artc::Log(artc::kLogInfo, "backup: saved SaveData snapshot -> " + out_zip);
    return true;
}

bool IsValidGameDirectory(const std::string &dir) {
    if (dir.empty()) return false;
    std::error_code ec;
    const fs::path p(dir);
    if (!fs::is_directory(p, ec)) return false;
    if (::access(dir.c_str(), R_OK | X_OK) != 0) return false;
    for (const auto &e : fs::directory_iterator(p, ec)) {
        std::error_code entry_ec;
        if (!e.is_regular_file(entry_ec) || entry_ec) continue;
        std::string ext = e.path().extension().string();
        for (char &c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (ext == ".pfs" && ::access(e.path().c_str(), R_OK) == 0) return true;
    }
    return false;
}

std::string TruncateUtf8HalfWidth(const std::string &src, int max_units) {
    if (max_units <= 0 || src.empty()) return src;
    int units = 0;
    size_t i = 0;
    const size_t n = src.size();
    while (i < n) {
        const unsigned char c = static_cast<unsigned char>(src[i]);
        size_t len = 1;
        int w = 1;
        if ((c & 0x80u) == 0) {
            len = 1;
            w = 1;
        } else if ((c & 0xE0u) == 0xC0u) {
            len = 2;
            w = 2;
        } else if ((c & 0xF0u) == 0xE0u) {
            len = 3;
            w = 2;
        } else if ((c & 0xF8u) == 0xF0u) {
            len = 4;
            w = 2;
        }
        if (i + len > n || units + w > max_units) break;
        units += w;
        i += len;
    }
    return src.substr(0, i);
}

int KeyCodeForPhysicalKey(unsigned short keyCode) {
    switch (keyCode) {
        case 53:  return 27;  // Escape -> Show/Hide MW / Close Dialog
        case 51:  return 8;   // Backspace -> Back / Exit
        case 36:              // Return -> Confirm / Advance
        case 76:  return 13;  // Keypad Enter
        case 49:  return 32;  // Space -> Show/Hide MW
        case 6:   return 90;  // Z -> Confirm / Advance
        case 7:   return 88;  // X -> Show/Hide MW / Back
        case 116: return 33;  // PageUp -> Backlog
        case 121: return 34;  // PageDown -> Advance
        case 123: return 37;  // Left
        case 124: return 39;  // Right
        case 125: return 40;  // Down
        case 126: return 38;  // Up
        case 59:              // Left Control -> Force Skip
        case 62:  return 17;  // Right Control -> Force Skip
        case 122: return 112; // F1 -> Replay Voice
        case 120: return 113; // F2 -> Auto Mode
        case 99:  return 114; // F3 -> Skip Mode
        case 118: return 115; // F4 -> Quick Save
        case 96:  return 116; // F5 -> Quick Load
        case 97:  return 117; // F6 -> Save Screen
        case 98:  return 118; // F7 -> Load Screen
        case 100: return 119; // F8 -> Backlog
        case 101: return 120; // F9 -> Config
        case 109: return 121; // F10 -> Hide MW
        case 103: return 122; // F11 -> Title Screen
        case 111: return 123; // F12
        default:  return 0;
    }
}

struct ScriptedTap {
    float x = 0, y = 0;
    long long frame = 0;
    int button = 1;
};

struct ScriptedSnapshot {
    std::string path;
    long long frame = 0;
    bool from_fbo0 = false;
};

struct QueuedDialogAnswer {
    bool accept = true;
    bool has_text = false;
    std::string text;
};

struct RecordedDialogEvent {
    bool occurred = false;
    std::string title;
    std::string message;
    std::string initial_prefill;
    int textfieldsize = 0;
    std::string submitted_raw;
    std::string result_truncated;
    bool accepted = false;
};

struct HostSession;
HostSession *g_session = nullptr;
__weak NSWindow *g_main_window = nil;

struct ScopedDialogGuard {
    BOOL prev;
    bool paused_engine = false;
    ScopedDialogGuard();
    ~ScopedDialogGuard();
};

struct HostSession {
    struct RawInput {
        bool is_key = false;
        bool is_move = false;
        int key = 0;
        bool down = false;
        float x = 0, y = 0;
    };

    std::unique_ptr<artc::EngineContext> ctx;
    std::string game_dir;
    std::string os_id = "windows";
    fs::path app_home;
    fs::path save_dir;
    fs::path backup_dir;
    fs::path log_dir;

    int stage_w = 3840, stage_h = 2160;
    int stage_mode = 0;            // 0 = 4K (3840x2160), 1 = 1080p render (1920x1080)
    int configured_stage_mode = 0;
    bool limit_60fps = true;
    bool isolated_prefs = false;   // true when AMAKANO3_HOME or QA mode is active
    bool qa_offscreen = false;     // true under AMAKANO3_QA_OFFSCREEN=1 / --headless-qa
    bool qa_fullscreen = false;
    std::string gl_renderer_str;
    double last_pacer_fps = 0.0;
    std::string last_screenshot_path;

    bool booted = false;
    bool flushed_exit = false;
    uint64_t drawn_rev = ~0ull;
    bool exit_requested = false;
    int exit_code = 0;
    long long frame_index = 0;
    long long exit_at_frame = 0;

    // Viewport geometry (updated each tick on main/GL thread)
    float pt_w = 1280, pt_h = 720;
    float fb_w = 2560, fb_h = 1440;
    float top_inset_pt = 0;

    // Mutex-protected cross-action requests queued from AppKit menu callbacks
    std::mutex mutex;
    std::deque<RawInput> events;
    bool pending_user_screenshot = false;
    bool pending_session_reload = false;
    int pending_render_mode = -1;
    bool pending_release_all_keys = false;
    bool pending_unlock_gallery = false;
    std::vector<uint8_t> pending_unlock_bowg;
    std::string pending_unlock_backup;
    int pending_win_w = 0;
    int pending_win_h = 0;
    bool pending_fit_screen = false;

    std::deque<QueuedDialogAnswer> qa_dialog_queue;
    RecordedDialogEvent last_dialog;
    double qa_scroll_accum_y = 0.0;

    std::vector<ScriptedTap> scripted_taps;
    std::vector<std::pair<long long, int>> pending_key_up;
    std::vector<ScriptedSnapshot> snapshot_list;
    FramePacer60 pacer;

    void SavePrefBool(NSString *key, BOOL val) const {
        if (isolated_prefs || qa_offscreen) return;
        [[NSUserDefaults standardUserDefaults] setBool:val forKey:key];
    }
    void SavePrefInt(NSString *key, NSInteger val) const {
        if (isolated_prefs || qa_offscreen) return;
        [[NSUserDefaults standardUserDefaults] setInteger:val forKey:key];
    }
    void SavePrefString(NSString *key, NSString *val) const {
        if (isolated_prefs || qa_offscreen || !val) return;
        [[NSUserDefaults standardUserDefaults] setObject:val forKey:key];
    }

    bool Open(const std::string &target_os_id) {
        os_id = target_os_id;
        ctx = std::make_unique<artc::EngineContext>();
        // Always preserve 3840x2160 logical stage so Amakano3_chs.xp3 coordinates
        // (e.g. title buttons at x=3172) are never clipped; 1080p mode scales only
        // the Compositor's backing render FBO!
        ctx->SetStageOverride(0, 0);
        if (!ctx->Open(game_dir, os_id, {}, save_dir.string())) {
            ctx.reset();
            return false;
        }
        if (qa_offscreen || EnvTruthy("AMAKANO3_MUTE") || EnvTruthy("ARTC_MUTE")) {
            ctx->audio().SetMasterMute(true);
        }
        stage_w = ctx->stageW();
        stage_h = ctx->stageH();
        flushed_exit = false;
        artc::Log(artc::kLogInfo, "host: opened game_dir=" + game_dir +
                                      " stage=" + std::to_string(stage_w) + "x" +
                                      std::to_string(stage_h) +
                                      " save_dir=" + save_dir.string());
        return true;
    }

    void InstallWindowBridge() {
        if (!ctx) return;
        artc::LuaEngine::WindowBridge wb;
        wb.is_fullscreen = [this]() -> bool {
            if (qa_offscreen) return qa_fullscreen;
            NSWindow *w = g_main_window;
            return w && ((w.styleMask & NSWindowStyleMaskFullScreen) != 0);
        };
        wb.set_fullscreen = [this](bool want_fs) -> bool {
            if (qa_offscreen) {
                qa_fullscreen = want_fs;
                top_inset_pt = want_fs ? 38.0f : 0.0f;
                drawn_rev = ~0ull;
                return true;
            }
            NSWindow *w = g_main_window;
            if (!w) return false;
            const bool cur = ((w.styleMask & NSWindowStyleMaskFullScreen) != 0);
            if (cur != want_fs) {
                [w toggleFullScreen:nil];
            }
            return true;
        };
        wb.minimize = [this]() {
            if (qa_offscreen) {
                if (ctx) ctx->lua().SetSystemValue("minimize", "1");
                return;
            }
            NSWindow *w = g_main_window;
            if (w && ((w.styleMask & NSWindowStyleMaskFullScreen) == 0)) {
                [w miniaturize:nil];
            }
        };
        wb.set_window_size = [this](int w, int h) -> bool {
            if (w <= 0 || h <= 0) return false;
            if (qa_offscreen) {
                if (qa_fullscreen) return false;
                const double scale = std::min({1.0, 1728.0 / double(w), 980.0 / double(h)});
                pt_w = static_cast<float>(std::floor(w * scale));
                pt_h = static_cast<float>(std::floor(h * scale));
                fb_w = pt_w * 2.0f;
                fb_h = pt_h * 2.0f;
                drawn_rev = ~0ull;
                return true;
            }
            NSWindow *win = g_main_window;
            if (win && ((win.styleMask & NSWindowStyleMaskFullScreen) != 0)) {
                [win toggleFullScreen:nil];
            }
            std::lock_guard<std::mutex> lk(mutex);
            pending_fit_screen = false;
            pending_win_w = w;
            pending_win_h = h;
            return true;
        };
        wb.get_desktop_size = [this](int *x, int *y, int *w, int *h) -> bool {
            if (qa_offscreen) {
                if (x) *x = 0;
                if (y) *y = 0;
                if (w) *w = 1728;
                if (h) *h = 1080;
                return true;
            }
            NSScreen *scr = g_main_window ? g_main_window.screen : nil;
            if (!scr) scr = [NSScreen mainScreen];
            const NSRect vf = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1728, 1080);
            if (x) *x = static_cast<int>(std::lround(vf.origin.x));
            if (y) *y = static_cast<int>(std::lround(vf.origin.y));
            if (w) *w = static_cast<int>(std::lround(vf.size.width));
            if (h) *h = static_cast<int>(std::lround(vf.size.height));
            return true;
        };
        wb.get_window_rect = [this](int *x, int *y, int *w, int *h) -> bool {
            if (qa_offscreen) {
                if (x) *x = 0;
                if (y) *y = 0;
                if (w) *w = static_cast<int>(std::lround(pt_w));
                if (h) *h = static_cast<int>(std::lround(pt_h));
                return true;
            }
            NSWindow *win = g_main_window;
            if (!win) return false;
            const NSRect cr = [win contentRectForFrameRect:win.frame];
            if (x) *x = static_cast<int>(std::lround(cr.origin.x));
            if (y) *y = static_cast<int>(std::lround(cr.origin.y));
            if (w) *w = static_cast<int>(std::lround(cr.size.width));
            if (h) *h = static_cast<int>(std::lround(cr.size.height));
            return true;
        };
        ctx->lua().SetWindowBridge(std::move(wb));
    }

    bool Boot() {
        if (!ctx || !ctx->Start(true)) return false;
        ctx->compositor().SetRenderResolution(stage_mode == 1 ? 1920 : 0,
                                              stage_mode == 1 ? 1080 : 0);
        InstallWindowBridge();
        ctx->lua().SetDialogHandler([this](artc::DialogRequest &req) -> bool {
            RequestReleaseAllKeys();
            const std::string initial = !req.text.empty() ? req.text : req.message;
            if (qa_offscreen) {
                QueuedDialogAnswer ans;
                {
                    std::lock_guard<std::mutex> lk(mutex);
                    if (!qa_dialog_queue.empty()) {
                        ans = qa_dialog_queue.front();
                        qa_dialog_queue.pop_front();
                    }
                }
                last_dialog.occurred = true;
                last_dialog.title = req.title;
                last_dialog.message = req.message;
                last_dialog.initial_prefill = initial;
                last_dialog.textfieldsize = req.textfieldsize;
                last_dialog.accepted = ans.accept;
                if (req.has_input && ans.accept) {
                    const std::string raw = ans.has_text ? ans.text : initial;
                    last_dialog.submitted_raw = raw;
                    req.text = TruncateUtf8HalfWidth(raw, req.textfieldsize);
                    last_dialog.result_truncated = req.text;
                } else {
                    last_dialog.submitted_raw.clear();
                    last_dialog.result_truncated = req.text;
                }
                req.accepted = ans.accept;
                return ans.accept;
            }

            ScopedDialogGuard guard;
            bool accepted = false;
            @autoreleasepool {
                NSAlert *alert = [[NSAlert alloc] init];
                alert.messageText = [NSString
                    stringWithUTF8String:req.title.empty() ? "提示" : req.title.c_str()];
                if (req.has_input) {
                    [alert addButtonWithTitle:@"确定"];
                    [alert addButtonWithTitle:@"取消"];
                    NSTextField *field = [[NSTextField alloc]
                        initWithFrame:NSMakeRect(0, 0, 280, 24)];
                    if (!initial.empty()) {
                        NSString *initNs = [NSString stringWithUTF8String:initial.c_str()] ?: @"";
                        field.stringValue = initNs;
                        field.placeholderString = initNs;
                    }
                    [alert setAccessoryView:field];
                    [alert layout];
                    [alert.window makeFirstResponder:field];
                    [field selectText:nil];
                    const NSModalResponse r = [alert runModal];
                    if (r == NSAlertFirstButtonReturn) {
                        accepted = true;
                        std::string s = field.stringValue ? [field.stringValue UTF8String] : "";
                        req.text = TruncateUtf8HalfWidth(s, req.textfieldsize);
                    }
                } else if (req.has_result) {
                    if (!req.message.empty()) {
                        alert.informativeText = [NSString stringWithUTF8String:req.message.c_str()] ?: @"";
                    }
                    [alert addButtonWithTitle:@"确定"];
                    [alert addButtonWithTitle:@"取消"];
                    accepted = ([alert runModal] == NSAlertFirstButtonReturn);
                } else {
                    if (!req.message.empty()) {
                        alert.informativeText = [NSString stringWithUTF8String:req.message.c_str()] ?: @"";
                    }
                    [alert addButtonWithTitle:@"确定"];
                    [alert runModal];
                    accepted = true;
                }
            }
            req.accepted = accepted;
            return accepted;
        });
        if (!ctx->BootFramework(false)) return false;
        booted = true;
        return true;
    }

    void FlushSystemDataOnExit() {
        if (flushed_exit || !booted || !ctx || !ctx->Started()) return;
        flushed_exit = true;
        ctx->lua().DoString(
            "if type(saveconv)=='function' and type(conf)=='table' and "
            "type(gscr)=='table' and type(sys)=='table' then pcall(saveconv, true) end",
            "exit-saveconv");
        (void)ctx->lua().SaveSystemData();
    }

    void Enqueue(const RawInput &ev) {
        std::lock_guard<std::mutex> lk(mutex);
        events.push_back(ev);
        if (events.size() > 512) events.pop_front();
    }

    void Pointer(float x, float y, bool move, bool down) {
        RawInput ev;
        ev.x = x;
        ev.y = y;
        ev.is_move = move;
        ev.down = down;
        ev.key = kKeyTap;
        Enqueue(ev);
    }

    void Key(int key, bool down) {
        RawInput ev;
        ev.is_key = true;
        ev.key = key;
        ev.down = down;
        Enqueue(ev);
    }

    void RequestReleaseAllKeys() {
        std::lock_guard<std::mutex> lk(mutex);
        events.clear();
        pending_release_all_keys = true;
    }

    void ReleaseAllKeysOnMainThread() {
        RequestReleaseAllKeys();
        if (ctx && ctx->Started()) {
            ctx->lua().ReleaseAllKeys();
        }
    }

    void ProcessScrollDelta(double &accum_y, double dy, bool precise) {
        if (precise) {
            accum_y += dy;
            constexpr double kTrackpadStep = 28.0;
            int steps = 0;
            while (std::fabs(accum_y) >= kTrackpadStep && steps < 8) {
                const int key = (accum_y > 0.0) ? 136 : 137;
                Key(key, true);
                Key(key, false);
                accum_y += (accum_y > 0.0) ? -kTrackpadStep : kTrackpadStep;
                ++steps;
            }
            if (steps >= 8) accum_y = 0.0;
        } else if (std::fabs(dy) >= 0.1) {
            const int key = (dy > 0.0) ? 136 : 137;
            Key(key, true);
            Key(key, false);
        }
    }

    void ComputeStageViewportPoints(float *vx_pt, float *vy_top_pt,
                                    float *vw_pt, float *vh_pt) const {
        const float safe_y = std::max(0.0f, top_inset_pt);
        const float safe_h = std::max(1.0f, pt_h - safe_y);
        const float safe_w = std::max(1.0f, pt_w);
        const float s = std::min(safe_w / float(stage_w), safe_h / float(stage_h));
        *vw_pt = float(stage_w) * s;
        *vh_pt = float(stage_h) * s;
        *vx_pt = (safe_w - *vw_pt) * 0.5f;
        *vy_top_pt = safe_y + (safe_h - *vh_pt) * 0.5f;
    }

    void MapPoint(float px, float py, float *sx, float *sy) const {
        float vx = 0, vy_top = 0, vw = 1, vh = 1;
        ComputeStageViewportPoints(&vx, &vy_top, &vw, &vh);
        *sx = (px - vx) / vw * float(stage_w);
        *sy = (py - vy_top) / vh * float(stage_h);
    }

    void StageToViewPoint(float sx, float sy, float *px, float *py) const {
        float vx = 0, vy_top = 0, vw = 1, vh = 1;
        ComputeStageViewportPoints(&vx, &vy_top, &vw, &vh);
        *px = vx + (sx / float(stage_w)) * vw;
        *py = vy_top + (sy / float(stage_h)) * vh;
    }

    bool ImportPcSavesFromDirectory(const fs::path &srcDir, size_t *out_copied,
                                    std::string *out_zip,
                                    std::vector<std::string> *out_unreadable,
                                    std::string &out_err) {
        std::error_code ec;
        if (fs::exists(srcDir, ec) && fs::exists(save_dir, ec) &&
            fs::equivalent(srcDir, save_dir, ec) && !ec) {
            out_err = "所选目录正是当前应用正在使用的 SaveData 目录，无需重复导入。";
            return false;
        }
        if (::access(srcDir.c_str(), R_OK | X_OK) != 0) {
            out_err = "无法访问所选存档目录（读取权限受限）。请在终端执行：\nsudo chmod -R a+rX \"" +
                      srcDir.string() + "\"";
            return false;
        }
        if (!fs::is_directory(srcDir, ec)) {
            out_err = "所选路径不是有效的文件夹。";
            return false;
        }

        std::vector<fs::path> readable;
        std::vector<std::string> unreadable;
        for (const auto &entry : fs::directory_iterator(srcDir, ec)) {
            std::error_code entry_ec;
            if (!entry.is_regular_file(entry_ec) || entry_ec) continue;
            std::string ext = entry.path().extension().string();
            for (char &c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
            if (ext != ".dat" && ext != ".png") continue;
            if (::access(entry.path().c_str(), R_OK) != 0) {
                unreadable.push_back(entry.path().string());
                continue;
            }
            readable.push_back(entry.path());
        }
        if (out_unreadable) *out_unreadable = unreadable;

        if (readable.empty()) {
            if (!unreadable.empty()) {
                out_err = "检测到 " + std::to_string(unreadable.size()) +
                          " 个无读取权限的存档文件。请在终端执行：\nsudo chmod -R a+rX \"" +
                          srcDir.string() + "\"";
            } else {
                out_err = "所选目录中没有 .dat 或 .png 存档文件。";
            }
            return false;
        }

        std::string zipOut;
        if (!BackupSaveDirectoryZip(save_dir, backup_dir, zipOut)) {
            out_err = "无法在 Backups/ 创建现有存档备份压缩包，未修改任何现有存档。";
            return false;
        }
        if (out_zip) *out_zip = zipOut;

        size_t copied = 0;
        bool imported_system = false;
        bool imported_saveg = false;
        for (const auto &src : readable) {
            std::ifstream in(src, std::ios::binary | std::ios::ate);
            if (!in) continue;
            const auto sz = in.tellg();
            if (sz < 0 || sz > 64 * 1024 * 1024) continue;
            std::vector<uint8_t> buf(static_cast<size_t>(sz));
            in.seekg(0);
            if (sz > 0 && !in.read(reinterpret_cast<char *>(buf.data()), sz)) continue;
            if (AtomicWriteBytes(save_dir / src.filename(), buf.data(), buf.size())) {
                ++copied;
                std::string lower = src.filename().string();
                for (char &c : lower) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
                if (lower == "system.dat") imported_system = true;
                else if (lower == "saveg.dat") imported_saveg = true;
            }
        }
        if (copied == 0) {
            out_err = "未能写入任何导入文件。";
            return false;
        }
        // Keep system.dat and saveg.dat mutually consistent after import.
        if (imported_saveg && !imported_system) {
            std::error_code rm_ec;
            fs::remove(save_dir / "system.dat", rm_ec);
        } else if (imported_system && !imported_saveg) {
            std::error_code rm_ec;
            fs::remove(save_dir / "saveg.dat", rm_ec);
        }
        if (out_copied) *out_copied = copied;

        {
            std::lock_guard<std::mutex> lk(mutex);
            pending_session_reload = true;
        }
        return true;
    }

    bool LoadUnlockGalleryBowg(std::vector<uint8_t> &bowgBytes) const {
        bowgBytes.clear();
        NSString *zipRes = [[NSBundle mainBundle] pathForResource:@"full_cg_unlock" ofType:@"zip"];
        if (zipRes.length > 0) {
            std::string tmpTpl = (fs::temp_directory_path() / "amakano3_cg_XXXXXX").string();
            std::vector<char> tpl(tmpTpl.begin(), tmpTpl.end());
            tpl.push_back('\0');
            if (char *dir = ::mkdtemp(tpl.data())) {
                const fs::path tmpDir(dir);
                const std::string zipStr = [zipRes fileSystemRepresentation];
                const std::string outDirStr = tmpDir.string();
                const char *argv[] = {
                    "/usr/bin/unzip", "-q", "-j", zipStr.c_str(), "saveg.dat",
                    "-d", outDirStr.c_str(), nullptr
                };
                pid_t pid = 0;
                if (posix_spawn(&pid, "/usr/bin/unzip", nullptr, nullptr,
                                const_cast<char *const *>(argv), environ) == 0) {
                    int st = 0;
                    (void)waitpid(pid, &st, 0);
                }
                const fs::path extracted = tmpDir / "saveg.dat";
                std::ifstream in(extracted, std::ios::binary | std::ios::ate);
                if (in && in.tellg() > 0) {
                    const auto sz = static_cast<size_t>(in.tellg());
                    bowgBytes.resize(sz);
                    in.seekg(0);
                    in.read(reinterpret_cast<char *>(bowgBytes.data()),
                            static_cast<std::streamsize>(sz));
                }
                std::error_code ec;
                fs::remove_all(tmpDir, ec);
            }
        }
        if (bowgBytes.empty()) {
            const fs::path sidecar = fs::path(game_dir) / "全CG存档" / "amakano3" / "saveg.dat";
            if (::access(sidecar.c_str(), R_OK) == 0) {
                std::ifstream in(sidecar, std::ios::binary | std::ios::ate);
                if (in && in.tellg() > 0) {
                    const auto sz = static_cast<size_t>(in.tellg());
                    bowgBytes.resize(sz);
                    in.seekg(0);
                    in.read(reinterpret_cast<char *>(bowgBytes.data()),
                            static_cast<std::streamsize>(sz));
                }
            }
        }
        return !bowgBytes.empty();
    }

    bool QueueUnlockFullCg(std::string *out_zip, std::string &out_err) {
        std::vector<uint8_t> bowgBytes;
        if (!LoadUnlockGalleryBowg(bowgBytes)) {
            out_err = "应用内置包与游戏原目录均未找到可读的 saveg.dat 解锁数据。";
            return false;
        }
        std::string zipOut;
        if (!BackupSaveDirectoryZip(save_dir, backup_dir, zipOut)) {
            out_err = "无法创建 Backups/ 时间戳备份，未改动任何存档。";
            return false;
        }
        if (out_zip) *out_zip = zipOut;
        std::lock_guard<std::mutex> lk(mutex);
        pending_unlock_bowg = std::move(bowgBytes);
        pending_unlock_backup = std::move(zipOut);
        pending_unlock_gallery = true;
        return true;
    }

    void DrainInput() {
        std::deque<RawInput> batch;
        bool release_all = false;
        {
            std::lock_guard<std::mutex> lk(mutex);
            batch.swap(events);
            release_all = pending_release_all_keys;
            pending_release_all_keys = false;
        }
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine *lua = &ctx->lua();
        if (release_all) lua->ReleaseAllKeys();
        int touch = 0;
        bool tapped = false;
        float tap_x = 0, tap_y = 0;
        for (const auto &ev : batch) {
            if (ev.is_key) {
                if (ev.down) lua->PushKeyDown(ev.key);
                else lua->PushKeyUp(ev.key);
                continue;
            }
            float sx = 0, sy = 0;
            MapPoint(ev.x, ev.y, &sx, &sy);
            if (ev.is_move) {
                lua->SetMousePoint(sx, sy);
                lua->DragMove(sx, sy);
                continue;
            }
            lua->SetMousePoint(sx, sy);
            if (ev.down) {
                lua->PushKeyDown(kKeyTap);
                touch = 1;
                lua->BeginDrag(sx, sy);
            } else {
                lua->PushKeyUp(kKeyTap);
                touch = 0;
                const bool dragging = lua->DragMoved();
                lua->EndDrag();
                if (!dragging) {
                    tapped = true;
                    tap_x = sx;
                    tap_y = sy;
                }
            }
            lua->SetTouchCount(touch);
        }
        if (tapped) lua->ClickAt(tap_x, tap_y);
    }

    void DrainQueued() {
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine &lua = ctx->lua();
        artc::AsbRunner &runner = ctx->runner();
        while (!lua.IsWaiting() && lua.HasQueuedTag()) {
            std::string name;
            std::vector<std::pair<std::string, std::string>> attrs;
            if (!lua.PopQueuedTag(&name, &attrs)) break;
            if (name == "jump" || name == "call") {
                std::string file, label;
                for (const auto &kv : attrs) {
                    if (kv.first == "file") file = kv.second;
                    else if (kv.first == "label") label = kv.second;
                }
                if (name == "call") runner.Call(file, label);
                else runner.Jump(file, label);
            } else {
                lua.DispatchTag(name, attrs, false);
            }
        }
    }

    void Step() {
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine &lua = ctx->lua();
        artc::AsbRunner &runner = ctx->runner();
        if (runner.Loaded() && !runner.Halted() && !lua.IsWaiting()) {
            const int budget = lua.SkipActive() ? 32 : 4;
            for (int i = 0; i < budget && runner.Loaded() && !runner.Halted(); ++i) {
                runner.ExecuteLine(lua);
                DrainQueued();
                if (lua.IsWaiting()) break;
            }
        } else if (!lua.IsWaiting() && lua.HasQueuedTag()) {
            DrainQueued();
        }
    }

    void PresentToDefaultFramebuffer() {
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glDisable(GL_SCISSOR_TEST);
        glDisable(GL_DEPTH_TEST);
        glDisable(GL_CULL_FACE);
        glViewport(0, 0, static_cast<GLsizei>(fb_w), static_cast<GLsizei>(fb_h));
        glClearColor(0.f, 0.f, 0.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);

        float vx_pt = 0, vy_top_pt = 0, vw_pt = 1, vh_pt = 1;
        ComputeStageViewportPoints(&vx_pt, &vy_top_pt, &vw_pt, &vh_pt);
        const float rx = (pt_w > 0.f) ? (fb_w / pt_w) : 1.f;
        const float ry = (pt_h > 0.f) ? (fb_h / pt_h) : 1.f;
        // Convert top-down AppKit view Y into bottom-up OpenGL ES viewport Y so
        // fullscreen Notch safe-area deduction pushes the stage down cleanly and
        // stays 1:1 aligned with MapPoint() mouse coordinates.
        const float bottom_y_pt = std::max(0.f, pt_h - (vy_top_pt + vh_pt));
        const GLint gl_vx = static_cast<GLint>(std::lround(vx_pt * rx));
        const GLint gl_vy = static_cast<GLint>(std::lround(bottom_y_pt * ry));
        const GLsizei gl_vw = std::max<GLsizei>(1, static_cast<GLsizei>(std::lround(vw_pt * rx)));
        const GLsizei gl_vh = std::max<GLsizei>(1, static_cast<GLsizei>(std::lround(vh_pt * ry)));
        glViewport(gl_vx, gl_vy, gl_vw, gl_vh);
        ctx->compositor().Draw();
    }

    bool SaveStagePng(const fs::path &out_path) {
        if (!ctx || !ctx->Started()) return false;
        artc::SnapshotImage img;
        std::vector<uint8_t> png;
        if (!ctx->compositor().Snapshot(img) ||
            !img.EncodePng(img.width, img.height, png)) {
            return false;
        }
        return AtomicWriteBytes(out_path, png.data(), png.size());
    }

    bool SaveDefaultFramebufferPng(const fs::path &out_path) {
        const int w = std::max(1, static_cast<int>(std::lround(fb_w)));
        const int h = std::max(1, static_cast<int>(std::lround(fb_h)));
        PresentToDefaultFramebuffer();
        artc::SnapshotImage img;
        img.width = w;
        img.height = h;
        img.rgba.resize(static_cast<size_t>(w) * static_cast<size_t>(h) * 4u);
        GLint prev_fbo = 0, prev_align = 4;
        glGetIntegerv(GL_FRAMEBUFFER_BINDING, &prev_fbo);
        glGetIntegerv(GL_PACK_ALIGNMENT, &prev_align);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
        glPixelStorei(GL_PACK_ALIGNMENT, 1);
        while (glGetError() != GL_NO_ERROR) {}
        glReadPixels(0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, img.rgba.data());
        const GLenum err = glGetError();
        glPixelStorei(GL_PACK_ALIGNMENT, prev_align);
        glBindFramebuffer(GL_FRAMEBUFFER, prev_fbo);
        if (err != GL_NO_ERROR) return false;
        const size_t stride = static_cast<size_t>(w) * 4u;
        for (int y = 0; y < h / 2; ++y) {
            std::swap_ranges(img.rgba.begin() + static_cast<size_t>(y) * stride,
                             img.rgba.begin() + static_cast<size_t>(y + 1) * stride,
                             img.rgba.begin() + static_cast<size_t>(h - 1 - y) * stride);
        }
        std::vector<uint8_t> png;
        if (!img.EncodePng(w, h, png)) return false;
        return AtomicWriteBytes(out_path, png.data(), png.size());
    }

    bool Tick(float backing_w, float backing_h, float points_w, float points_h,
              float safe_top_pt, double advance_dt_ms = 0.0) {
        const float next_fb_w = std::max(1.f, backing_w);
        const float next_fb_h = std::max(1.f, backing_h);
        const float next_pt_w = std::max(1.f, points_w);
        const float next_pt_h = std::max(1.f, points_h);
        const float next_top_inset = std::max(0.f, safe_top_pt);
        if (std::fabs(next_fb_w - fb_w) > 0.5f || std::fabs(next_fb_h - fb_h) > 0.5f ||
            std::fabs(next_pt_w - pt_w) > 0.5f || std::fabs(next_pt_h - pt_h) > 0.5f ||
            std::fabs(next_top_inset - top_inset_pt) > 0.5f) {
            drawn_rev = ~0ull;
        }
        fb_w = next_fb_w;
        fb_h = next_fb_h;
        pt_w = next_pt_w;
        pt_h = next_pt_h;
        top_inset_pt = next_top_inset;

        bool do_reload = false;
        bool do_user_shot = false;
        bool do_unlock = false;
        int next_render_mode = -1;
        std::vector<uint8_t> unlock_bowg;
        std::string unlock_backup;
        {
            std::lock_guard<std::mutex> lk(mutex);
            do_reload = pending_session_reload;
            pending_session_reload = false;
            do_user_shot = pending_user_screenshot;
            pending_user_screenshot = false;
            next_render_mode = pending_render_mode;
            pending_render_mode = -1;
            if (pending_unlock_gallery) {
                do_unlock = true;
                pending_unlock_gallery = false;
                unlock_bowg.swap(pending_unlock_bowg);
                unlock_backup.swap(pending_unlock_backup);
            }
        }

        if (next_render_mode >= 0) {
            stage_mode = next_render_mode;
            if (ctx && ctx->Started()) {
                ctx->compositor().SetRenderResolution(stage_mode == 1 ? 1920 : 0,
                                                      stage_mode == 1 ? 1080 : 0);
                drawn_rev = ~0ull;
            }
        }

        if (do_unlock && ctx && ctx->Started()) {
            std::string importErr;
            if (ctx->lua().ImportUnlockGallery(unlock_bowg, importErr)) {
                artc::Log(artc::kLogInfo, "unlock: full CG gallery imported at frame boundary");
                do_reload = true;
                if (!qa_offscreen) {
                    NSString *zipStr = unlock_backup.empty()
                        ? nil
                        : [NSString stringWithUTF8String:unlock_backup.c_str()];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        ScopedDialogGuard guard;
                        NSAlert *ok = [[NSAlert alloc] init];
                        ok.messageText = @"全 CG 与全回想已解锁";
                        ok.informativeText = zipStr
                            ? [NSString stringWithFormat:@"已导入全部鉴赏室 CG、回想与音乐解锁状态，现有进度槽与语言设置保持不变。\n原存档已备份至：\n%@", zipStr]
                            : @"已导入全部鉴赏室 CG、回想与音乐解锁状态，现有进度槽与语言设置保持不变。";
                        [ok addButtonWithTitle:@"好"];
                        [ok runModal];
                    });
                }
            } else {
                artc::Log(artc::kLogError, "unlock: failed: " + importErr);
                if (qa_offscreen) {
                    exit_code = 1;
                    exit_requested = true;
                    return false;
                }
                NSString *errNs = [NSString stringWithUTF8String:importErr.c_str()] ?: @"未知错误";
                dispatch_async(dispatch_get_main_queue(), ^{
                    ScopedDialogGuard guard;
                    NSAlert *err = [[NSAlert alloc] init];
                    err.alertStyle = NSAlertStyleCritical;
                    err.messageText = @"解锁数据校验失败";
                    err.informativeText = errNs;
                    [err addButtonWithTitle:@"好"];
                    [err runModal];
                });
            }
        }

        if (do_reload && ctx) {
            // Note: never call FlushSystemDataOnExit() here — reload follows an
            // import/unlock that just wrote a fresh system.dat on disk!
            artc::Log(artc::kLogInfo, "host: reloading session at frame boundary");
            ctx->Shutdown();
            booted = false;
            drawn_rev = ~0ull;
            if (!Open(os_id)) {
                exit_code = 1;
                exit_requested = true;
                return false;
            }
        }

        if (ctx && ctx->Started() && ctx->lua().ConsumeResetRequest()) {
            artc::Log(artc::kLogInfo, "host: script [reset] requested; re-running boot chain");
            ctx->ResetSession();
            booted = false;
            drawn_rev = ~0ull;
        }
        if (ctx && ctx->Started() && ctx->lua().ConsumeExitRequest()) {
            artc::Log(artc::kLogInfo, "host: script exit requested");
            FlushSystemDataOnExit();
            exit_requested = true;
            return false;
        }
        if (!booted && !Boot()) {
            exit_code = 1;
            exit_requested = true;
            return false;
        }

        if (advance_dt_ms > 0.0 && ctx && ctx->Started()) {
            ctx->lua().AdvanceClockMs(advance_dt_ms);
            if (ctx->audio().IsMasterMuted()) {
                ctx->audio().AdvanceMuted(advance_dt_ms);
            }
        }

        DrainInput();
        bool did_draw = false;
        if (ctx && ctx->Started()) {
            ++frame_index;
            for (auto it = pending_key_up.begin(); it != pending_key_up.end();) {
                if (it->first == frame_index) {
                    ctx->lua().PushKeyUp(it->second);
                    it = pending_key_up.erase(it);
                } else {
                    ++it;
                }
            }
            for (auto it = scripted_taps.begin(); it != scripted_taps.end();) {
                if (it->frame == frame_index) {
                    ctx->lua().SetMousePoint(1, 1);
                    ctx->lua().SetMousePoint(it->x, it->y);
                    if (it->button == 2) {
                        ctx->lua().PushKeyDown(2);
                        pending_key_up.push_back({frame_index + 3, 2});
                    } else {
                        ctx->lua().PushKeyDown(kKeyTap);
                        ctx->lua().BeginDrag(it->x, it->y);
                        ctx->lua().PushKeyUp(kKeyTap);
                        ctx->lua().EndDrag();
                        ctx->lua().SetTouchCount(0);
                        ctx->lua().ClickAt(it->x, it->y);
                    }
                    it = scripted_taps.erase(it);
                } else {
                    ++it;
                }
            }

            ctx->lua().RunEnterFrame();
            DrainQueued();
            Step();

            ctx->compositor().Update(ctx->lua().NowMs());
            const double now = ctx->lua().NowMs();
            const bool animating =
                ctx->compositor().PendingAnimationMs(now) > 0 ||
                ctx->compositor().TransitionActive() ||
                ctx->compositor().PendingTextMs(now) > 0;
            if (drawn_rev != ctx->compositor().Revision() || animating) {
                PresentToDefaultFramebuffer();
                drawn_rev = ctx->compositor().Revision();
                did_draw = true;
            }

            for (auto it = snapshot_list.begin(); it != snapshot_list.end();) {
                if (it->frame == frame_index) {
                    const bool ok = it->from_fbo0
                        ? SaveDefaultFramebufferPng(it->path)
                        : SaveStagePng(it->path);
                    if (!ok) {
                        artc::Log(artc::kLogError, "host: scripted snapshot failed: " + it->path);
                        exit_code = 1;
                        exit_requested = true;
                    } else {
                        artc::Log(artc::kLogInfo, "host: snapshot -> " + it->path);
                    }
                    it = snapshot_list.erase(it);
                } else {
                    ++it;
                }
            }

            if (do_user_shot) {
                @autoreleasepool {
                    fs::path shot_dir;
                    if (isolated_prefs || qa_offscreen) {
                        shot_dir = app_home / "Screenshots";
                    } else {
                        NSString *pics = [NSSearchPathForDirectoriesInDomains(
                            NSPicturesDirectory, NSUserDomainMask, YES) firstObject];
                        if (pics.length == 0) pics = [@"~/Pictures" stringByExpandingTildeInPath];
                        NSString *sub = [pics stringByAppendingPathComponent:AppDisplayName()];
                        shot_dir = fs::path([sub fileSystemRepresentation]);
                    }
                    const std::string stamp = TimestampCompact();
                    fs::path shot_path = shot_dir / ("Screenshot-" + stamp + ".png");
                    std::error_code shot_ec;
                    for (int suffix = 1; fs::exists(shot_path, shot_ec); ++suffix) {
                        shot_path = shot_dir / ("Screenshot-" + stamp + "-" +
                                                std::to_string(suffix) + ".png");
                    }
                    if (SaveStagePng(shot_path)) {
                        last_screenshot_path = shot_path.string();
                        artc::Log(artc::kLogInfo, "screenshot: saved " + shot_path.string());
                        if (!qa_offscreen && !ctx->audio().IsMasterMuted() &&
                            !EnvTruthy("AMAKANO3_MUTE") && !EnvTruthy("ARTC_MUTE")) {
                            NSSound *shutter = [NSSound soundNamed:@"Tink"];
                            [shutter play];
                        }
                    } else {
                        artc::Log(artc::kLogError, "screenshot: failed to save " + shot_path.string());
                    }
                }
            }

            ctx->lua().EndFrame();
            if (exit_at_frame > 0 && frame_index >= exit_at_frame) {
                FlushSystemDataOnExit();
                exit_requested = true;
            }
        }
        return did_draw;
    }
};

ScopedDialogGuard::ScopedDialogGuard() : prev(g_dialog_open) {
    g_dialog_open = YES;
    if (!prev && !g_host_suspended && g_session && g_session->ctx && g_session->ctx->Started()) {
        g_session->ctx->lua().PauseClock();
        g_session->ctx->lua().PauseAudio();
        paused_engine = true;
    }
}

ScopedDialogGuard::~ScopedDialogGuard() {
    g_dialog_open = prev;
    if (paused_engine && !g_host_suspended && g_session && g_session->ctx && g_session->ctx->Started()) {
        g_session->ctx->lua().ResumeClock();
        g_session->ctx->lua().ResumeAudio();
        g_session->pacer.Reset();
    }
}

NSString *PromptForGameDirectory(NSString *message) {
    ScopedDialogGuard guard;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"选择《甜蜜女友3》游戏资源目录";
    panel.message = message ?: @"请选择包含 Amakano3.pfs 与 Amakano3_chs.xp3 的游戏文件夹（只读挂载，不修改原文件）";
    panel.prompt = @"选择文件夹";
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = NO;
    if ([panel runModal] == NSModalResponseOK && panel.URL.path.length > 0) {
        return panel.URL.path;
    }
    return nil;
}

} // namespace

// ---------------------------------------------------------------------------
// AmakanoMetalView — CAMetalLayer + Google ANGLE (Metal Backend) NSView
// ---------------------------------------------------------------------------

@interface AmakanoMetalView : NSView {
    EGLDisplay _eglDisplay;
    EGLConfig _eglConfig;
    EGLSurface _eglSurface;
    EGLContext _eglContext;
    CADisplayLink *_displayLink;
    CGSize _lastDrawablePx;
    double _scrollAccumY;
}
- (BOOL)setupAngleMetal;
- (void)startDisplayLink;
- (void)setDisplayLinkPaused:(BOOL)paused;
- (void)updateDisplayLinkRate;
- (void)syncLayerScaleAndDrawable;
- (void)teardownGl;
@end

@implementation AmakanoMetalView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _eglDisplay = EGL_NO_DISPLAY;
        _eglConfig = nullptr;
        _eglSurface = EGL_NO_SURFACE;
        _eglContext = EGL_NO_CONTEXT;
        _displayLink = nil;
        _lastDrawablePx = CGSizeZero;
        _scrollAccumY = 0.0;
        self.wantsLayer = YES;
        self.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
    }
    return self;
}

- (CALayer *)makeBackingLayer {
    CAMetalLayer *metalLayer = [CAMetalLayer layer];
    metalLayer.opaque = YES;
    // Keep colorspace nil so NSWindow's explicit sRGB colorSpace governs output
    // without Display P3 oversaturation (galgame-mac-port §4.5).
    return metalLayer;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)becomeFirstResponder { return YES; }

- (void)syncLayerScaleAndDrawable {
    CAMetalLayer *ml = (CAMetalLayer *)self.layer;
    if (![ml isKindOfClass:[CAMetalLayer class]]) return;
    const CGFloat scale = self.window ? self.window.backingScaleFactor : 2.0;
    if (std::fabs(ml.contentsScale - scale) > 1e-3) {
        ml.contentsScale = scale;
    }
    const NSRect bounds = self.bounds;
    const CGSize px = CGSizeMake(std::max(1.0, std::round(bounds.size.width * scale)),
                                 std::max(1.0, std::round(bounds.size.height * scale)));
    if (std::fabs(px.width - _lastDrawablePx.width) > 0.5 ||
        std::fabs(px.height - _lastDrawablePx.height) > 0.5) {
        ml.drawableSize = px;
        _lastDrawablePx = px;
        if (g_session) g_session->drawn_rev = ~0ull;
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    [self syncLayerScaleAndDrawable];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self syncLayerScaleAndDrawable];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self syncLayerScaleAndDrawable];
}

- (BOOL)setupAngleMetal {
    setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);
    [self syncLayerScaleAndDrawable];

    PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplayEXT =
        reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
            eglGetProcAddress("eglGetPlatformDisplayEXT"));
    if (getPlatformDisplayEXT) {
        const EGLint displayAttrs[] = {
            EGL_PLATFORM_ANGLE_TYPE_ANGLE,
            EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
            EGL_NONE
        };
        _eglDisplay = getPlatformDisplayEXT(
            EGL_PLATFORM_ANGLE_ANGLE,
            reinterpret_cast<void *>(EGL_DEFAULT_DISPLAY),
            displayAttrs);
    }
    if (_eglDisplay == EGL_NO_DISPLAY) {
        _eglDisplay = eglGetDisplay(EGL_DEFAULT_DISPLAY);
    }
    if (_eglDisplay == EGL_NO_DISPLAY) {
        artc::Log(artc::kLogError, "metal: eglGetDisplay failed");
        return NO;
    }
    EGLint major = 0, minor = 0;
    if (!eglInitialize(_eglDisplay, &major, &minor)) {
        artc::Log(artc::kLogError, "metal: eglInitialize failed");
        return NO;
    }
    eglBindAPI(EGL_OPENGL_ES_API);

    const EGLint configAttrs[] = {
        EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8,
        EGL_GREEN_SIZE, 8,
        EGL_BLUE_SIZE, 8,
        EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLint numConfigs = 0;
    if (!eglChooseConfig(_eglDisplay, configAttrs, &_eglConfig, 1, &numConfigs) ||
        numConfigs < 1) {
        artc::Log(artc::kLogError, "metal: eglChooseConfig failed");
        return NO;
    }

    _eglSurface = eglCreateWindowSurface(
        _eglDisplay, _eglConfig,
        (__bridge EGLNativeWindowType)self.layer, nullptr);
    if (_eglSurface == EGL_NO_SURFACE) {
        artc::Log(artc::kLogError, "metal: eglCreateWindowSurface on CAMetalLayer failed");
        return NO;
    }

    const EGLint ctxAttrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    _eglContext = eglCreateContext(_eglDisplay, _eglConfig, EGL_NO_CONTEXT, ctxAttrs);
    if (_eglContext == EGL_NO_CONTEXT) {
        artc::Log(artc::kLogError, "metal: eglCreateContext failed");
        return NO;
    }
    if (!eglMakeCurrent(_eglDisplay, _eglSurface, _eglSurface, _eglContext)) {
        artc::Log(artc::kLogError, "metal: eglMakeCurrent failed");
        return NO;
    }
    eglSwapInterval(_eglDisplay, 1);

    const char *vendor = reinterpret_cast<const char *>(glGetString(GL_VENDOR));
    const char *renderer = reinterpret_cast<const char *>(glGetString(GL_RENDERER));
    const char *version = reinterpret_cast<const char *>(glGetString(GL_VERSION));
    GLint max_tex = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &max_tex);
    if (g_session && renderer) g_session->gl_renderer_str = renderer;
    artc::Log(artc::kLogInfo,
              std::string("metal: EGL ") + std::to_string(major) + "." +
                  std::to_string(minor) + " | vendor=" + (vendor ? vendor : "?") +
                  " | renderer=" + (renderer ? renderer : "?") +
                  " | version=" + (version ? version : "?") +
                  " | max_tex=" + std::to_string(max_tex));

    if (!renderer || std::strstr(renderer, "Metal") == nullptr) {
        artc::Log(artc::kLogError,
                  std::string("metal: expected ANGLE Metal Renderer, got ") +
                      (renderer ? renderer : "null"));
        return NO;
    }
    return YES;
}

- (void)updateDisplayLinkRate {
    if (!_displayLink) return;
    const bool limit60 = g_session ? g_session->limit_60fps : true;
    NSScreen *scr = self.window.screen ?: [NSScreen mainScreen];
    const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 60;
    if (limit60) {
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, 60.0f, 60.0f);
    } else {
        const float hi = static_cast<float>(std::max(60, maxFps));
        _displayLink.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, hi, hi);
    }
    if (g_session) g_session->pacer.Reset();
}

- (void)startDisplayLink {
    if (_displayLink) return;
    _displayLink = [self displayLinkWithTarget:self selector:@selector(onDisplayLink:)];
    [self updateDisplayLinkRate];
    [_displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
}

- (void)setDisplayLinkPaused:(BOOL)paused {
    if (_displayLink) _displayLink.paused = paused;
    if (!paused && g_session) {
        g_session->pacer.Reset();
        g_session->drawn_rev = ~0ull;
    }
}

- (void)onDisplayLink:(CADisplayLink *)sender {
    (void)sender;
    if (!g_session || g_dialog_open || g_host_suspended || _eglDisplay == EGL_NO_DISPLAY) return;

    NSWindow *win = self.window;
    NSScreen *scr = win.screen ?: [NSScreen mainScreen];
    const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 60;
    g_session->pacer.Pace(g_session->limit_60fps, maxFps);

    const BOOL inFullScreen = win && ((win.styleMask & NSWindowStyleMaskFullScreen) != 0);
    int reqW = 0, reqH = 0;
    bool reqFit = false;
    if (!inFullScreen) {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        reqW = g_session->pending_win_w;
        reqH = g_session->pending_win_h;
        reqFit = g_session->pending_fit_screen;
        g_session->pending_win_w = 0;
        g_session->pending_win_h = 0;
        g_session->pending_fit_screen = false;
    }
    if (win && !inFullScreen && (reqFit || (reqW > 0 && reqH > 0))) {
        const NSRect usable = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        const NSRect sampleFrame = [win frameRectForContentRect:NSMakeRect(0, 0, 100, 100)];
        const double titleBar = std::max(0.0, double(sampleFrame.size.height - 100.0));
        const double availW = std::max(320.0, double(usable.size.width));
        const double availH = std::max(240.0, double(usable.size.height) - titleBar);
        double targetW = reqFit ? availW : double(reqW);
        double targetH = reqFit ? (availW * double(g_session->stage_h) / double(g_session->stage_w))
                                : double(reqH);
        const double clampScale = std::min({1.0, availW / targetW, availH / targetH});
        const NSSize newContent = NSMakeSize(std::floor(targetW * clampScale),
                                             std::floor(targetH * clampScale));
        [win setContentSize:newContent];
        [win center];
        [self syncLayerScaleAndDrawable];
        g_session->drawn_rev = ~0ull;
    }

    [self syncLayerScaleAndDrawable];
    eglMakeCurrent(_eglDisplay, _eglSurface, _eglSurface, _eglContext);

    const NSRect bounds = self.bounds;
    const CGFloat scale = win ? win.backingScaleFactor : 2.0;
    const float fbW = static_cast<float>(std::round(bounds.size.width * scale));
    const float fbH = static_cast<float>(std::round(bounds.size.height * scale));
    float safeTopPt = 0.0f;
    if (inFullScreen && scr) {
        const CGFloat notchPt = QueryScreenNotchTopPoints(scr);
        if (notchPt > 0.0) {
            const NSRect inWin = [self convertRect:bounds toView:nil];
            const NSRect onScreen = [win convertRectToScreen:inWin];
            const CGFloat safeCeilingY = NSMaxY(scr.frame) - notchPt;
            const CGFloat overlap = NSMaxY(onScreen) - safeCeilingY;
            if (overlap > 0.5) safeTopPt = static_cast<float>(std::ceil(overlap));
        }
    }

    const int prevStageW = g_session->stage_w;
    const int prevStageH = g_session->stage_h;
    const bool drew = g_session->Tick(fbW, fbH,
                                      static_cast<float>(bounds.size.width),
                                      static_cast<float>(bounds.size.height),
                                      safeTopPt);
    if (win && (g_session->stage_w != prevStageW || g_session->stage_h != prevStageH)) {
        win.contentAspectRatio = NSMakeSize(g_session->stage_w, g_session->stage_h);
    }
    if (drew) {
        eglSwapBuffers(_eglDisplay, _eglSurface);
    }

    if (g_session->exit_requested) {
        [_displayLink invalidate];
        _displayLink = nil;
        if (g_session->exit_code == 0) {
            g_session->FlushSystemDataOnExit();
        }
        if (g_session->exit_at_frame > 0 || g_session->exit_code != 0) {
            [NSApp stop:nil];
            [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
                location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
                context:nil subtype:0 data1:0 data2:0] atStart:NO];
        } else {
            [NSApp terminate:nil];
        }
    }
}

- (void)teardownGl {
    if (_displayLink) {
        [_displayLink invalidate];
        _displayLink = nil;
    }
    if (_eglDisplay != EGL_NO_DISPLAY) {
        eglMakeCurrent(_eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, _eglContext);
        if (g_session && g_session->ctx) {
            g_session->ctx->Shutdown();
        }
        eglMakeCurrent(_eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (_eglContext != EGL_NO_CONTEXT) {
            eglDestroyContext(_eglDisplay, _eglContext);
            _eglContext = EGL_NO_CONTEXT;
        }
        if (_eglSurface != EGL_NO_SURFACE) {
            eglDestroySurface(_eglDisplay, _eglSurface);
            _eglSurface = EGL_NO_SURFACE;
        }
        eglTerminate(_eglDisplay);
        _eglDisplay = EGL_NO_DISPLAY;
    }
}

- (void)sendPointer:(NSEvent *)event down:(BOOL)down move:(BOOL)move {
    if (!g_session) return;
    const NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    g_session->Pointer(static_cast<float>(p.x), static_cast<float>(p.y), move, down);
}

- (void)mouseDown:(NSEvent *)event { [self sendPointer:event down:YES move:NO]; }
- (void)mouseUp:(NSEvent *)event { [self sendPointer:event down:NO move:NO]; }
- (void)mouseDragged:(NSEvent *)event { [self sendPointer:event down:YES move:YES]; }
- (void)mouseMoved:(NSEvent *)event { [self sendPointer:event down:NO move:YES]; }

- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(2, true);
}
- (void)rightMouseUp:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(2, false);
}
- (void)otherMouseDown:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(4, true);
}
- (void)otherMouseUp:(NSEvent *)event {
    (void)event;
    if (g_session) g_session->Key(4, false);
}

- (void)scrollWheel:(NSEvent *)event {
    if (!g_session) return;
    if (event.phase == NSEventPhaseBegan || event.momentumPhase == NSEventPhaseBegan) {
        _scrollAccumY = 0.0;
    }
    g_session->ProcessScrollDelta(_scrollAccumY, double(event.scrollingDeltaY),
                                  bool(event.hasPreciseScrollingDeltas));
}

@end

// ---------------------------------------------------------------------------
// AppController — Chinese Menus, Save Management, Manuals & Window Lifecycle
// ---------------------------------------------------------------------------

@interface AmakanoAppController : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate> {
    BOOL _sleeping;
    BOOL _hidden;
    BOOL _miniaturized;
    BOOL _inactive;
    BOOL _suspended;
    BOOL _observersInstalled;
}
@property (nonatomic, strong) NSWindow *mainWindow;
@property (nonatomic, strong) AmakanoMetalView *metalView;
@property (nonatomic, strong) NSMenuItem *fullscreenMenuItem;
@property (nonatomic, strong) NSMenuItem *limit60MenuItem;
@property (nonatomic, strong) NSMenuItem *stage4kMenuItem;
@property (nonatomic, strong) NSMenuItem *stage1080MenuItem;
@property (nonatomic, strong) NSWindow *manualWindow;
- (void)installLifecycleObservers;
- (void)removeLifecycleObservers;
- (void)refreshMenuStates;
- (void)simulateInterruptSuspend:(BOOL)suspend;
@end

@implementation AmakanoAppController

- (void)installLifecycleObservers {
    if (_observersInstalled) return;
    _observersInstalled = YES;
    NSNotificationCenter *ws = [[NSWorkspace sharedWorkspace] notificationCenter];
    [ws addObserver:self selector:@selector(onWorkspaceWillSleep:)
               name:NSWorkspaceWillSleepNotification object:nil];
    [ws addObserver:self selector:@selector(onWorkspaceDidWake:)
               name:NSWorkspaceDidWakeNotification object:nil];
    [[NSNotificationCenter defaultCenter]
        addObserver:self selector:@selector(onScreenParametersChanged:)
               name:NSApplicationDidChangeScreenParametersNotification object:nil];
}

- (void)removeLifecycleObservers {
    if (!_observersInstalled) return;
    _observersInstalled = NO;
    [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:self];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)syncSuspendState:(const char *)reason {
    const BOOL wantSuspended = (_sleeping || _hidden || _miniaturized || _inactive);
    if (wantSuspended == _suspended) return;
    _suspended = wantSuspended;
    g_host_suspended = _suspended;
    if (_suspended) {
        artc::Log(artc::kLogInfo, std::string("host: suspend (") + reason + ")");
        [self.metalView setDisplayLinkPaused:YES];
        if (g_session) {
            g_session->ReleaseAllKeysOnMainThread();
            if (g_session->ctx && g_session->ctx->Started()) {
                g_session->ctx->lua().PauseClock();
                g_session->ctx->lua().PauseAudio();
            }
        }
    } else {
        artc::Log(artc::kLogInfo, std::string("host: resume (") + reason + ")");
        if (g_session && g_session->ctx && g_session->ctx->Started() && !g_dialog_open) {
            g_session->ctx->lua().ResumeClock();
            g_session->ctx->lua().ResumeAudio();
        }
        [self.metalView syncLayerScaleAndDrawable];
        [self.metalView updateDisplayLinkRate];
        [self.metalView setDisplayLinkPaused:NO];
    }
}

- (void)simulateInterruptSuspend:(BOOL)suspend {
    _inactive = suspend;
    [self syncSuspendState:suspend ? "qa_suspend" : "qa_resume"];
}

- (void)onWorkspaceWillSleep:(NSNotification *)notification {
    (void)notification;
    _sleeping = YES;
    [self syncSuspendState:"sleep"];
}

- (void)onWorkspaceDidWake:(NSNotification *)notification {
    (void)notification;
    _sleeping = NO;
    [self syncSuspendState:"wake"];
}

- (void)applicationWillResignActive:(NSNotification *)notification {
    (void)notification;
    _inactive = YES;
    [self syncSuspendState:"resignActive"];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    _inactive = NO;
    [self syncSuspendState:"becomeActive"];
}

- (void)onScreenParametersChanged:(NSNotification *)notification {
    (void)notification;
    NSScreen *scr = self.mainWindow.screen ?: [NSScreen mainScreen];
    if (scr) (void)QueryScreenNotchTopPoints(scr);
    [self.metalView syncLayerScaleAndDrawable];
    [self.metalView updateDisplayLinkRate];
    if (g_session) g_session->drawn_rev = ~0ull;
    [self refreshMenuStates];
}

- (void)windowDidMiniaturize:(NSNotification *)notification {
    (void)notification;
    _miniaturized = YES;
    if (g_session && g_session->ctx && g_session->ctx->Started()) {
        g_session->ctx->lua().SetSystemValue("minimize", "1");
    }
    [self syncSuspendState:"miniaturize"];
}

- (void)windowDidDeminiaturize:(NSNotification *)notification {
    (void)notification;
    _miniaturized = NO;
    if (g_session && g_session->ctx && g_session->ctx->Started()) {
        g_session->ctx->lua().SetSystemValue("minimize", "0");
    }
    [self syncSuspendState:"deminiaturize"];
}

- (void)applicationWillHide:(NSNotification *)notification {
    (void)notification;
    _hidden = YES;
    [self syncSuspendState:"hide"];
}

- (void)applicationDidUnhide:(NSNotification *)notification {
    (void)notification;
    _hidden = NO;
    [self syncSuspendState:"unhide"];
}

- (void)refreshMenuStates {
    const BOOL isFs = (g_session && g_session->qa_offscreen)
        ? BOOL(g_session->qa_fullscreen)
        : (self.mainWindow && ((self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0));
    if (self.fullscreenMenuItem) {
        self.fullscreenMenuItem.title = isFs ? @"退出全屏幕" : @"进入全屏幕";
    }
    if (self.limit60MenuItem && g_session) {
        NSScreen *scr = self.mainWindow ? self.mainWindow.screen : nil;
        if (!scr && !g_session->qa_offscreen) scr = [NSScreen mainScreen];
        const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 120;
        self.limit60MenuItem.state = g_session->limit_60fps ? NSControlStateValueOn
                                                            : NSControlStateValueOff;
        if (maxFps > 65) {
            self.limit60MenuItem.title = @"限 60 帧（ProMotion 锁稳 60FPS）";
        } else {
            self.limit60MenuItem.title = @"垂直同步（60Hz 锁稳 60FPS）";
        }
    }
    if (self.stage4kMenuItem && self.stage1080MenuItem && g_session) {
        self.stage4kMenuItem.state = (g_session->configured_stage_mode == 0) ? NSControlStateValueOn
                                                                             : NSControlStateValueOff;
        self.stage1080MenuItem.state = (g_session->configured_stage_mode == 1) ? NSControlStateValueOn
                                                                               : NSControlStateValueOff;
    }
}

// Strip any duplicate fullscreen item AppKit attempts to inject into 窗口 menu.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    for (NSInteger i = menu.numberOfItems - 1; i >= 0; --i) {
        NSMenuItem *item = [menu itemAtIndex:i];
        if (item != self.fullscreenMenuItem && item.action == @selector(toggleFullScreen:)) {
            [menu removeItemAtIndex:i];
        }
    }
    [self refreshMenuStates];
}

- (void)windowWillEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) g_session->ReleaseAllKeysOnMainThread();
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) {
        g_session->drawn_rev = ~0ull;
        if (g_session->ctx && g_session->ctx->Started()) {
            g_session->ctx->lua().SetSystemValue("fullscreen", "1");
        }
    }
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (void)windowWillExitFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) g_session->ReleaseAllKeysOnMainThread();
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) {
        g_session->drawn_rev = ~0ull;
        if (g_session->ctx && g_session->ctx->Started()) {
            g_session->ctx->lua().SetSystemValue("fullscreen", "0");
        }
    }
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (void)windowDidChangeScreen:(NSNotification *)notification {
    (void)notification;
    if (self.mainWindow.screen) (void)QueryScreenNotchTopPoints(self.mainWindow.screen);
    [self.metalView syncLayerScaleAndDrawable];
    [self.metalView updateDisplayLinkRate];
    if (g_session) g_session->drawn_rev = ~0ull;
    [self refreshMenuStates];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    if (g_session) g_session->ReleaseAllKeysOnMainThread();
}

- (IBAction)onToggleFullScreen:(id)sender {
    (void)sender;
    if (g_session && g_session->qa_offscreen) {
        g_session->qa_fullscreen = !g_session->qa_fullscreen;
        g_session->top_inset_pt = g_session->qa_fullscreen ? 38.0f : 0.0f;
        g_session->drawn_rev = ~0ull;
        if (g_session->ctx && g_session->ctx->Started()) {
            g_session->ctx->lua().SetSystemValue("fullscreen", g_session->qa_fullscreen ? "1" : "0");
        }
        [self refreshMenuStates];
        return;
    }
    if (self.mainWindow) [self.mainWindow toggleFullScreen:nil];
}

- (IBAction)onMinimizeWindow:(id)sender {
    (void)sender;
    if (g_session && g_session->qa_offscreen) {
        if (g_session->ctx && g_session->ctx->Started()) {
            g_session->ctx->lua().SetSystemValue("minimize", "1");
        }
        return;
    }
    if (self.mainWindow) [self.mainWindow performMiniaturize:nil];
}

- (IBAction)onToggleLimit60:(id)sender {
    (void)sender;
    if (!g_session) return;
    g_session->limit_60fps = !g_session->limit_60fps;
    g_session->SavePrefBool(kPrefLimit60, g_session->limit_60fps);
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (IBAction)onWindowFitScreen:(id)sender {
    (void)sender;
    if (!g_session) return;
    if (g_session->qa_offscreen) {
        g_session->qa_fullscreen = false;
        g_session->top_inset_pt = 0.0f;
        g_session->pt_w = 1728.0f;
        g_session->pt_h = 972.0f;
        g_session->fb_w = 3456.0f;
        g_session->fb_h = 1944.0f;
        g_session->drawn_rev = ~0ull;
        [self refreshMenuStates];
        return;
    }
    if (self.mainWindow && (self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0) {
        [self.mainWindow toggleFullScreen:nil];
    }
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_win_w = 0;
    g_session->pending_win_h = 0;
    g_session->pending_fit_screen = true;
}

- (void)requestWindowPresetWidth:(int)w height:(int)h {
    if (!g_session) return;
    if (g_session->qa_offscreen) {
        g_session->qa_fullscreen = false;
        g_session->top_inset_pt = 0.0f;
        const double s = std::min({1.0, 1728.0 / double(w), 980.0 / double(h)});
        g_session->pt_w = static_cast<float>(std::floor(w * s));
        g_session->pt_h = static_cast<float>(std::floor(h * s));
        g_session->fb_w = g_session->pt_w * 2.0f;
        g_session->fb_h = g_session->pt_h * 2.0f;
        g_session->drawn_rev = ~0ull;
        [self refreshMenuStates];
        return;
    }
    if (self.mainWindow && (self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0) {
        [self.mainWindow toggleFullScreen:nil];
    }
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_fit_screen = false;
    g_session->pending_win_w = w;
    g_session->pending_win_h = h;
}

- (IBAction)onPreset960x540:(id)sender   { (void)sender; [self requestWindowPresetWidth:960 height:540]; }
- (IBAction)onPreset1280x720:(id)sender  { (void)sender; [self requestWindowPresetWidth:1280 height:720]; }
- (IBAction)onPreset1600x900:(id)sender  { (void)sender; [self requestWindowPresetWidth:1600 height:900]; }
- (IBAction)onPreset1920x1080:(id)sender { (void)sender; [self requestWindowPresetWidth:1920 height:1080]; }

- (void)applyStageMode:(int)mode {
    if (!g_session) return;
    if (g_session->configured_stage_mode == mode && g_session->stage_mode == mode) return;
    g_session->configured_stage_mode = mode;
    g_session->SavePrefInt(kPrefStageMode, mode);
    {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        g_session->pending_render_mode = mode;
    }
    [self refreshMenuStates];
}

- (IBAction)onStage4K:(id)sender   { (void)sender; [self applyStageMode:0]; }
- (IBAction)onStage1080:(id)sender { (void)sender; [self applyStageMode:1]; }

- (IBAction)onTakeScreenshot:(id)sender {
    (void)sender;
    if (!g_session) return;
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_user_screenshot = true;
}

- (IBAction)onOpenSaveFolder:(id)sender {
    (void)sender;
    if (!g_session || g_session->qa_offscreen) return;
    NSString *path = [NSString stringWithUTF8String:g_session->app_home.c_str()];
    if (path) [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
}

- (IBAction)onOpenEngineLog:(id)sender {
    (void)sender;
    if (!g_session || g_session->qa_offscreen) return;
    const fs::path logFile = g_session->log_dir / "engine.log";
    NSString *path = [NSString stringWithUTF8String:logFile.c_str()];
    if (path) [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
}

- (IBAction)onBackupCurrentSaves:(id)sender {
    (void)sender;
    if (!g_session) return;
    std::string zipOut;
    const bool ok = BackupSaveDirectoryZip(g_session->save_dir, g_session->backup_dir, zipOut);
    if (g_session->qa_offscreen) return;
    ScopedDialogGuard guard;
    NSAlert *a = [[NSAlert alloc] init];
    if (ok) {
        a.messageText = @"当前存档备份完成";
        a.informativeText = zipOut.empty()
            ? @"当前 SaveData 目录为空，无需生成压缩包。"
            : [NSString stringWithFormat:@"存档快照已保存至：\n%s", zipOut.c_str()];
    } else {
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"存档备份失败";
        a.informativeText = @"无法在 Backups/ 目录写入备份 ZIP 文件，请检查磁盘空间与权限。";
    }
    [a addButtonWithTitle:@"好"];
    [a runModal];
}

- (IBAction)onChooseGameFolder:(id)sender {
    (void)sender;
    if (!g_session || g_session->qa_offscreen) return;
    ScopedDialogGuard guard;
    g_session->ReleaseAllKeysOnMainThread();
    NSString *picked = PromptForGameDirectory(@"选择新的《甜蜜女友3》游戏目录后将自动重载游戏：");
    if (!picked) return;
    std::string dir = [picked fileSystemRepresentation];
    if (!IsValidGameDirectory(dir)) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleWarning;
        err.messageText = @"无效的游戏目录";
        err.informativeText = @"所选目录中未找到可读的 .pfs 游戏封包文件，请确认路径与读取权限。";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }
    std::error_code ec;
    const fs::path canon = fs::weakly_canonical(fs::path(dir), ec);
    if (!ec && !canon.empty()) dir = canon.string();
    g_session->SavePrefString(kPrefGameDir, [NSString stringWithUTF8String:dir.c_str()]);
    g_session->game_dir = dir;
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_session_reload = true;
}

- (IBAction)onImportPcSaves:(id)sender {
    (void)sender;
    if (!g_session || g_session->qa_offscreen) return;
    ScopedDialogGuard guard;
    g_session->ReleaseAllKeysOnMainThread();
    fs::path defaultChs = fs::path(g_session->game_dir) / "savedata_chs";
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"导入 PC 汉化版存档";
    panel.message = @"请选择 PC 版 savedata_chs 存档文件夹（导入前将自动把当前存档备份至 Backups/）";
    panel.prompt = @"导入存档";
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    std::error_code ec;
    if (fs::is_directory(defaultChs, ec)) {
        panel.directoryURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:defaultChs.c_str()]];
    }
    if ([panel runModal] != NSModalResponseOK || !panel.URL.path) return;

    const fs::path srcDir([panel.URL.path fileSystemRepresentation]);
    size_t copied = 0;
    std::string zipOut;
    std::vector<std::string> unreadable;
    std::string errMsg;
    if (!g_session->ImportPcSavesFromDirectory(srcDir, &copied, &zipOut, &unreadable, errMsg)) {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"未能导入 PC 存档";
        a.informativeText = [NSString stringWithUTF8String:errMsg.c_str()] ?: @"未知错误";
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }

    NSAlert *done = [[NSAlert alloc] init];
    done.messageText = @"PC 存档导入完成";
    NSMutableString *msg = [NSMutableString stringWithFormat:@"已导入 %zu 个存档与缩略图文件，并正在重载存档数据。", copied];
    if (!zipOut.empty()) {
        [msg appendFormat:@"\n原存档已自动备份至：\n%s", zipOut.c_str()];
    }
    if (!unreadable.empty()) {
        [msg appendFormat:@"\n另有 %zu 个权限受限文件已安全跳过（可用 sudo chmod -R a+rX 修复）。", unreadable.size()];
    }
    done.informativeText = msg;
    [done addButtonWithTitle:@"好"];
    [done runModal];
}

- (IBAction)onUnlockFullCg:(id)sender {
    (void)sender;
    if (!g_session || !g_session->ctx || !g_session->ctx->Started()) return;
    if (g_session->qa_offscreen) {
        std::string errMsg;
        if (!g_session->QueueUnlockFullCg(nullptr, errMsg)) {
            artc::Log(artc::kLogError, "unlock: " + errMsg);
            g_session->exit_code = 1;
            g_session->exit_requested = true;
        }
        return;
    }

    ScopedDialogGuard guard;
    g_session->ReleaseAllKeysOnMainThread();

    NSAlert *confirm = [[NSAlert alloc] init];
    confirm.messageText = @"解锁全 CG 与全回想";
    confirm.informativeText =
        @"操作前将自动把当前 SaveData 备份为时间戳 ZIP 至 Backups/。\n\n"
        @"本功能采用严格白名单：仅向全局图鉴库写入 CG/回想解锁标记（g.script），"
        @"不会覆盖您的任何进度存档槽（save0001.dat 等），也不会改动您的中文语言与音量设置。";
    [confirm addButtonWithTitle:@"确认解锁"];
    [confirm addButtonWithTitle:@"取消"];
    if ([confirm runModal] != NSAlertFirstButtonReturn) return;

    std::string zipOut;
    std::string errMsg;
    if (!g_session->QueueUnlockFullCg(&zipOut, errMsg)) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleWarning;
        err.messageText = @"未能执行全 CG 解锁";
        err.informativeText = [NSString stringWithUTF8String:errMsg.c_str()] ?: @"未知错误";
        [err addButtonWithTitle:@"好"];
        [err runModal];
    }
}

- (void)showManualFile:(const fs::path &)filePath title:(NSString *)winTitle cp932:(BOOL)isCp932 {
    if (g_session && g_session->qa_offscreen) return;
    if (::access(filePath.c_str(), R_OK) != 0) {
        ScopedDialogGuard guard;
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"说明文件不存在或不可读";
        a.informativeText = [NSString stringWithUTF8String:filePath.c_str()] ?: @"";
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    std::ifstream in(filePath, std::ios::binary | std::ios::ate);
    const auto sz = in.tellg();
    std::string raw(sz > 0 ? static_cast<size_t>(sz) : 0, '\0');
    if (sz > 0) {
        in.seekg(0);
        in.read(raw.data(), sz);
    }
    std::string utf8 = raw;
    if (isCp932) {
        artc::ShiftJisToUtf8(raw, utf8);
    }
    NSString *text = [[NSString alloc] initWithBytes:utf8.data()
                                              length:utf8.size()
                                            encoding:NSUTF8StringEncoding];
    if (!text) text = @"（无法解码说明文本）";

    if (!self.manualWindow) {
        self.manualWindow = [[NSWindow alloc]
            initWithContentRect:NSMakeRect(0, 0, 720, 540)
                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        self.manualWindow.releasedWhenClosed = NO;
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 720, 540)];
        scroll.hasVerticalScroller = YES;
        scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        NSTextView *tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 700, 540)];
        tv.editable = NO;
        tv.selectable = YES;
        tv.horizontallyResizable = NO;
        tv.verticallyResizable = YES;
        tv.minSize = NSMakeSize(0, 540);
        tv.maxSize = NSMakeSize(CGFLOAT_MAX, CGFLOAT_MAX);
        tv.textContainer.containerSize = NSMakeSize(700, CGFLOAT_MAX);
        tv.textContainer.widthTracksTextView = YES;
        tv.font = [NSFont monospacedSystemFontOfSize:13.0 weight:NSFontWeightRegular];
        tv.textContainerInset = NSMakeSize(14, 14);
        tv.autoresizingMask = NSViewWidthSizable;
        scroll.documentView = tv;
        self.manualWindow.contentView = scroll;
        [self.manualWindow center];
    }
    self.manualWindow.title = winTitle;
    NSScrollView *scroll = (NSScrollView *)self.manualWindow.contentView;
    NSTextView *tv = (NSTextView *)scroll.documentView;
    tv.string = text;
    [self.manualWindow makeKeyAndOrderFront:nil];
}

- (IBAction)onOpenChineseManual:(id)sender {
    (void)sender;
    if (!g_session) return;
    [self showManualFile:(fs::path(g_session->game_dir) / "汉化说明.txt")
                   title:@"《甜蜜女友3》中文 Mod 汉化说明"
                   cp932:NO];
}

- (IBAction)onOpenJapaneseManual:(id)sender {
    (void)sender;
    if (!g_session) return;
    NSString *targetNfc = [@"はじめにお読みください.txt" precomposedStringWithCanonicalMapping];
    fs::path found;
    std::error_code ec;
    for (const auto &e : fs::directory_iterator(g_session->game_dir, ec)) {
        std::error_code entry_ec;
        if (!e.is_regular_file(entry_ec) || entry_ec) continue;
        NSString *fn = [NSString stringWithUTF8String:e.path().filename().c_str()];
        if (fn && [[fn precomposedStringWithCanonicalMapping] isEqualToString:targetNfc]) {
            found = e.path();
            break;
        }
    }
    if (found.empty()) found = fs::path(g_session->game_dir) / "はじめにお読みください.txt";
    [self showManualFile:found title:@"《アマカノ３》原版电子说明" cp932:YES];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (g_session && g_session->exit_code == 0) {
        g_session->FlushSystemDataOnExit();
    }
    if (g_session && g_session->exit_at_frame > 0) {
        [sender stop:nil];
        [sender postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
            location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
            context:nil subtype:0 data1:0 data2:0] atStart:NO];
        return NSTerminateCancel;
    }
    [self removeLifecycleObservers];
    [self.metalView teardownGl];
    return NSTerminateNow;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

@end

// ---------------------------------------------------------------------------
// Menu Bar Construction (100% Simplified Chinese, top-level & submenu titles set)
// ---------------------------------------------------------------------------

static NSMenuItem *AddMenuItem(NSMenu *menu, NSString *title, id target, SEL action,
                               NSString *key, NSEventModifierFlags mods) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                  action:action
                                           keyEquivalent:key ?: @""];
    item.target = target;
    if (mods != 0 || (key && key.length > 0)) {
        [item setKeyEquivalentModifierMask:mods];
    }
    [menu addItem:item];
    return item;
}

static void InstallSimplifiedChineseMenuBar(AmakanoAppController *ctrl, NSString *appName) {
    NSMenu *bar = [[NSMenu alloc] initWithTitle:@"主菜单"];
    [NSApp setMainMenu:bar];

    // 1. 应用主菜单（甜蜜女友3）
    NSMenuItem *appTop = [[NSMenuItem alloc] initWithTitle:appName action:nil keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:appName];
    appTop.submenu = appMenu;
    [bar addItem:appTop];

    AddMenuItem(appMenu, [@"关于 " stringByAppendingString:appName], nil,
                @selector(orderFrontStandardAboutPanel:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(appMenu, @"打开存档与日志目录", ctrl, @selector(onOpenSaveFolder:),
                @"o", NSEventModifierFlagCommand | NSEventModifierFlagShift);
    AddMenuItem(appMenu, @"备份当前存档", ctrl, @selector(onBackupCurrentSaves:), @"", 0);
    AddMenuItem(appMenu, @"导入 PC 汉化版存档…", ctrl, @selector(onImportPcSaves:), @"", 0);
    AddMenuItem(appMenu, @"解锁全 CG 与回想…", ctrl, @selector(onUnlockFullCg:), @"", 0);
    AddMenuItem(appMenu, @"查看运行日志", ctrl, @selector(onOpenEngineLog:), @"", 0);
    AddMenuItem(appMenu, @"重新选择游戏目录…", ctrl, @selector(onChooseGameFolder:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(appMenu, @"查看汉化说明", ctrl, @selector(onOpenChineseManual:), @"", 0);
    AddMenuItem(appMenu, @"查看日文原版说明", ctrl, @selector(onOpenJapaneseManual:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(appMenu, [@"隐藏 " stringByAppendingString:appName], nil,
                @selector(hide:), @"h", NSEventModifierFlagCommand);
    AddMenuItem(appMenu, @"隐藏其他", nil, @selector(hideOtherApplications:),
                @"h", NSEventModifierFlagCommand | NSEventModifierFlagOption);
    AddMenuItem(appMenu, @"全部显示", nil, @selector(unhideAllApplications:), @"", 0);
    [appMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(appMenu, [@"退出 " stringByAppendingString:appName], nil,
                @selector(terminate:), @"q", NSEventModifierFlagCommand);

    // 2. 编辑菜单（确保姓名输入与存档备注弹窗内 ⌘V 粘贴可用）
    NSMenuItem *editTop = [[NSMenuItem alloc] initWithTitle:@"编辑" action:nil keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    editTop.submenu = editMenu;
    [bar addItem:editTop];

    AddMenuItem(editMenu, @"撤销", nil, @selector(undo:), @"z", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"重做", nil, @selector(redo:), @"Z",
                NSEventModifierFlagCommand | NSEventModifierFlagShift);
    [editMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(editMenu, @"剪切", nil, @selector(cut:), @"x", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"拷贝", nil, @selector(copy:), @"c", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"粘贴", nil, @selector(paste:), @"v", NSEventModifierFlagCommand);
    AddMenuItem(editMenu, @"全选", nil, @selector(selectAll:), @"a", NSEventModifierFlagCommand);

    // 3. 显示菜单（唯一全屏切换入口 + 限 60 帧开关 + 渲染档位 + 窗口档位 + 截图）
    NSMenuItem *viewTop = [[NSMenuItem alloc] initWithTitle:@"显示" action:nil keyEquivalent:@""];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"显示"];
    viewMenu.delegate = ctrl;
    viewTop.submenu = viewMenu;
    [bar addItem:viewTop];

    ctrl.fullscreenMenuItem = AddMenuItem(
        viewMenu, @"进入全屏幕", ctrl, @selector(onToggleFullScreen:),
        @"f", NSEventModifierFlagCommand | NSEventModifierFlagControl);
    ctrl.limit60MenuItem = AddMenuItem(
        viewMenu, @"限 60 帧（ProMotion 锁稳 60FPS）", ctrl, @selector(onToggleLimit60:), @"", 0);
    [viewMenu addItem:[NSMenuItem separatorItem]];

    AddMenuItem(viewMenu, @"自适应屏幕居中", ctrl, @selector(onWindowFitScreen:),
                @"0", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, @"960 × 540（Retina 1080p 点对点）", ctrl, @selector(onPreset960x540:),
                @"1", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, @"1280 × 720（标准高清窗口）", ctrl, @selector(onPreset1280x720:),
                @"2", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, @"1600 × 900（大尺寸窗口）", ctrl, @selector(onPreset1600x900:),
                @"3", NSEventModifierFlagCommand);
    AddMenuItem(viewMenu, @"1920 × 1080（Retina 4K 点对点）", ctrl, @selector(onPreset1920x1080:),
                @"4", NSEventModifierFlagCommand);
    [viewMenu addItem:[NSMenuItem separatorItem]];

    ctrl.stage4kMenuItem = AddMenuItem(
        viewMenu, @"4K 原生渲染（3840×2160）", ctrl, @selector(onStage4K:), @"", 0);
    ctrl.stage1080MenuItem = AddMenuItem(
        viewMenu, @"1080p 轻量渲染（1920×1080）", ctrl, @selector(onStage1080:), @"", 0);
    [viewMenu addItem:[NSMenuItem separatorItem]];

    AddMenuItem(viewMenu, @"保存无损截图", ctrl, @selector(onTakeScreenshot:),
                @"s", NSEventModifierFlagCommand);

    // 4. 窗口菜单（最小化改为 ⌥⌘M，禁止重复注入 toggleFullScreen:）
    NSMenuItem *winTop = [[NSMenuItem alloc] initWithTitle:@"窗口" action:nil keyEquivalent:@""];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    winMenu.delegate = ctrl;
    winTop.submenu = winMenu;
    [bar addItem:winTop];
    [NSApp setWindowsMenu:winMenu];

    AddMenuItem(winMenu, @"最小化", ctrl, @selector(onMinimizeWindow:),
                @"m", NSEventModifierFlagCommand | NSEventModifierFlagOption);
    AddMenuItem(winMenu, @"缩放", nil, @selector(performZoom:), @"", 0);
    AddMenuItem(winMenu, @"前置全部窗口", nil, @selector(arrangeInFront:), @"", 0);
    [winMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(winMenu, @"关闭窗口", nil, @selector(performClose:),
                @"w", NSEventModifierFlagCommand);
}

// ---------------------------------------------------------------------------
// Offscreen ANGLE Metal Pbuffer Context & QA Driver (AMAKANO3_QA_OFFSCREEN=1)
// ---------------------------------------------------------------------------

namespace {

struct OffscreenMetalContext {
    EGLDisplay dpy = EGL_NO_DISPLAY;
    EGLConfig cfg = nullptr;
    EGLSurface surf = EGL_NO_SURFACE;
    EGLContext ctx = EGL_NO_CONTEXT;
    int width = 0;
    int height = 0;

    bool Init(int w, int h) {
        setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);
        PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplayEXT =
            reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
                eglGetProcAddress("eglGetPlatformDisplayEXT"));
        if (getPlatformDisplayEXT) {
            const EGLint attrs[] = {
                EGL_PLATFORM_ANGLE_TYPE_ANGLE,
                EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,
                EGL_NONE
            };
            dpy = getPlatformDisplayEXT(EGL_PLATFORM_ANGLE_ANGLE,
                                        reinterpret_cast<void *>(EGL_DEFAULT_DISPLAY), attrs);
        }
        if (dpy == EGL_NO_DISPLAY) dpy = eglGetDisplay(EGL_DEFAULT_DISPLAY);
        if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, nullptr, nullptr)) return false;
        eglBindAPI(EGL_OPENGL_ES_API);

        const EGLint cfgAttrs[] = {
            EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
            EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
            EGL_NONE
        };
        EGLint ncfg = 0;
        if (!eglChooseConfig(dpy, cfgAttrs, &cfg, 1, &ncfg) || ncfg < 1) return false;
        const EGLint ctxAttrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
        ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctxAttrs);
        if (ctx == EGL_NO_CONTEXT) return false;
        if (!ResizeSurface(w, h)) return false;

        const char *renderer = reinterpret_cast<const char *>(glGetString(GL_RENDERER));
        if (!renderer || std::strstr(renderer, "Metal") == nullptr) {
            artc::Log(artc::kLogError, "qa-offscreen: renderer is not Metal");
            return false;
        }
        if (g_session) g_session->gl_renderer_str = renderer;
        artc::Log(artc::kLogInfo, std::string("qa-offscreen: Metal pbuffer ready | ") + renderer);
        return true;
    }

    bool ResizeSurface(int w, int h) {
        w = std::max(1, w);
        h = std::max(1, h);
        if (surf != EGL_NO_SURFACE && w == width && h == height) return true;
        const EGLint pbAttrs[] = {EGL_WIDTH, w, EGL_HEIGHT, h, EGL_NONE};
        EGLSurface next = eglCreatePbufferSurface(dpy, cfg, pbAttrs);
        if (next == EGL_NO_SURFACE) return false;
        if (!eglMakeCurrent(dpy, next, next, ctx)) {
            eglDestroySurface(dpy, next);
            return false;
        }
        if (surf != EGL_NO_SURFACE) eglDestroySurface(dpy, surf);
        surf = next;
        width = w;
        height = h;
        return true;
    }

    void Shutdown() {
        if (dpy != EGL_NO_DISPLAY) {
            eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx);
            if (g_session && g_session->ctx) {
                g_session->ctx->Shutdown();
            }
            eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
            if (ctx != EGL_NO_CONTEXT) {
                eglDestroyContext(dpy, ctx);
                ctx = EGL_NO_CONTEXT;
            }
            if (surf != EGL_NO_SURFACE) {
                eglDestroySurface(dpy, surf);
                surf = EGL_NO_SURFACE;
            }
            eglTerminate(dpy);
            dpy = EGL_NO_DISPLAY;
        }
    }
};

NSDictionary *BuildMenuAuditDictionary() {
    NSMenu *bar = [NSApp mainMenu];
    NSMutableArray *topTitles = [NSMutableArray array];
    int fullscreenCount = 0;
    BOOL hasPasteCmdV = NO;
    BOOL hasMinOptCmdM = NO;
    BOOL hasEnglishResidue = NO;
    NSSet *englishBlacklist = [NSSet setWithArray:@[
        @"File", @"Edit", @"View", @"Window", @"Help", @"Quit", @"Hide",
        @"Minimize", @"Zoom", @"Enter Full Screen", @"Copy", @"Paste"
    ]];

    for (NSMenuItem *top in bar.itemArray) {
        [topTitles addObject:(top.title ?: @"")];
        if ([englishBlacklist containsObject:(top.title ?: @"")]) hasEnglishResidue = YES;
        NSMenu *sub = top.submenu;
        if (!sub) continue;
        if ([englishBlacklist containsObject:(sub.title ?: @"")]) hasEnglishResidue = YES;
        if (sub.delegate && [sub.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) {
            [sub.delegate menuNeedsUpdate:sub];
        }
        for (NSMenuItem *item in sub.itemArray) {
            if (item.isSeparatorItem) continue;
            if ([englishBlacklist containsObject:(item.title ?: @"")]) hasEnglishResidue = YES;
            if (item.action == @selector(onToggleFullScreen:) ||
                item.action == @selector(toggleFullScreen:)) {
                ++fullscreenCount;
            }
            const NSEventModifierFlags itemMods = item.keyEquivalentModifierMask &
                (NSEventModifierFlagCommand | NSEventModifierFlagOption |
                 NSEventModifierFlagControl | NSEventModifierFlagShift);
            if (item.action == @selector(paste:) &&
                [item.keyEquivalent isEqualToString:@"v"] &&
                itemMods == NSEventModifierFlagCommand) {
                hasPasteCmdV = YES;
            }
            if ((item.action == @selector(onMinimizeWindow:) ||
                 item.action == @selector(performMiniaturize:)) &&
                [item.keyEquivalent isEqualToString:@"m"] &&
                itemMods == (NSEventModifierFlagCommand | NSEventModifierFlagOption)) {
                hasMinOptCmdM = YES;
            }
        }
    }
    return @{
        @"top_menus" : topTitles,
        @"fullscreen_item_count" : @(fullscreenCount),
        @"has_paste_cmd_v" : @(hasPasteCmdV),
        @"has_minimize_opt_cmd_m" : @(hasMinOptCmdM),
        @"has_english_residue" : @(hasEnglishResidue)
    };
}

NSDictionary *BuildEngineStateDictionary(const HostSession &s) {
    NSString *scriptFile = @"";
    int scriptLine = 0;
    size_t callDepth = 0;
    BOOL waiting = NO, textWait = NO, timedWait = NO, skipActive = NO, autoActive = NO;
    NSString *msgLayer = @"";
    NSString *msgText = @"";
    BOOL bgmPlaying = NO, bgmLoop = NO;
    NSString *bgmFile = @"";
    int bgmGain = 0;
    size_t bgmVoiceCount = 0;
    size_t totalVoiceCount = 0;
    NSString *scrIpFile = @"";
    int scrIpBlock = 0;
    int scrIpCount = 0;
    BOOL uiActive = NO;
    size_t activeVideos = 0;
    NSMutableArray *emoteIds = [NSMutableArray array];
    int renderW = s.stage_w, renderH = s.stage_h;
    int visibleLayers = 0;
    NSMutableArray *layerSample = [NSMutableArray array];

    if (s.ctx && s.ctx->Started()) {
        const auto &runner = s.ctx->runner();
        auto &lua = s.ctx->lua();
        const auto &comp = s.ctx->compositor();
        scriptFile = [NSString stringWithUTF8String:runner.CurrentFile().c_str()] ?: @"";
        scriptLine = static_cast<int>(runner.CurrentIndex());
        callDepth = runner.StackEntries().size();
        waiting = lua.IsWaiting();
        textWait = lua.TextWaitActive();
        timedWait = lua.TimedWaitActive();
        skipActive = lua.SkipActive();
        autoActive = lua.AutoModeActive();
        msgLayer = [NSString stringWithUTF8String:lua.ActiveMessageLayer().c_str()] ?: @"";
        msgText = [NSString stringWithUTF8String:lua.ActiveMessageText().c_str()] ?: @"";
        activeVideos = lua.ActiveVideoCount();
        for (const auto &eid : lua.ActiveEmoteIds()) {
            [emoteIds addObject:([NSString stringWithUTF8String:eid.c_str()] ?: @"")];
        }
        std::string bf;
        bool bl = false;
        int bg = 0;
        if (s.ctx->sounds().GetPlayingChannelInfo("bgm", &bf, &bl, &bg)) {
            bgmPlaying = YES;
            bgmFile = [NSString stringWithUTF8String:bf.c_str()] ?: @"";
            bgmLoop = bl;
            bgmGain = bg;
        }
        bgmVoiceCount = s.ctx->sounds().ActiveVoiceCount("bgm");
        totalVoiceCount = s.ctx->sounds().ActiveVoiceCount("");
        if (lua_State *L = lua.state()) {
            const int top = lua_gettop(L);
            lua_getglobal(L, "scr");
            if (lua_istable(L, -1)) {
                lua_getfield(L, -1, "ip");
                if (lua_istable(L, -1)) {
                    lua_getfield(L, -1, "file");
                    if (lua_type(L, -1) == LUA_TSTRING) {
                        const char *f = lua_tostring(L, -1);
                        if (f) scrIpFile = [NSString stringWithUTF8String:f] ?: @"";
                    }
                    lua_pop(L, 1);
                    lua_getfield(L, -1, "block");
                    if (lua_type(L, -1) == LUA_TNUMBER) {
                        scrIpBlock = static_cast<int>(lua_tointeger(L, -1));
                    }
                    lua_pop(L, 1);
                    lua_getfield(L, -1, "count");
                    if (lua_type(L, -1) == LUA_TNUMBER) {
                        scrIpCount = static_cast<int>(lua_tointeger(L, -1));
                    }
                    lua_pop(L, 1);
                }
                lua_pop(L, 1);
            }
            lua_pop(L, 1);
            lua_getglobal(L, "flg");
            if (lua_istable(L, -1)) {
                lua_getfield(L, -1, "ui");
                uiActive = !lua_isnil(L, -1);
                lua_pop(L, 1);
            }
            lua_pop(L, 1);
            lua_settop(L, top);
        }
        renderW = comp.RenderWidth();
        renderH = comp.RenderHeight();
        for (const auto &l : comp.Layers()) {
            float ex = 0, ey = 0, ew = 0, eh = 0, ea = 0;
            bool ev = false;
            comp.EffectiveRect(l, &ex, &ey, &ew, &eh, &ea, &ev);
            if (!ev || ea <= 0.001f || (!l.texture && l.glyphs.empty())) continue;
            ++visibleLayers;
            if (layerSample.count < 40) {
                [layerSample addObject:@{
                    @"id" : ([NSString stringWithUTF8String:l.id.c_str()] ?: @""),
                    @"source" : ([NSString stringWithUTF8String:l.source_file.c_str()] ?: @""),
                    @"x" : @(ex),
                    @"y" : @(ey),
                    @"w" : @(ew),
                    @"h" : @(eh),
                    @"alpha" : @(ea)
                }];
            }
        }
    }

    NSMutableArray *saveFiles = [NSMutableArray array];
    std::error_code ec;
    for (const auto &e : fs::directory_iterator(s.save_dir, ec)) {
        if (!ec && e.is_regular_file(ec)) {
            [saveFiles addObject:([NSString stringWithUTF8String:e.path().filename().c_str()] ?: @"")];
        }
    }
    [saveFiles sortUsingSelector:@selector(compare:)];

    NSMutableArray *backupZips = [NSMutableArray array];
    for (const auto &e : fs::directory_iterator(s.backup_dir, ec)) {
        if (!ec && e.is_regular_file(ec)) {
            [backupZips addObject:([NSString stringWithUTF8String:e.path().filename().c_str()] ?: @"")];
        }
    }
    [backupZips sortUsingSelector:@selector(compare:)];

    return @{
        @"frame" : @(s.frame_index),
        @"gl_renderer" : ([NSString stringWithUTF8String:s.gl_renderer_str.c_str()] ?: @""),
        @"audio_master_muted" : @(s.ctx ? s.ctx->audio().IsMasterMuted() : true),
        @"stage_w" : @(s.stage_w),
        @"stage_h" : @(s.stage_h),
        @"render_w" : @(renderW),
        @"render_h" : @(renderH),
        @"pt_w" : @(s.pt_w),
        @"pt_h" : @(s.pt_h),
        @"fb_w" : @(s.fb_w),
        @"fb_h" : @(s.fb_h),
        @"top_inset_pt" : @(s.top_inset_pt),
        @"limit_60fps" : @(s.limit_60fps),
        @"fullscreen" : @(s.qa_fullscreen),
        @"last_pacer_fps" : @(s.last_pacer_fps),
        @"last_screenshot_path" : ([NSString stringWithUTF8String:s.last_screenshot_path.c_str()] ?: @""),
        @"script_file" : scriptFile,
        @"script_line" : @(scriptLine),
        @"call_depth" : @(callDepth),
        @"waiting" : @(waiting),
        @"text_wait" : @(textWait),
        @"timed_wait" : @(timedWait),
        @"skip_active" : @(skipActive),
        @"auto_active" : @(autoActive),
        @"active_msg_layer" : msgLayer,
        @"active_msg_text" : msgText,
        @"bgm_playing" : @(bgmPlaying),
        @"bgm_file" : bgmFile,
        @"bgm_loop" : @(bgmLoop),
        @"bgm_gain" : @(bgmGain),
        @"bgm_voice_count" : @(bgmVoiceCount),
        @"total_voice_count" : @(totalVoiceCount),
        @"scr_ip_file" : scrIpFile,
        @"scr_ip_block" : @(scrIpBlock),
        @"scr_ip_count" : @(scrIpCount),
        @"ui_active" : @(uiActive),
        @"active_video_count" : @(activeVideos),
        @"active_emotes" : emoteIds,
        @"visible_layer_count" : @(visibleLayers),
        @"visible_layers" : layerSample,
        @"save_files" : saveFiles,
        @"backup_zips" : backupZips,
        @"menu_audit" : BuildMenuAuditDictionary(),
        @"last_dialog" : @{
            @"occurred" : @(s.last_dialog.occurred),
            @"title" : ([NSString stringWithUTF8String:s.last_dialog.title.c_str()] ?: @""),
            @"message" : ([NSString stringWithUTF8String:s.last_dialog.message.c_str()] ?: @""),
            @"initial_prefill" : ([NSString stringWithUTF8String:s.last_dialog.initial_prefill.c_str()] ?: @""),
            @"textfieldsize" : @(s.last_dialog.textfieldsize),
            @"submitted_raw" : ([NSString stringWithUTF8String:s.last_dialog.submitted_raw.c_str()] ?: @""),
            @"result_truncated" : ([NSString stringWithUTF8String:s.last_dialog.result_truncated.c_str()] ?: @""),
            @"accepted" : @(s.last_dialog.accepted)
        }
    };
}

bool WriteStateJsonFile(const HostSession &s, const fs::path &out_path) {
    @autoreleasepool {
        NSDictionary *dict = BuildEngineStateDictionary(s);
        NSError *err = nil;
        NSData *data = [NSJSONSerialization dataWithJSONObject:dict
                                                       options:NSJSONWritingPrettyPrinted
                                                         error:&err];
        if (!data || err) return false;
        return AtomicWriteBytes(out_path,
                                reinterpret_cast<const uint8_t *>(data.bytes),
                                static_cast<size_t>(data.length));
    }
}

fs::path ResolveQaOutputPath(const std::string &raw, const fs::path &qa_out_dir) {
    fs::path p(raw);
    if (p.is_relative() && !qa_out_dir.empty()) {
        return qa_out_dir / p;
    }
    return p;
}

bool FindVisibleLayerCenter(const HostSession &s, const std::string &id_query,
                            float *out_sx, float *out_sy) {
    if (!s.ctx || !s.ctx->Started()) return false;
    const auto &comp = s.ctx->compositor();
    for (int pass = 0; pass < 2; ++pass) {
        for (auto it = comp.Layers().rbegin(); it != comp.Layers().rend(); ++it) {
            const bool match = (pass == 0)
                ? (it->id == id_query)
                : (it->id.find(id_query) != std::string::npos);
            if (!match) continue;
            float ex = 0, ey = 0, ew = 0, eh = 0, ea = 0;
            bool ev = false;
            comp.EffectiveRect(*it, &ex, &ey, &ew, &eh, &ea, &ev);
            if (!ev || ew <= 0.f || eh <= 0.f) continue;
            *out_sx = ex + ew * 0.5f;
            *out_sy = ey + eh * 0.5f;
            return true;
        }
    }
    return false;
}

bool RunQaOffscreenSession(HostSession &s, AmakanoAppController *ctrl,
                           OffscreenMetalContext &gl,
                           const std::string &qa_script_path,
                           const fs::path &qa_out_dir,
                           const std::string &state_json_path) {
    auto step_frames = [&](int count, double dt_ms) -> bool {
        for (int i = 0; i < count; ++i) {
            if (g_qa_sigterm_received) {
                artc::Log(artc::kLogInfo,
                          "qa: SIGTERM/SIGINT received, flushing system data and exiting cleanly");
                s.exit_code = 0;
                s.exit_requested = true;
                return true;
            }
            const int want_w = std::max(1, static_cast<int>(std::lround(s.fb_w)));
            const int want_h = std::max(1, static_cast<int>(std::lround(s.fb_h)));
            if (!gl.ResizeSurface(want_w, want_h)) {
                s.exit_code = 1;
                return false;
            }
            s.Tick(s.fb_w, s.fb_h, s.pt_w, s.pt_h, s.top_inset_pt, dt_ms);
            if (g_qa_sigterm_received) {
                artc::Log(artc::kLogInfo,
                          "qa: SIGTERM/SIGINT received, flushing system data and exiting cleanly");
                s.exit_code = 0;
                s.exit_requested = true;
                return true;
            }
            if (s.exit_requested) {
                return s.exit_code == 0;
            }
        }
        return s.exit_code == 0;
    };

    if (qa_script_path.empty()) {
        const long long target = (s.exit_at_frame > 0) ? s.exit_at_frame : 60;
        s.exit_at_frame = target;
        while (!s.exit_requested && s.frame_index < target) {
            if (!step_frames(1, 16.6667)) break;
        }
        if (s.exit_code == 0) s.FlushSystemDataOnExit();
        if (!state_json_path.empty()) {
            if (!WriteStateJsonFile(s, ResolveQaOutputPath(state_json_path, qa_out_dir))) {
                s.exit_code = 1;
            }
        }
        return s.exit_code == 0;
    }

    NSData *jsonBytes = [NSData dataWithContentsOfFile:
        [NSString stringWithUTF8String:qa_script_path.c_str()]];
    if (!jsonBytes) {
        std::fprintf(stderr, "QA ERROR: cannot read --qa-script %s\n", qa_script_path.c_str());
        s.exit_code = 1;
        return false;
    }
    NSError *jsonErr = nil;
    id rootObj = [NSJSONSerialization JSONObjectWithData:jsonBytes options:0 error:&jsonErr];
    NSArray *steps = nil;
    if ([rootObj isKindOfClass:[NSArray class]]) {
        steps = (NSArray *)rootObj;
    } else if ([rootObj isKindOfClass:[NSDictionary class]] &&
               [((NSDictionary *)rootObj)[@"steps"] isKindOfClass:[NSArray class]]) {
        steps = ((NSDictionary *)rootObj)[@"steps"];
    }
    if (!steps || jsonErr) {
        std::fprintf(stderr, "QA ERROR: invalid JSON in %s\n", qa_script_path.c_str());
        s.exit_code = 1;
        return false;
    }

    // Boot frame 1 if not yet booted so layers/Lua exist before action ops.
    if (!s.booted && !step_frames(1, 16.6667)) return false;

    auto fail_qa = [&](const std::string &why) -> bool {
        artc::Log(artc::kLogError, "QA ASSERT FAIL: " + why);
        std::fprintf(stderr, "QA ASSERT FAIL: %s\n", why.c_str());
        s.exit_code = 1;
        s.exit_requested = true;
        return false;
    };

    for (id item in steps) {
        if (s.exit_requested || g_qa_sigterm_received) {
            if (g_qa_sigterm_received) {
                s.exit_code = 0;
                s.exit_requested = true;
            }
            break;
        }
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *cmd = (NSDictionary *)item;
        const std::string op = [cmd[@"op"] isKindOfClass:[NSString class]]
            ? [cmd[@"op"] UTF8String]
            : "";

        if (op == "frames") {
            const int n = cmd[@"count"] ? [cmd[@"count"] intValue] : 1;
            const double dt = cmd[@"dt_ms"] ? [cmd[@"dt_ms"] doubleValue] : 16.6667;
            if (!step_frames(std::max(1, n), dt)) return false;
        } else if (op == "wait_until") {
            const int maxF = cmd[@"max_frames"] ? [cmd[@"max_frames"] intValue] : 600;
            const double dt = cmd[@"dt_ms"] ? [cmd[@"dt_ms"] doubleValue] : 16.6667;
            const std::string wantScript = [cmd[@"script_contains"] isKindOfClass:[NSString class]]
                ? [cmd[@"script_contains"] UTF8String] : "";
            const std::string wantLayer = [cmd[@"layer_exists"] isKindOfClass:[NSString class]]
                ? [cmd[@"layer_exists"] UTF8String] : "";
            const std::string wantLayerAbsent = [cmd[@"layer_absent"] isKindOfClass:[NSString class]]
                ? [cmd[@"layer_absent"] UTF8String] : "";
            const bool wantText = cmd[@"text_nonempty"] ? [cmd[@"text_nonempty"] boolValue] : false;
            const bool checkWaiting = cmd[@"waiting"] != nil;
            const bool wantWaiting = checkWaiting ? [cmd[@"waiting"] boolValue] : false;
            const bool checkTextWait = cmd[@"text_wait"] != nil;
            const bool wantTextWait = checkTextWait ? [cmd[@"text_wait"] boolValue] : false;
            const bool checkTimedWait = cmd[@"timed_wait"] != nil;
            const bool wantTimedWait = checkTimedWait ? [cmd[@"timed_wait"] boolValue] : false;

            bool matched = false;
            for (int i = 0; i < maxF; ++i) {
                bool ok = (s.ctx && s.ctx->Started());
                if (ok && !wantScript.empty()) {
                    ok = s.ctx->runner().CurrentFile().find(wantScript) != std::string::npos;
                }
                if (ok && !wantLayer.empty()) {
                    float lx = 0, ly = 0;
                    ok = FindVisibleLayerCenter(s, wantLayer, &lx, &ly);
                }
                if (ok && !wantLayerAbsent.empty()) {
                    float lx = 0, ly = 0;
                    ok = !FindVisibleLayerCenter(s, wantLayerAbsent, &lx, &ly);
                }
                if (ok && wantText) {
                    ok = !s.ctx->lua().ActiveMessageText().empty();
                }
                if (ok && checkWaiting) {
                    ok = (s.ctx->lua().IsWaiting() == wantWaiting);
                }
                if (ok && checkTextWait) {
                    ok = (s.ctx->lua().TextWaitActive() == wantTextWait);
                }
                if (ok && checkTimedWait) {
                    ok = (s.ctx->lua().TimedWaitActive() == wantTimedWait);
                }
                if (ok) {
                    matched = true;
                    break;
                }
                if (!step_frames(1, dt)) return false;
                if (s.exit_requested) break;
            }
            if (s.exit_requested) break;
            if (!matched) {
                return fail_qa("wait_until timed out after " + std::to_string(maxF) + " frames");
            }
        } else if (op == "move") {
            float px = 0, py = 0;
            if (cmd[@"view_x"] != nil && cmd[@"view_y"] != nil) {
                px = [cmd[@"view_x"] floatValue];
                py = [cmd[@"view_y"] floatValue];
            } else {
                const float sx = [cmd[@"x"] floatValue];
                const float sy = [cmd[@"y"] floatValue];
                s.StageToViewPoint(sx, sy, &px, &py);
            }
            s.Pointer(px, py, true, false);
            if (!step_frames(cmd[@"settle_frames"] ? [cmd[@"settle_frames"] intValue] : 2, 16.6667)) return false;
        } else if (op == "click") {
            const int button = cmd[@"button"] ? [cmd[@"button"] intValue] : 1;
            const int settle = cmd[@"settle_frames"] ? [cmd[@"settle_frames"] intValue] : 4;
            if (button == 2) {
                s.Key(2, true);
                if (!step_frames(2, 16.6667)) return false;
                s.Key(2, false);
                if (!step_frames(settle, 16.6667)) return false;
            } else {
                float px = 0, py = 0;
                if ([cmd[@"layer"] isKindOfClass:[NSString class]]) {
                    float sx = 0, sy = 0;
                    const std::string lid = [cmd[@"layer"] UTF8String];
                    if (!FindVisibleLayerCenter(s, lid, &sx, &sy)) {
                        return fail_qa("click layer not visible: " + lid);
                    }
                    s.StageToViewPoint(sx, sy, &px, &py);
                } else if (cmd[@"view_x"] != nil && cmd[@"view_y"] != nil) {
                    px = [cmd[@"view_x"] floatValue];
                    py = [cmd[@"view_y"] floatValue];
                } else {
                    const float sx = [cmd[@"x"] floatValue];
                    const float sy = [cmd[@"y"] floatValue];
                    s.StageToViewPoint(sx, sy, &px, &py);
                }
                s.Pointer(px, py, true, false);
                if (!step_frames(2, 16.6667)) return false;
                s.Pointer(px, py, false, true);
                s.Pointer(px, py, false, false);
                if (!step_frames(settle, 16.6667)) return false;
            }
        } else if (op == "drag") {
            float px0 = 0, py0 = 0, px1 = 0, py1 = 0;
            s.StageToViewPoint([cmd[@"from_x"] floatValue], [cmd[@"from_y"] floatValue], &px0, &py0);
            s.StageToViewPoint([cmd[@"to_x"] floatValue], [cmd[@"to_y"] floatValue], &px1, &py1);
            const int n = std::max(2, cmd[@"steps"] ? [cmd[@"steps"] intValue] : 5);
            s.Pointer(px0, py0, true, false);
            if (!step_frames(1, 16.6667)) return false;
            s.Pointer(px0, py0, false, true);
            if (!step_frames(1, 16.6667)) return false;
            for (int i = 1; i <= n; ++i) {
                const float t = float(i) / float(n);
                s.Pointer(px0 + (px1 - px0) * t, py0 + (py1 - py0) * t, true, true);
                if (!step_frames(1, 16.6667)) return false;
            }
            s.Pointer(px1, py1, false, false);
            if (!step_frames(3, 16.6667)) return false;
        } else if (op == "key") {
            int gk = cmd[@"code"] ? [cmd[@"code"] intValue] : 0;
            if (gk == 0 && cmd[@"mac_keycode"] != nil) {
                gk = KeyCodeForPhysicalKey(static_cast<unsigned short>([cmd[@"mac_keycode"] intValue]));
            }
            const int hold = std::max(1, cmd[@"hold_frames"] ? [cmd[@"hold_frames"] intValue] : 2);
            const int settle = std::max(1, cmd[@"settle_frames"] ? [cmd[@"settle_frames"] intValue] : 3);
            if (gk > 0) {
                s.Key(gk, true);
                if (!step_frames(hold, 16.6667)) return false;
                s.Key(gk, false);
                if (!step_frames(settle, 16.6667)) return false;
            }
        } else if (op == "scroll") {
            const double dy = cmd[@"delta_y"] ? [cmd[@"delta_y"] doubleValue] : -30.0;
            const bool precise = cmd[@"precise"] ? [cmd[@"precise"] boolValue] : true;
            const int count = std::max(1, cmd[@"count"] ? [cmd[@"count"] intValue] : 1);
            for (int i = 0; i < count; ++i) {
                s.ProcessScrollDelta(s.qa_scroll_accum_y, dy, precise);
                if (!step_frames(3, 16.6667)) return false;
            }
        } else if (op == "queue_dialog") {
            QueuedDialogAnswer ans;
            ans.accept = cmd[@"accept"] ? [cmd[@"accept"] boolValue] : true;
            if ([cmd[@"text"] isKindOfClass:[NSString class]]) {
                ans.has_text = true;
                ans.text = [cmd[@"text"] UTF8String];
            }
            {
                std::lock_guard<std::mutex> lk(s.mutex);
                s.qa_dialog_queue.push_back(std::move(ans));
            }
        } else if (op == "eval_lua") {
            if ([cmd[@"code"] isKindOfClass:[NSString class]] && s.ctx && s.ctx->Started()) {
                if (!s.ctx->lua().DoString([cmd[@"code"] UTF8String], "qa-eval")) {
                    return fail_qa(std::string("eval_lua failed: ") + [cmd[@"code"] UTF8String]);
                }
            }
        } else if (op == "set_viewport") {
            const float ptw = cmd[@"pt_w"] ? [cmd[@"pt_w"] floatValue] : s.pt_w;
            const float pth = cmd[@"pt_h"] ? [cmd[@"pt_h"] floatValue] : s.pt_h;
            const float sc = cmd[@"scale"] ? [cmd[@"scale"] floatValue] : 2.0f;
            const float top = cmd[@"safe_top_pt"] ? [cmd[@"safe_top_pt"] floatValue] : 0.0f;
            s.pt_w = std::max(1.0f, ptw);
            s.pt_h = std::max(1.0f, pth);
            s.fb_w = std::round(s.pt_w * sc);
            s.fb_h = std::round(s.pt_h * sc);
            s.top_inset_pt = std::max(0.0f, top);
            s.drawn_rev = ~0ull;
            if (!step_frames(1, 16.6667)) return false;
        } else if (op == "menu_action") {
            const std::string act = [cmd[@"action"] isKindOfClass:[NSString class]]
                ? [cmd[@"action"] UTF8String] : "";
            if (act == "unlock_full_cg") {
                [ctrl onUnlockFullCg:nil];
                if (!step_frames(5, 16.6667)) return false;
            } else if (act == "import_pc_saves") {
                const std::string src = [cmd[@"src_dir"] isKindOfClass:[NSString class]]
                    ? [cmd[@"src_dir"] UTF8String]
                    : (fs::path(s.game_dir) / "savedata_chs").string();
                std::string errMsg;
                if (!s.ImportPcSavesFromDirectory(fs::path(src), nullptr, nullptr, nullptr, errMsg)) {
                    if (cmd[@"expect_error"] && [cmd[@"expect_error"] boolValue]) {
                        artc::Log(artc::kLogInfo, "qa: expected import rejection: " + errMsg);
                    } else {
                        return fail_qa("import_pc_saves failed: " + errMsg);
                    }
                } else {
                    if (cmd[@"expect_error"] && [cmd[@"expect_error"] boolValue]) {
                        return fail_qa("import_pc_saves unexpectedly succeeded on invalid dir");
                    }
                    if (!step_frames(5, 16.6667)) return false;
                }
            } else if (act == "backup_saves") {
                [ctrl onBackupCurrentSaves:nil];
            } else if (act == "stage_1080p") {
                [ctrl onStage1080:nil];
                if (!step_frames(2, 16.6667)) return false;
            } else if (act == "stage_4k") {
                [ctrl onStage4K:nil];
                if (!step_frames(2, 16.6667)) return false;
            } else if (act == "toggle_limit60") {
                [ctrl onToggleLimit60:nil];
            } else if (act == "toggle_fullscreen") {
                [ctrl onToggleFullScreen:nil];
                if (!step_frames(2, 16.6667)) return false;
            } else if (act == "preset_1280x720") {
                [ctrl onPreset1280x720:nil];
                if (!step_frames(2, 16.6667)) return false;
            } else if (act == "fit_screen") {
                [ctrl onWindowFitScreen:nil];
                if (!step_frames(2, 16.6667)) return false;
            } else if (act == "take_screenshot") {
                [ctrl onTakeScreenshot:nil];
                if (!step_frames(2, 16.6667)) return false;
            } else {
                return fail_qa("unknown menu_action: " + act);
            }
        } else if (op == "interrupt_cycle") {
            s.Key(17, true);
            if (!step_frames(1, 16.6667)) return false;
            [ctrl simulateInterruptSuspend:YES];
            if (s.ctx && s.ctx->Started()) {
                // Key 17 (Ctrl skip) must have been immediately released on suspend!
                if (!s.ctx->lua().DoString("assert(not e:isDown(17))", "qa-suspend-keycheck")) {
                    return fail_qa("Ctrl key 17 remained stuck down across suspend");
                }
            }
            [ctrl simulateInterruptSuspend:NO];
            if (!step_frames(2, 16.6667)) return false;
        } else if (op == "benchmark_60fps") {
            const int n = std::max(10, cmd[@"frames"] ? [cmd[@"frames"] intValue] : 60);
            const int simMax = cmd[@"simulated_max_fps"] ? [cmd[@"simulated_max_fps"] intValue] : 120;
            s.pacer.Reset();
            for (int w = 0; w < 3; ++w) {
                s.pacer.Pace(s.limit_60fps, simMax);
                s.PresentToDefaultFramebuffer();
                glFlush();
            }
            const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            for (int i = 0; i < n; ++i) {
                s.pacer.Pace(s.limit_60fps, simMax);
                if (!s.Tick(s.fb_w, s.fb_h, s.pt_w, s.pt_h, s.top_inset_pt, 16.6667)) {
                    s.PresentToDefaultFramebuffer();
                }
                glFlush();
            }
            const uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            const double sec = double(t1 - t0) / 1e9;
            s.last_pacer_fps = (sec > 0.0) ? (double(n) / sec) : 0.0;
            artc::Log(artc::kLogInfo, "qa: benchmark_60fps measured " +
                                          std::to_string(s.last_pacer_fps) + " FPS");
        } else if (op == "snapshot") {
            const std::string rel = [cmd[@"path"] isKindOfClass:[NSString class]]
                ? [cmd[@"path"] UTF8String] : "snapshot.png";
            const std::string src = [cmd[@"source"] isKindOfClass:[NSString class]]
                ? [cmd[@"source"] UTF8String] : "stage";
            const fs::path dst = ResolveQaOutputPath(rel, qa_out_dir);
            const bool ok = (src == "fbo0")
                ? s.SaveDefaultFramebufferPng(dst)
                : s.SaveStagePng(dst);
            if (!ok) return fail_qa("snapshot failed: " + dst.string());
        } else if (op == "dump_state") {
            const std::string rel = [cmd[@"path"] isKindOfClass:[NSString class]]
                ? [cmd[@"path"] UTF8String] : "state.json";
            const fs::path dst = ResolveQaOutputPath(rel, qa_out_dir);
            if (!WriteStateJsonFile(s, dst)) return fail_qa("dump_state failed: " + dst.string());
        } else if (op == "assert") {
            if ([cmd[@"gl_renderer_contains"] isKindOfClass:[NSString class]]) {
                const std::string sub = [cmd[@"gl_renderer_contains"] UTF8String];
                if (s.gl_renderer_str.find(sub) == std::string::npos) {
                    return fail_qa("gl_renderer '" + s.gl_renderer_str + "' missing '" + sub + "'");
                }
            }
            if (cmd[@"stage_w"] != nil && s.stage_w != [cmd[@"stage_w"] intValue]) {
                return fail_qa("stage_w mismatch");
            }
            if (cmd[@"stage_h"] != nil && s.stage_h != [cmd[@"stage_h"] intValue]) {
                return fail_qa("stage_h mismatch");
            }
            if (cmd[@"render_w"] != nil && s.ctx &&
                s.ctx->compositor().RenderWidth() != [cmd[@"render_w"] intValue]) {
                return fail_qa("render_w mismatch: got " +
                               std::to_string(s.ctx->compositor().RenderWidth()));
            }
            if (cmd[@"render_h"] != nil && s.ctx &&
                s.ctx->compositor().RenderHeight() != [cmd[@"render_h"] intValue]) {
                return fail_qa("render_h mismatch: got " +
                               std::to_string(s.ctx->compositor().RenderHeight()));
            }
            if (cmd[@"bgm_playing"] != nil) {
                const bool want = [cmd[@"bgm_playing"] boolValue];
                std::string bf;
                const bool got = s.ctx && s.ctx->sounds().GetPlayingChannelInfo("bgm", &bf, nullptr, nullptr);
                if (got != want) {
                    return fail_qa(std::string("bgm_playing mismatch: got ") + (got ? "true" : "false"));
                }
            }
            if ([cmd[@"bgm_contains"] isKindOfClass:[NSString class]]) {
                std::string bf;
                const bool got = s.ctx && s.ctx->sounds().GetPlayingChannelInfo("bgm", &bf, nullptr, nullptr);
                const std::string sub = [cmd[@"bgm_contains"] UTF8String];
                if (!got || bf.find(sub) == std::string::npos) {
                    return fail_qa("bgm_file '" + bf + "' missing '" + sub + "'");
                }
            }
            if (cmd[@"text_nonempty"] != nil && [cmd[@"text_nonempty"] boolValue]) {
                if (!s.ctx || s.ctx->lua().ActiveMessageText().empty()) {
                    return fail_qa("expected non-empty active message text");
                }
            }
            if ([cmd[@"script_contains"] isKindOfClass:[NSString class]]) {
                const std::string sub = [cmd[@"script_contains"] UTF8String];
                const std::string cur = s.ctx ? s.ctx->runner().CurrentFile() : "";
                if (cur.find(sub) == std::string::npos) {
                    return fail_qa("script_file '" + cur + "' missing '" + sub + "'");
                }
            }
            if ([cmd[@"save_file_exists"] isKindOfClass:[NSString class]]) {
                const fs::path sf = s.save_dir / [cmd[@"save_file_exists"] UTF8String];
                std::error_code ec;
                if (!fs::is_regular_file(sf, ec) || fs::file_size(sf, ec) == 0) {
                    return fail_qa("save file missing or empty: " + sf.string());
                }
            }
            if (cmd[@"backup_zip_count_min"] != nil) {
                const int minZ = [cmd[@"backup_zip_count_min"] intValue];
                int cnt = 0;
                std::error_code ec;
                for (const auto &e : fs::directory_iterator(s.backup_dir, ec)) {
                    if (!ec && e.is_regular_file(ec) && e.path().extension() == ".zip") ++cnt;
                }
                if (cnt < minZ) {
                    return fail_qa("backup zip count " + std::to_string(cnt) +
                                   " < " + std::to_string(minZ));
                }
            }
            if ([cmd[@"dialog_prefill_equals"] isKindOfClass:[NSString class]]) {
                const std::string want = [cmd[@"dialog_prefill_equals"] UTF8String];
                if (!s.last_dialog.occurred || s.last_dialog.initial_prefill != want) {
                    return fail_qa("dialog prefill '" + s.last_dialog.initial_prefill +
                                   "' != '" + want + "'");
                }
            }
            if ([cmd[@"dialog_result_equals"] isKindOfClass:[NSString class]]) {
                const std::string want = [cmd[@"dialog_result_equals"] UTF8String];
                if (!s.last_dialog.occurred || s.last_dialog.result_truncated != want) {
                    return fail_qa("dialog result '" + s.last_dialog.result_truncated +
                                   "' != '" + want + "'");
                }
            }
            if (cmd[@"pacer_fps_min"] != nil &&
                s.last_pacer_fps < [cmd[@"pacer_fps_min"] doubleValue]) {
                return fail_qa("pacer FPS too low: " + std::to_string(s.last_pacer_fps));
            }
            if (cmd[@"pacer_fps_max"] != nil &&
                s.last_pacer_fps > [cmd[@"pacer_fps_max"] doubleValue]) {
                return fail_qa("pacer FPS too high: " + std::to_string(s.last_pacer_fps));
            }
            if (cmd[@"menu_chinese_clean"] != nil && [cmd[@"menu_chinese_clean"] boolValue]) {
                NSDictionary *ma = BuildMenuAuditDictionary();
                if ([ma[@"fullscreen_item_count"] intValue] != 1 ||
                    ![ma[@"has_paste_cmd_v"] boolValue] ||
                    ![ma[@"has_minimize_opt_cmd_m"] boolValue] ||
                    [ma[@"has_english_residue"] boolValue]) {
                    return fail_qa("menu_audit failed Chinese/uniqueness contract");
                }
            }
            if ([cmd[@"lua_expr"] isKindOfClass:[NSString class]] && s.ctx && s.ctx->Started()) {
                const std::string expr = std::string("assert(") + [cmd[@"lua_expr"] UTF8String] + ")";
                if (!s.ctx->lua().DoString(expr, "qa-assert")) {
                    return fail_qa("lua_expr failed: " + expr);
                }
            }
        } else if (op == "wait_sigterm") {
            if ([cmd[@"ready_path"] isKindOfClass:[NSString class]]) {
                const fs::path rp = ResolveQaOutputPath([cmd[@"ready_path"] UTF8String], qa_out_dir);
                const char one = '1';
                (void)AtomicWriteBytes(rp, reinterpret_cast<const uint8_t *>(&one), 1);
            }
            const int max_ms = cmd[@"max_ms"] ? [cmd[@"max_ms"] intValue] : 10000;
            int elapsed_ms = 0;
            while (!g_qa_sigterm_received && !s.exit_requested && elapsed_ms < max_ms) {
                if (!step_frames(1, 16.6667)) return false;
                if (g_qa_sigterm_received || s.exit_requested) break;
                usleep(10000);
                elapsed_ms += 10;
            }
            if (!g_qa_sigterm_received && !s.exit_requested) {
                return fail_qa("wait_sigterm timed out without receiving SIGTERM");
            }
            s.exit_code = 0;
            s.exit_requested = true;
            break;
        } else if (op == "exit") {
            s.exit_code = cmd[@"code"] ? [cmd[@"code"] intValue] : 0;
            if (s.exit_code == 0) s.FlushSystemDataOnExit();
            s.exit_requested = true;
            break;
        } else if (!op.empty()) {
            return fail_qa("unknown QA op: " + op);
        }
    }

    if (s.exit_code == 0) s.FlushSystemDataOnExit();
    if (!state_json_path.empty()) {
        if (!WriteStateJsonFile(s, ResolveQaOutputPath(state_json_path, qa_out_dir))) {
            return fail_qa("failed writing --state-json " + state_json_path);
        }
    }
    return s.exit_code == 0;
}

} // namespace

// ---------------------------------------------------------------------------
// Main Entry Point
// ---------------------------------------------------------------------------

int main(int argc, char **argv) {
    @autoreleasepool {
        setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);
        id<NSObject> latencyActivity = [[NSProcessInfo processInfo]
            beginActivityWithOptions:(NSActivityUserInitiatedAllowingIdleSystemSleep |
                                      NSActivityLatencyCritical)
                              reason:@"Steady 60 FPS frame pacing"];
        (void)latencyActivity;

        auto session = std::make_unique<HostSession>();
        session->qa_offscreen = EnvTruthy("AMAKANO3_QA_OFFSCREEN") || EnvTruthy("ARTC_HEADLESS_QA");

        std::string explicit_game_dir;
        std::string explicit_save_dir;
        std::string qa_script_path;
        std::string qa_out_dir_str;
        std::string state_json_path;
        std::string os_id = "windows";

        for (int i = 1; i < argc; ++i) {
            const std::string arg = argv[i] ? argv[i] : "";
            if (arg == "--help") {
                std::fprintf(stderr,
                             "用法: Amakano3 [游戏目录] [--os windows|android] [--save-dir 路径]\n"
                             "               [--headless-qa] [--qa-script path.json] [--qa-out dir]\n"
                             "               [--frames N] [--tap x,y@frame] [--rtap x,y@frame]\n"
                             "               [--snapshot out.png@frame | frame:out.png]\n"
                             "               [--state-json out.json]\n");
                return 0;
            } else if (arg == "--headless-qa") {
                session->qa_offscreen = true;
            } else if (arg == "--qa-script" && i + 1 < argc) {
                session->qa_offscreen = true;
                qa_script_path = argv[++i];
            } else if (arg == "--qa-out" && i + 1 < argc) {
                qa_out_dir_str = argv[++i];
            } else if (arg == "--state-json" && i + 1 < argc) {
                state_json_path = argv[++i];
            } else if (arg == "--os" && i + 1 < argc) {
                os_id = argv[++i];
            } else if (arg == "--save-dir" && i + 1 < argc) {
                explicit_save_dir = argv[++i];
            } else if ((arg == "--frames" || arg == "--exit-at-frame") && i + 1 < argc) {
                session->exit_at_frame = std::atoll(argv[++i]);
            } else if ((arg == "--tap" || arg == "--rtap") && i + 1 < argc) {
                const std::string val = argv[++i];
                const auto c = val.find(','), at = val.rfind('@');
                if (c != std::string::npos && at != std::string::npos && c < at) {
                    const float x = std::strtof(val.substr(0, c).c_str(), nullptr);
                    const float y = std::strtof(val.substr(c + 1, at - c - 1).c_str(), nullptr);
                    const long long fr = std::atoll(val.substr(at + 1).c_str());
                    if (fr > 0) session->scripted_taps.push_back({x, y, fr, arg == "--rtap" ? 2 : 1});
                }
            } else if (arg == "--snapshot" && i + 1 < argc) {
                const std::string val = argv[++i];
                const auto at = val.rfind('@');
                const auto colon = val.find(':');
                if (at != std::string::npos && at > 0) {
                    const std::string p = val.substr(0, at);
                    const long long fr = std::atoll(val.substr(at + 1).c_str());
                    if (fr > 0) session->snapshot_list.push_back({p, fr, false});
                } else if (colon != std::string::npos && colon > 0) {
                    const long long fr = std::atoll(val.substr(0, colon).c_str());
                    const std::string p = val.substr(colon + 1);
                    if (fr >= 0 && !p.empty()) {
                        session->snapshot_list.push_back({p, std::max(1LL, fr), false});
                    }
                }
            } else if (!arg.empty() && arg[0] != '-' && explicit_game_dir.empty()) {
                explicit_game_dir = arg;
            }
        }

        const char *env_home = std::getenv("AMAKANO3_HOME");
        const fs::path real_player_home = RealPlayerAppHome();

        // Hard safety gate: offscreen QA mode MUST specify an isolated AMAKANO3_HOME
        // that never overlaps the player's real ~/Library/Application Support/Amakano3
        // or the read-only game asset directory.
        if (session->qa_offscreen) {
            if (!env_home || env_home[0] == '\0') {
                std::fprintf(stderr,
                             "REFUSED: offscreen QA mode requires an isolated AMAKANO3_HOME "
                             "(refusing to touch %s).\n",
                             real_player_home.c_str());
                return 2;
            }
            const fs::path candidate(env_home);
            if (PathEqualsOrInside(candidate, real_player_home) ||
                PathEqualsOrInside(real_player_home, candidate) ||
                (!DefaultGameDirectory().empty() &&
                 PathEqualsOrInside(candidate, fs::path(DefaultGameDirectory())))) {
                std::fprintf(stderr,
                             "REFUSED: AMAKANO3_HOME (%s) overlaps protected real user/game path.\n",
                             env_home);
                return 2;
            }
            setenv("AMAKANO3_MUTE", "1", 1);
        }

        session->isolated_prefs = session->qa_offscreen || (env_home && env_home[0] != '\0');
        if (!session->isolated_prefs) {
            // Prevent AppKit from auto-injecting a duplicate fullscreen item into 窗口.
            [[NSUserDefaults standardUserDefaults] setBool:NO
                                                    forKey:@"NSFullScreenMenuItemEverywhere"];
            [[NSUserDefaults standardUserDefaults] registerDefaults:@{
                kPrefLimit60 : @YES,
                kPrefStageMode : @0
            }];
            session->limit_60fps = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefLimit60];
            session->stage_mode = static_cast<int>(
                [[NSUserDefaults standardUserDefaults] integerForKey:kPrefStageMode]);
        } else {
            session->limit_60fps = true;
            session->stage_mode = 0;
        }
        session->configured_stage_mode = session->stage_mode;

        if (env_home && env_home[0]) {
            session->app_home = fs::path(env_home);
        } else {
            session->app_home = real_player_home;
        }
        session->save_dir = explicit_save_dir.empty()
                                ? (session->app_home / "SaveData")
                                : fs::path(explicit_save_dir);
        session->backup_dir = session->app_home / "Backups";
        session->log_dir = session->app_home / "Logs";

        std::error_code ec;
        fs::create_directories(session->save_dir, ec);
        fs::create_directories(session->backup_dir, ec);
        fs::create_directories(session->log_dir, ec);
        if (!qa_out_dir_str.empty()) {
            fs::create_directories(fs::path(qa_out_dir_str), ec);
        }

        const fs::path log_path = session->log_dir / "engine.log";
        g_log_file = std::fopen(log_path.c_str(), "a");
        artc::SetLogSink(WriteLogLine);

        [NSApplication sharedApplication];
        if (session->qa_offscreen) {
            // Zero focus, zero Dock icon, zero visible window!
            [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
        } else {
            [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        }

        NSString *appName = AppDisplayName();
        AmakanoAppController *ctrl = [[AmakanoAppController alloc] init];
        [NSApp setDelegate:ctrl];
        InstallSimplifiedChineseMenuBar(ctrl, appName);

        if (!session->qa_offscreen) {
            NSString *iconPath = [[NSBundle mainBundle] pathForResource:@"AppIcon" ofType:@"icns"];
            if (iconPath) {
                NSImage *icon = [[NSImage alloc] initWithContentsOfFile:iconPath];
                if (icon) [NSApp setApplicationIconImage:icon];
            }
        }

        // Resolve game directory: CLI -> AMAKANO3_GAME_DIR -> UserDefaults -> default -> OpenPanel.
        std::string resolved_dir = explicit_game_dir;
        if (!IsValidGameDirectory(resolved_dir)) {
            if (const char *env_gd = std::getenv("AMAKANO3_GAME_DIR"); env_gd && env_gd[0]) {
                if (IsValidGameDirectory(env_gd)) resolved_dir = env_gd;
            }
        }
        if (!IsValidGameDirectory(resolved_dir) && !session->isolated_prefs) {
            NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kPrefGameDir];
            if (saved.length > 0 && IsValidGameDirectory([saved fileSystemRepresentation])) {
                resolved_dir = [saved fileSystemRepresentation];
            }
        }
        const std::string fallback_dir = DefaultGameDirectory();
        if (!IsValidGameDirectory(resolved_dir) && IsValidGameDirectory(fallback_dir)) {
            resolved_dir = fallback_dir;
        }
        if (session->qa_offscreen && !IsValidGameDirectory(resolved_dir)) {
            std::fprintf(stderr, "QA ERROR: valid game directory not found.\n");
            artc::SetLogSink(nullptr);
            if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
            return 1;
        }
        while (!IsValidGameDirectory(resolved_dir)) {
            NSString *picked = PromptForGameDirectory(nil);
            if (!picked) {
                artc::SetLogSink(nullptr);
                if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
                return 1;
            }
            resolved_dir = [picked fileSystemRepresentation];
        }
        {
            std::error_code canon_ec;
            const fs::path canon = fs::weakly_canonical(fs::path(resolved_dir), canon_ec);
            if (!canon_ec && !canon.empty()) resolved_dir = canon.string();
        }
        session->SavePrefString(kPrefGameDir, [NSString stringWithUTF8String:resolved_dir.c_str()]);
        session->game_dir = resolved_dir;

        if (!session->Open(os_id)) {
            if (!session->qa_offscreen) {
                NSAlert *err = [[NSAlert alloc] init];
                err.alertStyle = NSAlertStyleCritical;
                err.messageText = @"无法加载《甜蜜女友3》资源封包";
                err.informativeText = @"请检查游戏目录下 Amakano3.pfs 与分卷是否完整且具备读取权限。";
                [err addButtonWithTitle:@"退出"];
                [err runModal];
            } else {
                std::fprintf(stderr, "QA ERROR: PackManager::Open failed for %s\n",
                             resolved_dir.c_str());
            }
            artc::SetLogSink(nullptr);
            if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
            return 1;
        }
        g_session = session.get();

        // Dedicated windowless offscreen Metal EGL pbuffer QA path:
        if (session->qa_offscreen) {
            struct sigaction sa{};
            sa.sa_handler = HandleQaTerminationSignal;
            sigemptyset(&sa.sa_mask);
            sa.sa_flags = 0;
            sigaction(SIGTERM, &sa, nullptr);
            sigaction(SIGINT, &sa, nullptr);

            session->pt_w = 960.0f;
            session->pt_h = 540.0f;
            session->fb_w = 1920.0f;
            session->fb_h = 1080.0f;
            session->top_inset_pt = 0.0f;
            [ctrl refreshMenuStates];

            OffscreenMetalContext offscreen_gl;
            if (!offscreen_gl.Init(1920, 1080)) {
                std::fprintf(stderr, "QA ERROR: ANGLE Metal EGL pbuffer init failed.\n");
                g_session = nullptr;
                artc::SetLogSink(nullptr);
                if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
                return 1;
            }
            const bool qa_ok = RunQaOffscreenSession(
                *session, ctrl, offscreen_gl, qa_script_path,
                qa_out_dir_str.empty() ? fs::path() : fs::path(qa_out_dir_str),
                state_json_path);
            const int rc = qa_ok ? 0 : (session->exit_code != 0 ? session->exit_code : 1);
            offscreen_gl.Shutdown();
            g_session = nullptr;
            artc::SetLogSink(nullptr);
            if (g_log_file) {
                std::fclose(g_log_file);
                g_log_file = nullptr;
            }
            return rc;
        }

        // Install GCD signal handlers so SIGTERM/SIGINT flush saveconv/system.dat cleanly.
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigtermSrc = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigtermSrc, ^{
            if (g_session) g_session->FlushSystemDataOnExit();
            [NSApp terminate:nil];
        });
        dispatch_resume(sigtermSrc);
        dispatch_source_t sigintSrc = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigintSrc, ^{
            if (g_session) g_session->FlushSystemDataOnExit();
            [NSApp terminate:nil];
        });
        dispatch_resume(sigintSrc);

        // Warm up hardware Notch metrics before window/fullscreen creation.
        NSScreen *mainScreen = [NSScreen mainScreen];
        (void)QueryScreenNotchTopPoints(mainScreen);

        // Compute initial window size clamped by BOTH usable width and usable height
        // (16" MacBook Pro XDR default scaling usable area is only ~1728x986 pt).
        const NSWindowStyleMask styleMask =
            NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
            NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
        const NSRect sampleFrame =
            [NSWindow frameRectForContentRect:NSMakeRect(0, 0, 100, 100) styleMask:styleMask];
        const double titleBar = std::max(0.0, double(sampleFrame.size.height - 100.0));
        const NSRect usable = mainScreen ? mainScreen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
        const double availW = std::max(480.0, double(usable.size.width));
        const double availH = std::max(270.0, double(usable.size.height) - titleBar);
        const double targetW = 1600.0;
        const double targetH = 900.0;
        const double winScale = std::min({1.0, availW / targetW, availH / targetH});
        const NSRect initRect = NSMakeRect(0, 0,
                                           std::floor(targetW * winScale),
                                           std::floor(targetH * winScale));

        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:initRect
                      styleMask:styleMask
                        backing:NSBackingStoreBuffered
                          defer:NO];
        window.title = appName;
        window.colorSpace = [NSColorSpace sRGBColorSpace];
        window.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        window.contentAspectRatio = NSMakeSize(session->stage_w, session->stage_h);
        window.delegate = ctrl;
        ctrl.mainWindow = window;
        g_main_window = window;

        AmakanoMetalView *view = [[AmakanoMetalView alloc] initWithFrame:initRect];
        window.contentView = view;
        [window makeFirstResponder:view];
        ctrl.metalView = view;

        if (![view setupAngleMetal]) {
            NSAlert *err = [[NSAlert alloc] init];
            err.alertStyle = NSAlertStyleCritical;
            err.messageText = @"Metal 渲染管线初始化失败";
            err.informativeText = @"无法初始化 ANGLE Metal 图形上下文，请查看 Logs/engine.log。";
            [err addButtonWithTitle:@"退出"];
            [err runModal];
            g_session = nullptr;
            artc::SetLogSink(nullptr);
            if (g_log_file) { std::fclose(g_log_file); g_log_file = nullptr; }
            return 1;
        }

        // Physical keyCode local event monitor: prevents Chinese Pinyin IME or
        // fullscreen transitions from swallowing custom shortcuts and game keys.
        [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged)
                                              handler:^NSEvent *(NSEvent *event) {
            if (g_dialog_open || NSApp.modalWindow != nil) return event;
            if (event.window && event.window != ctrl.mainWindow) return event;
            NSResponder *fr = NSApp.keyWindow.firstResponder;
            if ([fr isKindOfClass:[NSTextView class]]) return event;

            const NSEventModifierFlags mods = event.modifierFlags &
                (NSEventModifierFlagCommand | NSEventModifierFlagControl |
                 NSEventModifierFlagOption | NSEventModifierFlagShift);

            if (event.type == NSEventTypeFlagsChanged) {
                const bool ctrlOnly = ((mods & NSEventModifierFlagControl) != 0) &&
                                      ((mods & (NSEventModifierFlagCommand | NSEventModifierFlagOption)) == 0);
                if (g_session) g_session->Key(17, ctrlOnly);
                return event;
            }

            const BOOL isDown = (event.type == NSEventTypeKeyDown);

            // ⌃⌘F (physical F = 3) -> unique fullscreen toggle
            if (isDown && event.keyCode == 3 &&
                mods == (NSEventModifierFlagCommand | NSEventModifierFlagControl)) {
                [ctrl onToggleFullScreen:nil];
                return nil;
            }
            // ⌘S (physical S = 1) -> frame-boundary lossless screenshot (CapsLock-safe)
            if (isDown && event.keyCode == 1 &&
                mods == NSEventModifierFlagCommand) {
                [ctrl onTakeScreenshot:nil];
                return nil;
            }
            // Let standard ⌘ shortcuts (⌘Q, ⌘H, ⌘W, ⌘0..4, ⌥⌘M) reach menu bar,
            // and let macOS ⌃ combos (⌃Space, ⌃←/⌃→) pass through untouched on keyDown.
            if (isDown && (mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) != 0) {
                return event;
            }

            const int gameKey = KeyCodeForPhysicalKey(event.keyCode);
            if (gameKey > 0 && g_session) {
                g_session->Key(gameKey, isDown);
                return nil;
            }
            return event;
        }];

        [ctrl installLifecycleObservers];
        [ctrl refreshMenuStates];
        [window center];
        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        window.acceptsMouseMovedEvents = YES;

        [view startDisplayLink];
        [NSApp run];

        const int rc = session->exit_code;
        if (rc == 0) session->FlushSystemDataOnExit();
        [ctrl removeLifecycleObservers];
        [view teardownGl];
        g_main_window = nil;
        g_session = nullptr;
        artc::SetLogSink(nullptr);
        if (g_log_file) {
            std::fclose(g_log_file);
            g_log_file = nullptr;
        }
        return rc;
    }
}
