// AmakanoApp.mm — Native arm64 macOS shell (ANGLE Metal + CoreAudio AUHAL) for 甜蜜女友3.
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
//      and sRGB color space preservation;
//   5. Full Simplified Chinese menu bar (`甜蜜女友3` / `编辑` / `显示` / `窗口`),
//      unique `⌃⌘F` fullscreen entry, `⌘V` paste in dialogs, physical `keyCode`
//      local event monitor preventing Chinese IME key swallowing, mutex-queued
//      frame-boundary lossless PNG screenshots (`⌘S`), and native UTF-8/CP932
//      manual viewer;
//   6. Read-only zero-copy asset mounting (`Amakano3.pfs` + `.000..097` +
//      `Amakano3_chs.xp3`), isolated `~/Library/Application Support/Amakano3/`
//      (`AMAKANO3_HOME` override for isolated QA), automatic timestamped ZIP
//      backups (`ditto -c -k`) before any import/unlock, and `g.script`-only
//      whitelist Full-CG unlock that never overwrites save slots or settings.

#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/CADisplayLink.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <mach/mach_time.h>
#include <spawn.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <unistd.h>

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

namespace {

constexpr int kKeyTap = 1;
constexpr NSString *kPrefGameDir = @"Amakano3GameDirectory";
constexpr NSString *kPrefLimit60 = @"Amakano3Limit60FPS";
constexpr NSString *kPrefStageMode = @"Amakano3StageMode"; // 0 = 4K (3840x2160), 1 = 1080p (1920x1080)

std::string DefaultGameDirectory() {
    if (const char *home = std::getenv("HOME"); home && home[0]) {
        return std::string(home) + "/Projects/AMAKANO3";
    }
    return {};
}

BOOL g_dialog_open = NO;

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
    static mach_timebase_info_data_t s_tb = {0, 0};
    if (s_tb.denom == 0) mach_timebase_info(&s_tb);
    const uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (target_ns <= now_ns || s_tb.numer == 0) return;
    const uint64_t delta_ns = target_ns - now_ns;
    const uint64_t delta_abs =
        static_cast<uint64_t>((static_cast<__uint128_t>(delta_ns) * s_tb.denom) / s_tb.numer);
    mach_wait_until(mach_absolute_time() + delta_abs);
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
    const char *argv[] = {
        "/usr/bin/ditto", "-c", "-k", "--sequesterRsrc",
        src_s.c_str(), dst_s.c_str(), nullptr
    };
    pid_t pid = 0;
    if (posix_spawn(&pid, "/usr/bin/ditto", nullptr, nullptr,
                    const_cast<char *const *>(argv), environ) != 0) {
        return false;
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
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
        if (ec || !e.is_regular_file(ec)) continue;
        std::string ext = e.path().extension().string();
        for (char &c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (ext == ".pfs" && ::access(e.path().c_str(), R_OK) == 0) return true;
    }
    return false;
}

NSString *PromptForGameDirectory(NSString *message) {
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
    fs::path app_home;
    fs::path save_dir;
    fs::path backup_dir;
    fs::path log_dir;

    int stage_w = 3840, stage_h = 2160;
    int stage_mode = 0; // 0 = 4K (3840x2160), 1 = 1080p (1920x1080)
    bool limit_60fps = true;
    bool booted = false;
    uint64_t drawn_rev = ~0ull;
    bool exit_requested = false;
    int exit_code = 0;
    long long frame_index = 0;
    long long exit_at_frame = 0;

    // Viewport geometry (updated each tick on main/GL thread)
    float pt_w = 1280, pt_h = 720;
    float fb_w = 1280, fb_h = 720;
    float top_inset_pt = 0;

    // Mutex-protected cross-action requests queued from AppKit menu callbacks
    std::mutex mutex;
    std::deque<RawInput> events;
    bool pending_user_screenshot = false;
    bool pending_session_reload = false;
    int pending_win_w = 0;
    int pending_win_h = 0;
    bool pending_fit_screen = false;

    std::vector<ScriptedTap> scripted_taps;
    std::vector<std::pair<long long, int>> pending_key_up;
    std::vector<ScriptedSnapshot> snapshot_list;
    FramePacer60 pacer;

    bool Open(const std::string &os_id) {
        ctx = std::make_unique<artc::EngineContext>();
        if (stage_mode == 1) {
            ctx->SetStageOverride(1920, 1080);
        } else {
            ctx->SetStageOverride(0, 0);
        }
        if (!ctx->Open(game_dir, os_id, {}, save_dir.string())) {
            ctx.reset();
            return false;
        }
        stage_w = ctx->stageW();
        stage_h = ctx->stageH();
        artc::Log(artc::kLogInfo, "host: opened game_dir=" + game_dir +
                                      " stage=" + std::to_string(stage_w) + "x" +
                                      std::to_string(stage_h) +
                                      " save_dir=" + save_dir.string());
        return true;
    }

    bool Boot() {
        if (!ctx || !ctx->Start(true)) return false;
        ctx->lua().SetDialogHandler([](artc::DialogRequest &req) -> bool {
            g_dialog_open = YES;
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
                    const std::string &initial = !req.text.empty() ? req.text : req.message;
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
            g_dialog_open = NO;
            return accepted;
        });
        if (!ctx->BootFramework(false)) return false;
        booted = true;
        return true;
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

    void DrainInput() {
        std::deque<RawInput> batch;
        {
            std::lock_guard<std::mutex> lk(mutex);
            batch.swap(events);
        }
        if (!ctx || !ctx->Started()) return;
        artc::LuaEngine *lua = &ctx->lua();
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
            for (int i = 0; i < 4 && runner.Loaded() && !runner.Halted(); ++i) {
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

    bool Tick(float backing_w, float backing_h, float points_w, float points_h,
              float safe_top_pt) {
        fb_w = std::max(1.f, backing_w);
        fb_h = std::max(1.f, backing_h);
        pt_w = std::max(1.f, points_w);
        pt_h = std::max(1.f, points_h);
        top_inset_pt = std::max(0.f, safe_top_pt);

        bool do_reload = false;
        bool do_user_shot = false;
        {
            std::lock_guard<std::mutex> lk(mutex);
            do_reload = pending_session_reload;
            pending_session_reload = false;
            do_user_shot = pending_user_screenshot;
            pending_user_screenshot = false;
        }

        if (do_reload && ctx) {
            artc::Log(artc::kLogInfo, "host: reloading session at frame boundary");
            ctx->Shutdown();
            booted = false;
            drawn_rev = ~0ull;
            if (!Open("windows")) {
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
            exit_requested = true;
            return false;
        }
        if (!booted && !Boot()) {
            exit_code = 1;
            exit_requested = true;
            return false;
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
                    if (!SaveStagePng(it->path)) {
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
                    NSString *pics = [NSSearchPathForDirectoriesInDomains(
                        NSPicturesDirectory, NSUserDomainMask, YES) firstObject];
                    if (pics.length == 0) pics = [@"~/Pictures" stringByExpandingTildeInPath];
                    NSString *sub = [pics stringByAppendingPathComponent:AppDisplayName()];
                    fs::path shot_dir([sub fileSystemRepresentation]);
                    fs::path shot_path = shot_dir / ("Screenshot-" + TimestampCompact() + ".png");
                    if (SaveStagePng(shot_path)) {
                        artc::Log(artc::kLogInfo, "screenshot: saved " + shot_path.string());
                        NSSound *shutter = [NSSound soundNamed:@"Tink"];
                        [shutter play];
                    } else {
                        artc::Log(artc::kLogError, "screenshot: failed to save " + shot_path.string());
                    }
                }
            }

            ctx->lua().EndFrame();
            if (exit_at_frame > 0 && frame_index >= exit_at_frame) {
                exit_requested = true;
            }
        }
        return did_draw;
    }
};

HostSession *g_session = nullptr;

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
    CGFloat _scrollAccumY;
}
- (BOOL)setupAngleMetal;
- (void)startDisplayLink;
- (void)updateDisplayLinkRate;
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
        if (g_session) g_session->drawn_rev = ~0ull; // force redraw on resize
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

- (void)onDisplayLink:(CADisplayLink *)sender {
    (void)sender;
    if (!g_session || g_dialog_open || _eglDisplay == EGL_NO_DISPLAY) return;

    NSWindow *win = self.window;
    NSScreen *scr = win.screen ?: [NSScreen mainScreen];
    const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 60;
    g_session->pacer.Pace(g_session->limit_60fps, maxFps);

    // Process queued window size changes on the main thread before drawing.
    int reqW = 0, reqH = 0;
    bool reqFit = false;
    {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        reqW = g_session->pending_win_w;
        reqH = g_session->pending_win_h;
        reqFit = g_session->pending_fit_screen;
        g_session->pending_win_w = 0;
        g_session->pending_win_h = 0;
        g_session->pending_fit_screen = false;
    }
    if (win && (win.styleMask & NSWindowStyleMaskFullScreen) == 0 &&
        (reqFit || (reqW > 0 && reqH > 0))) {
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
    if (win && (win.styleMask & NSWindowStyleMaskFullScreen) != 0 && scr) {
        const CGFloat notchPt = QueryScreenNotchTopPoints(scr);
        if (notchPt > 0.0) {
            const NSRect inWin = [self convertRect:bounds toView:nil];
            const NSRect onScreen = [win convertRectToScreen:inWin];
            const CGFloat safeCeilingY = NSMaxY(scr.frame) - notchPt;
            const CGFloat overlap = NSMaxY(onScreen) - safeCeilingY;
            if (overlap > 0.5) safeTopPt = static_cast<float>(std::ceil(overlap));
        }
    }

    const bool drew = g_session->Tick(fbW, fbH,
                                      static_cast<float>(bounds.size.width),
                                      static_cast<float>(bounds.size.height),
                                      safeTopPt);
    if (drew) {
        eglSwapBuffers(_eglDisplay, _eglSurface);
    }

    if (g_session->exit_requested) {
        [_displayLink invalidate];
        _displayLink = nil;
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
    const CGFloat dy = event.scrollingDeltaY;
    if (event.hasPreciseScrollingDeltas) {
        _scrollAccumY += dy;
        constexpr CGFloat kTrackpadStep = 28.0;
        while (std::fabs(_scrollAccumY) >= kTrackpadStep) {
            const int key = (_scrollAccumY > 0.0) ? 136 : 137; // HUP = backlog/scroll up, HDW = advance/scroll down
            g_session->Key(key, true);
            g_session->Key(key, false);
            _scrollAccumY += (_scrollAccumY > 0.0) ? -kTrackpadStep : kTrackpadStep;
        }
    } else if (std::fabs(dy) >= 0.1) {
        const int key = (dy > 0.0) ? 136 : 137;
        g_session->Key(key, true);
        g_session->Key(key, false);
    }
}

@end

// ---------------------------------------------------------------------------
// AppController — Chinese Menus, Save Management, Manuals & Window Lifecycle
// ---------------------------------------------------------------------------

@interface AmakanoAppController : NSObject <NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSWindow *mainWindow;
@property (nonatomic, strong) AmakanoMetalView *metalView;
@property (nonatomic, strong) NSMenuItem *fullscreenMenuItem;
@property (nonatomic, strong) NSMenuItem *limit60MenuItem;
@property (nonatomic, strong) NSMenuItem *stage4kMenuItem;
@property (nonatomic, strong) NSMenuItem *stage1080MenuItem;
@property (nonatomic, strong) NSWindow *manualWindow;
- (void)refreshMenuStates;
@end

@implementation AmakanoAppController

- (void)refreshMenuStates {
    const BOOL isFs = self.mainWindow &&
                      ((self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0);
    if (self.fullscreenMenuItem) {
        self.fullscreenMenuItem.title = isFs ? @"退出全屏幕" : @"进入全屏幕";
    }
    if (self.limit60MenuItem && g_session) {
        NSScreen *scr = self.mainWindow.screen ?: [NSScreen mainScreen];
        const int maxFps = scr ? static_cast<int>(scr.maximumFramesPerSecond) : 60;
        self.limit60MenuItem.state = g_session->limit_60fps ? NSControlStateValueOn
                                                            : NSControlStateValueOff;
        if (maxFps > 65) {
            self.limit60MenuItem.title = @"限 60 帧（ProMotion 锁稳 60FPS）";
        } else {
            self.limit60MenuItem.title = @"垂直同步（60Hz 锁稳 60FPS）";
        }
    }
    if (self.stage4kMenuItem && self.stage1080MenuItem && g_session) {
        self.stage4kMenuItem.state = (g_session->stage_mode == 0) ? NSControlStateValueOn
                                                                  : NSControlStateValueOff;
        self.stage1080MenuItem.state = (g_session->stage_mode == 1) ? NSControlStateValueOn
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

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) g_session->drawn_rev = ~0ull;
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    (void)notification;
    if (g_session) g_session->drawn_rev = ~0ull;
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (void)windowDidChangeScreen:(NSNotification *)notification {
    (void)notification;
    if (self.mainWindow.screen) (void)QueryScreenNotchTopPoints(self.mainWindow.screen);
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (IBAction)onToggleFullScreen:(id)sender {
    (void)sender;
    if (self.mainWindow) [self.mainWindow toggleFullScreen:nil];
}

- (IBAction)onToggleLimit60:(id)sender {
    (void)sender;
    if (!g_session) return;
    g_session->limit_60fps = !g_session->limit_60fps;
    [[NSUserDefaults standardUserDefaults] setBool:g_session->limit_60fps forKey:kPrefLimit60];
    [self.metalView updateDisplayLinkRate];
    [self refreshMenuStates];
}

- (IBAction)onWindowFitScreen:(id)sender {
    (void)sender;
    if (!g_session) return;
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_fit_screen = true;
}

- (void)requestWindowPresetWidth:(int)w height:(int)h {
    if (!g_session) return;
    if (self.mainWindow && (self.mainWindow.styleMask & NSWindowStyleMaskFullScreen) != 0) {
        [self.mainWindow toggleFullScreen:nil];
    }
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_win_w = w;
    g_session->pending_win_h = h;
}

- (IBAction)onPreset960x540:(id)sender   { (void)sender; [self requestWindowPresetWidth:960 height:540]; }
- (IBAction)onPreset1280x720:(id)sender  { (void)sender; [self requestWindowPresetWidth:1280 height:720]; }
- (IBAction)onPreset1600x900:(id)sender  { (void)sender; [self requestWindowPresetWidth:1600 height:900]; }
- (IBAction)onPreset1920x1080:(id)sender { (void)sender; [self requestWindowPresetWidth:1920 height:1080]; }

- (void)applyStageMode:(int)mode {
    if (!g_session || g_session->stage_mode == mode) return;
    g_session->stage_mode = mode;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:kPrefStageMode];
    [self refreshMenuStates];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"切换舞台分辨率";
    alert.informativeText = (mode == 0)
        ? @"已设为 4K 超分舞台（3840×2160，启用汉化包高清文字与超分图层）。是否立即重新加载标题画面使其生效？（未保存的当前对话进度将丢失）"
        : @"已设为标准高清舞台（1920×1080）。是否立即重新加载标题画面使其生效？（未保存的当前对话进度将丢失）";
    [alert addButtonWithTitle:@"立即重载"];
    [alert addButtonWithTitle:@"下次启动生效"];
    if ([alert runModal] == NSAlertFirstButtonReturn) {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        g_session->pending_session_reload = true;
    }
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
    if (!g_session) return;
    NSString *path = [NSString stringWithUTF8String:g_session->app_home.c_str()];
    if (path) [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
}

- (IBAction)onChooseGameFolder:(id)sender {
    (void)sender;
    if (!g_session) return;
    NSString *picked = PromptForGameDirectory(@"选择新的《甜蜜女友3》游戏目录后将自动重载游戏：");
    if (!picked) return;
    const std::string dir = [picked fileSystemRepresentation];
    if (!IsValidGameDirectory(dir)) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleWarning;
        err.messageText = @"无效的游戏目录";
        err.informativeText = @"所选目录中未找到可读的 .pfs 游戏封包文件，请确认路径与读取权限。";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }
    [[NSUserDefaults standardUserDefaults] setObject:picked forKey:kPrefGameDir];
    g_session->game_dir = dir;
    std::lock_guard<std::mutex> lk(g_session->mutex);
    g_session->pending_session_reload = true;
}

- (IBAction)onImportPcSaves:(id)sender {
    (void)sender;
    if (!g_session) return;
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
    std::vector<fs::path> readable;
    std::vector<std::string> unreadable;
    for (const auto &entry : fs::directory_iterator(srcDir, ec)) {
        if (ec || !entry.is_regular_file(ec)) continue;
        std::string ext = entry.path().extension().string();
        for (char &c : ext) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        if (ext != ".dat" && ext != ".png") continue;
        if (::access(entry.path().c_str(), R_OK) != 0) {
            unreadable.push_back(entry.path().string());
            continue;
        }
        readable.push_back(entry.path());
    }

    if (readable.empty()) {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"未找到可导入的存档文件";
        if (!unreadable.empty()) {
            a.informativeText = [NSString stringWithFormat:
                @"检测到 %zu 个无读取权限的存档文件。请在终端执行：\nsudo chmod a+r \"%@\"/*",
                unreadable.size(), panel.URL.path];
        } else {
            a.informativeText = @"所选目录中没有 .dat 或 .png 存档文件。";
        }
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }

    std::string zipOut;
    if (!BackupSaveDirectoryZip(g_session->save_dir, g_session->backup_dir, zipOut)) {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleCritical;
        a.messageText = @"自动备份失败，已中止导入";
        a.informativeText = @"无法在 Backups/ 创建现有存档备份压缩包，未修改任何现有存档。";
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }

    size_t copied = 0;
    for (const auto &src : readable) {
        std::ifstream in(src, std::ios::binary | std::ios::ate);
        if (!in) continue;
        const auto sz = in.tellg();
        if (sz < 0 || sz > 64 * 1024 * 1024) continue;
        std::vector<uint8_t> buf(static_cast<size_t>(sz));
        in.seekg(0);
        if (sz > 0 && !in.read(reinterpret_cast<char *>(buf.data()), sz)) continue;
        if (AtomicWriteBytes(g_session->save_dir / src.filename(), buf.data(), buf.size())) {
            ++copied;
        }
    }

    {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        g_session->pending_session_reload = true;
    }

    NSAlert *done = [[NSAlert alloc] init];
    done.messageText = @"PC 存档导入完成";
    NSMutableString *msg = [NSMutableString stringWithFormat:@"已导入 %zu 个存档与缩略图文件，并正在重载存档数据。", copied];
    if (!zipOut.empty()) {
        [msg appendFormat:@"\n原存档已自动备份至：\n%s", zipOut.c_str()];
    }
    if (!unreadable.empty()) {
        [msg appendFormat:@"\n另有 %zu 个权限受限文件已安全跳过（可用 sudo chmod a+r 修复）。", unreadable.size()];
    }
    done.informativeText = msg;
    [done addButtonWithTitle:@"好"];
    [done runModal];
}

- (IBAction)onUnlockFullCg:(id)sender {
    (void)sender;
    if (!g_session || !g_session->ctx || !g_session->ctx->Started()) return;

    NSAlert *confirm = [[NSAlert alloc] init];
    confirm.messageText = @"解锁全 CG 与全回想";
    confirm.informativeText =
        @"操作前将自动把当前 SaveData 备份为时间戳 ZIP 至 Backups/。\n\n"
        @"本功能采用严格白名单：仅向全局图鉴库写入 CG/回想解锁标记（g.script），"
        @"不会覆盖您的任何进度存档槽（save0001.dat 等），也不会改动您的中文语言与音量设置。";
    [confirm addButtonWithTitle:@"确认解锁"];
    [confirm addButtonWithTitle:@"取消"];
    if ([confirm runModal] != NSAlertFirstButtonReturn) return;

    // Locate bundled full_cg_unlock.zip (whitelist extract only `saveg.dat`) or
    // fallback to `<GameDir>/全CG存档/amakano3/saveg.dat`.
    std::vector<uint8_t> bowgBytes;
    NSString *zipRes = [[NSBundle mainBundle] pathForResource:@"full_cg_unlock" ofType:@"zip"];
    if (zipRes.length > 0) {
        std::string tmpTpl = (fs::temp_directory_path() / "amakano3_cg_XXXXXX").string();
        std::vector<char> tpl(tmpTpl.begin(), tmpTpl.end());
        tpl.push_back('\0');
        if (char *dir = ::mkdtemp(tpl.data())) {
            const fs::path tmpDir(dir);
            // Whitelist extraction: extract ONLY `saveg.dat` into isolated temp dir.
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
                in.read(reinterpret_cast<char *>(bowgBytes.data()), static_cast<std::streamsize>(sz));
            }
            std::error_code ec;
            fs::remove_all(tmpDir, ec);
        }
    }
    if (bowgBytes.empty()) {
        const fs::path sidecar = fs::path(g_session->game_dir) / "全CG存档" / "amakano3" / "saveg.dat";
        if (::access(sidecar.c_str(), R_OK) == 0) {
            std::ifstream in(sidecar, std::ios::binary | std::ios::ate);
            if (in && in.tellg() > 0) {
                const auto sz = static_cast<size_t>(in.tellg());
                bowgBytes.resize(sz);
                in.seekg(0);
                in.read(reinterpret_cast<char *>(bowgBytes.data()), static_cast<std::streamsize>(sz));
            }
        }
    }
    if (bowgBytes.empty()) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleWarning;
        err.messageText = @"未找到全 CG 解锁数据包";
        err.informativeText = @"应用内置包与游戏原目录均未找到可读的 saveg.dat 解锁数据。";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }

    std::string zipOut;
    if (!BackupSaveDirectoryZip(g_session->save_dir, g_session->backup_dir, zipOut)) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleCritical;
        err.messageText = @"自动备份失败，已中止解锁";
        err.informativeText = @"无法创建 Backups/ 时间戳备份，未改动任何存档。";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }

    std::string importErr;
    if (!g_session->ctx->lua().ImportUnlockGallery(bowgBytes, importErr)) {
        NSAlert *err = [[NSAlert alloc] init];
        err.alertStyle = NSAlertStyleCritical;
        err.messageText = @"解锁数据校验失败";
        err.informativeText = [NSString stringWithUTF8String:importErr.c_str()] ?: @"未知错误";
        [err addButtonWithTitle:@"好"];
        [err runModal];
        return;
    }

    {
        std::lock_guard<std::mutex> lk(g_session->mutex);
        g_session->pending_session_reload = true;
    }

    NSAlert *ok = [[NSAlert alloc] init];
    ok.messageText = @"全 CG 与全回想已解锁";
    ok.informativeText = zipOut.empty()
        ? @"已导入全部鉴赏室 CG、回想与音乐解锁状态，现有进度槽与语言设置保持不变。"
        : [NSString stringWithFormat:@"已导入全部鉴赏室 CG、回想与音乐解锁状态，现有进度槽与语言设置保持不变。\n原存档已备份至：\n%s", zipOut.c_str()];
    [ok addButtonWithTitle:@"好"];
    [ok runModal];
}

- (void)showManualFile:(const fs::path &)filePath title:(NSString *)winTitle cp932:(BOOL)isCp932 {
    if (::access(filePath.c_str(), R_OK) != 0) {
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
        NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 720, 540)];
        scroll.hasVerticalScroller = YES;
        scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        NSTextView *tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 700, 540)];
        tv.editable = NO;
        tv.selectable = YES;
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
    // Match either NFC or NFD filename on APFS (`はじめにお読みください.txt`).
    fs::path found;
    std::error_code ec;
    for (const auto &e : fs::directory_iterator(g_session->game_dir, ec)) {
        if (ec || !e.is_regular_file(ec)) continue;
        const std::string fn = e.path().filename().string();
        if (fn.find(".txt") != std::string::npos && fn != "汉化说明.txt") {
            found = e.path();
            break;
        }
    }
    if (found.empty()) found = fs::path(g_session->game_dir) / "はじめにお読みください.txt";
    [self showManualFile:found title:@"《アマカノ３》原版电子说明" cp932:YES];
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    if (g_session && g_session->exit_at_frame > 0) {
        [sender stop:nil];
        [sender postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined
            location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0
            context:nil subtype:0 data1:0 data2:0] atStart:NO];
        return NSTerminateCancel;
    }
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
    AddMenuItem(appMenu, @"导入 PC 汉化版存档…", ctrl, @selector(onImportPcSaves:), @"", 0);
    AddMenuItem(appMenu, @"解锁全 CG 与回想…", ctrl, @selector(onUnlockFullCg:), @"", 0);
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

    // 2. 编辑菜单（确保姓名输入等弹窗内 ⌘V 粘贴可用）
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

    // 3. 显示菜单（唯一全屏切换入口 + 限 60 帧开关 + 窗口档位 + 舞台档位 + 截图）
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
        viewMenu, @"4K 超分舞台（3840×2160）", ctrl, @selector(onStage4K:), @"", 0);
    ctrl.stage1080MenuItem = AddMenuItem(
        viewMenu, @"标准高清舞台（1920×1080）", ctrl, @selector(onStage1080:), @"", 0);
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

    AddMenuItem(winMenu, @"最小化", nil, @selector(performMiniaturize:),
                @"m", NSEventModifierFlagCommand | NSEventModifierFlagOption);
    AddMenuItem(winMenu, @"缩放", nil, @selector(performZoom:), @"", 0);
    AddMenuItem(winMenu, @"前置全部窗口", nil, @selector(arrangeInFront:), @"", 0);
    [winMenu addItem:[NSMenuItem separatorItem]];
    AddMenuItem(winMenu, @"关闭窗口", nil, @selector(performClose:),
                @"w", NSEventModifierFlagCommand);
}

// ---------------------------------------------------------------------------
// Main Entry Point
// ---------------------------------------------------------------------------

int main(int argc, char **argv) {
    @autoreleasepool {
        setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);
        // Prevent AppKit from auto-injecting a duplicate fullscreen item into 窗口.
        [[NSUserDefaults standardUserDefaults] setBool:NO
                                                forKey:@"NSFullScreenMenuItemEverywhere"];
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{
            kPrefLimit60 : @YES,
            kPrefStageMode : @0
        }];

        auto session = std::make_unique<HostSession>();
        session->limit_60fps = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefLimit60];
        session->stage_mode = static_cast<int>(
            [[NSUserDefaults standardUserDefaults] integerForKey:kPrefStageMode]);

        std::string explicit_game_dir;
        std::string explicit_save_dir;
        std::string os_id = "windows";
        for (int i = 1; i < argc; ++i) {
            const std::string arg = argv[i];
            if (arg == "--help") {
                std::fprintf(stderr,
                             "用法: Amakano3 [游戏目录] [--os windows|android] [--save-dir 路径]\n"
                             "               [--frames N] [--tap x,y@frame] [--rtap x,y@frame]\n"
                             "               [--snapshot out.png@frame]\n");
                return 0;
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
                if (at != std::string::npos && at > 0) {
                    const std::string p = val.substr(0, at);
                    const long long fr = std::atoll(val.substr(at + 1).c_str());
                    if (fr > 0) session->snapshot_list.push_back({p, fr});
                }
            } else if (!arg.empty() && arg[0] != '-' && explicit_game_dir.empty()) {
                explicit_game_dir = arg;
            }
        }

        // Isolated Application Support layout (`AMAKANO3_HOME` overrides for QA isolation).
        const char *env_home = std::getenv("AMAKANO3_HOME");
        if (env_home && env_home[0]) {
            session->app_home = fs::path(env_home);
        } else {
            NSString *appSup = [NSSearchPathForDirectoriesInDomains(
                NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject];
            if (appSup.length == 0)
                appSup = [@"~/Library/Application Support" stringByExpandingTildeInPath];
            NSString *homeNs = [appSup stringByAppendingPathComponent:@"Amakano3"];
            session->app_home = fs::path([homeNs fileSystemRepresentation]);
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

        const fs::path log_path = session->log_dir / "engine.log";
        g_log_file = std::fopen(log_path.c_str(), "a");
        artc::SetLogSink(WriteLogLine);

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        NSString *appName = AppDisplayName();
        AmakanoAppController *ctrl = [[AmakanoAppController alloc] init];
        [NSApp setDelegate:ctrl];
        InstallSimplifiedChineseMenuBar(ctrl, appName);

        NSString *iconPath = [[NSBundle mainBundle] pathForResource:@"AppIcon" ofType:@"icns"];
        if (iconPath) {
            NSImage *icon = [[NSImage alloc] initWithContentsOfFile:iconPath];
            if (icon) [NSApp setApplicationIconImage:icon];
        }

        // Resolve game directory: CLI -> AMAKANO3_GAME_DIR -> UserDefaults -> default -> OpenPanel.
        std::string resolved_dir = explicit_game_dir;
        if (!IsValidGameDirectory(resolved_dir)) {
            if (const char *env_gd = std::getenv("AMAKANO3_GAME_DIR"); env_gd && env_gd[0]) {
                if (IsValidGameDirectory(env_gd)) resolved_dir = env_gd;
            }
        }
        if (!IsValidGameDirectory(resolved_dir)) {
            NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kPrefGameDir];
            if (saved.length > 0 && IsValidGameDirectory([saved fileSystemRepresentation])) {
                resolved_dir = [saved fileSystemRepresentation];
            }
        }
        const std::string fallback_dir = DefaultGameDirectory();
        if (!IsValidGameDirectory(resolved_dir) && IsValidGameDirectory(fallback_dir)) {
            resolved_dir = fallback_dir;
        }
        while (!IsValidGameDirectory(resolved_dir)) {
            NSString *picked = PromptForGameDirectory(nil);
            if (!picked) {
                if (g_log_file) std::fclose(g_log_file);
                return 1;
            }
            resolved_dir = [picked fileSystemRepresentation];
        }
        [[NSUserDefaults standardUserDefaults]
            setObject:[NSString stringWithUTF8String:resolved_dir.c_str()]
               forKey:kPrefGameDir];
        session->game_dir = resolved_dir;

        if (!session->Open(os_id)) {
            NSAlert *err = [[NSAlert alloc] init];
            err.alertStyle = NSAlertStyleCritical;
            err.messageText = @"无法加载《甜蜜女友3》资源封包";
            err.informativeText = @"请检查游戏目录下 Amakano3.pfs 与分卷是否完整且具备读取权限。";
            [err addButtonWithTitle:@"退出"];
            [err runModal];
            if (g_log_file) std::fclose(g_log_file);
            return 1;
        }
        g_session = session.get();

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
        // Target comfortable logical window 1600x900 (16:9), clamped bidirectionally.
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
            if (g_log_file) std::fclose(g_log_file);
            return 1;
        }

        // Physical keyCode local event monitor: prevents Chinese Pinyin IME or
        // fullscreen transitions from swallowing custom shortcuts and game keys.
        [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged)
                                              handler:^NSEvent *(NSEvent *event) {
            if (g_dialog_open) return event;
            NSResponder *fr = NSApp.keyWindow.firstResponder;
            if ([fr isKindOfClass:[NSTextView class]]) return event;

            if (event.type == NSEventMaskFlagsChanged || event.type == NSEventTypeFlagsChanged) {
                const bool ctrlDown = (event.modifierFlags & NSEventModifierFlagControl) != 0;
                if (g_session) g_session->Key(17, ctrlDown);
                return event;
            }

            const BOOL isDown = (event.type == NSEventTypeKeyDown);
            const NSEventModifierFlags mods =
                event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;

            // ⌃⌘F (physical F = 3) -> unique fullscreen toggle
            if (isDown && event.keyCode == 3 &&
                (mods & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) ==
                    (NSEventModifierFlagCommand | NSEventModifierFlagControl)) {
                [ctrl onToggleFullScreen:nil];
                return nil;
            }
            // ⌘S (physical S = 1) -> frame-boundary lossless screenshot
            if (isDown && event.keyCode == 1 &&
                mods == NSEventModifierFlagCommand) {
                [ctrl onTakeScreenshot:nil];
                return nil;
            }
            // Let standard ⌘ shortcuts (⌘Q, ⌘H, ⌘W, ⌘0..4, ⌥⌘M) reach menu bar
            if ((mods & NSEventModifierFlagCommand) != 0) {
                return event;
            }

            const int gameKey = KeyCodeForPhysicalKey(event.keyCode);
            if (gameKey > 0 && g_session) {
                g_session->Key(gameKey, isDown);
                return nil;
            }
            return event;
        }];

        [ctrl refreshMenuStates];
        [window center];
        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
        window.acceptsMouseMovedEvents = YES;

        [view startDisplayLink];
        [NSApp run];

        const int rc = session->exit_code;
        [view teardownGl];
        g_session = nullptr;
        artc::SetLogSink(nullptr);
        if (g_log_file) {
            std::fclose(g_log_file);
            g_log_file = nullptr;
        }
        return rc;
    }
}
