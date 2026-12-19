// audit_amakano3_assets.cpp — Read-only static & offscreen ANGLE Metal pbuffer
// verification of AMAKANO3 packs, mount order & override priority, UTF-8 text &
// script syntax/readability across all 23,096 text/script entries, all 92 shaders,
// all 132 E-mote models (including live frame-0 GPU render + zero engine errors),
// all 3 4K WMV multi-frame + audio decodes, full-EOF decode of all 56 OGV streams
// (including 0-byte Theora repeat packets) + paired _m.ogv alpha mask VideoPlayer,
// BOWX/BOWG saves, and --mutation-check negative self-testing.
// Never opens a window, never emits audio, and never touches user save dirs.

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>

#include "audio/audio.h"
#include "config/ini.h"
#include "log/logger.h"
#include "pack/pack_manager.h"
#include "render/compositor.h"
#include "render/emote_model.h"
#include "render/emote_player.h"
#include "render/layer_shader.h"
#include "render/video_decoder.h"
#include "render/video_player.h"
#include "save/native_save.h"
#include "script/asb_parser.h"
#include "script/preprocess.h"
#include "util/byteutil.h"

#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <vector>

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

void Require(bool ok, const std::string &msg) {
    if (!ok) {
        std::cerr << "AUDIT FAIL: " << msg << "\n";
        std::exit(1);
    }
}

void MutationEscape(const std::string &msg) {
    std::cerr << "MUTATION ESCAPE: " << msg << "\n";
    std::exit(99);
}

std::vector<uint8_t> ReadDiskFile(const fs::path &p) {
    std::ifstream in(p, std::ios::binary | std::ios::ate);
    Require(bool(in), "open file " + p.string());
    const auto pos = in.tellg();
    Require(pos >= 0, "tellg file " + p.string());
    const auto sz = static_cast<size_t>(pos);
    std::vector<uint8_t> buf(sz);
    in.seekg(0);
    if (sz > 0) {
        Require(bool(in.read(reinterpret_cast<char *>(buf.data()),
                             static_cast<std::streamsize>(sz))),
                "read " + p.string());
    }
    return buf;
}

bool EndsWith(const std::string &s, const char *suffix) {
    const size_t n = std::strlen(suffix);
    return s.size() >= n && s.compare(s.size() - n, n, suffix) == 0;
}

bool ValidateStrictUtf8(const uint8_t *s, size_t n) {
    size_t i = 0;
    if (n >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF) {
        i = 3;
    }
    while (i < n) {
        const uint8_t c = s[i];
        if (c == 0) return false;
        if (c < 0x80) {
            ++i;
            continue;
        }
        uint32_t cp = 0;
        size_t len = 0;
        if ((c & 0xE0) == 0xC0) {
            cp = c & 0x1F;
            len = 2;
            if (cp < 2) return false; // overlong 2-byte sequence
        } else if ((c & 0xF0) == 0xE0) {
            cp = c & 0x0F;
            len = 3;
        } else if ((c & 0xF8) == 0xF0) {
            cp = c & 0x07;
            len = 4;
        } else {
            return false;
        }
        if (i + len > n) return false;
        for (size_t k = 1; k < len; ++k) {
            if ((s[i + k] & 0xC0) != 0x80) return false;
            cp = (cp << 6) | (s[i + k] & 0x3F);
        }
        if ((len == 3 && cp < 0x800) || (len == 4 && cp < 0x10000)) return false;
        if (cp >= 0xD800 && cp <= 0xDFFF) return false; // UTF-16 surrogates illegal in UTF-8
        if (cp > 0x10FFFF) return false;
        i += len;
    }
    return true;
}

bool ValidateLuaChunkSyntax(lua_State *L, const uint8_t *bytes, size_t len,
                            const std::string &chunk_name, std::string &err) {
    size_t off = 0;
    if (len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
        off = 3;
    }
    const int rc = luaL_loadbuffer(
        L, reinterpret_cast<const char *>(bytes + off), len - off, chunk_name.c_str());
    if (rc != 0) {
        const char *msg = lua_tostring(L, -1);
        err = msg ? msg : "luaL_loadbuffer failed";
        lua_pop(L, 1);
        return false;
    }
    lua_pop(L, 1);
    return true;
}

bool ValidatePackChain(const fs::path &game_dir, artc::PackManager &pm,
                       size_t *out_xp3_overrides, size_t *out_p060_overrides,
                       std::string &err) {
    if (!pm.OpenChain((game_dir / "Amakano3.pfs").string(), {})) {
        err = "PackManager::OpenChain(Amakano3.pfs) failed";
        return false;
    }
    const std::vector<std::string> expected_volumes = {
        "Amakano3.pfs",     "Amakano3.pfs.000", "Amakano3.pfs.060", "Amakano3.pfs.090",
        "Amakano3.pfs.091", "Amakano3.pfs.092", "Amakano3.pfs.093", "Amakano3.pfs.094",
        "Amakano3.pfs.095", "Amakano3.pfs.096", "Amakano3.pfs.097",
    };
    if (pm.Packs().size() != expected_volumes.size()) {
        err = "Expected all 11 PFS volumes (.pfs + .000 + .060 + .090..097), got " +
              std::to_string(pm.Packs().size());
        return false;
    }
    for (size_t i = 0; i < expected_volumes.size(); ++i) {
        const std::string actual_fn = fs::path(pm.Packs()[i]->Path()).filename().string();
        if (actual_fn != expected_volumes[i]) {
            err = "Mount order mismatch at index " + std::to_string(i) + ": expected " +
                  expected_volumes[i] + ", got " + actual_fn;
            return false;
        }
    }
    if (pm.Xp3Overlays().size() != 1 ||
        fs::path(pm.Xp3Overlays()[0]->Path()).filename().string() != "Amakano3_chs.xp3" ||
        pm.Xp3Overlays()[0]->FileCount() != 4058) {
        err = "Expected single overlay Amakano3_chs.xp3 with 4058 entries";
        return false;
    }
    if (pm.FindFont() != "font/SourceHanSansSC-Medium.otf") {
        err = "FindFont did not resolve font/SourceHanSansSC-Medium.otf";
        return false;
    }

    // Verify override precedence: XP3 > higher-numbered PFS patch (.060) > lower PFS (.000 / .pfs)
    std::set<std::string> pfs_keys;
    for (const auto &pack : pm.Packs()) {
        for (const auto &e : pack->Entries()) {
            pfs_keys.insert(artc::NormalizeLookupKey(e.name));
        }
    }
    std::set<std::string> xp3_keys;
    size_t xp3_overrides = 0;
    std::string sample_xp3_override;
    for (const auto &e : pm.Xp3Overlays()[0]->Entries()) {
        const std::string k = artc::NormalizeLookupKey(e.name);
        xp3_keys.insert(k);
        if (pfs_keys.count(k)) {
            ++xp3_overrides;
            if (sample_xp3_override.empty()) sample_xp3_override = artc::NormalizePackName(e.name);
        }
    }
    if (xp3_overrides == 0 || sample_xp3_override.empty()) {
        err = "Expected XP3 overlay to override base PFS entries, got 0 overrides";
        return false;
    }
    {
        std::vector<uint8_t> resolved, xp3_direct;
        if (!pm.Read(sample_xp3_override, resolved) ||
            !pm.Xp3Overlays()[0]->Read(sample_xp3_override, xp3_direct) ||
            resolved != xp3_direct) {
            err = "XP3 override precedence check failed for " + sample_xp3_override;
            return false;
        }
    }

    std::set<std::string> p000_keys;
    for (size_t idx : {size_t(0), size_t(1)}) {
        for (const auto &e : pm.Packs()[idx]->Entries()) {
            p000_keys.insert(artc::NormalizeLookupKey(e.name));
        }
    }
    size_t p060_overrides = 0;
    std::string sample_p060_override;
    for (const auto &e : pm.Packs()[2]->Entries()) {
        const std::string k = artc::NormalizeLookupKey(e.name);
        if (p000_keys.count(k)) {
            ++p060_overrides;
            if (sample_p060_override.empty() && !xp3_keys.count(k)) {
                sample_p060_override = artc::NormalizePackName(e.name);
            }
        }
    }
    if (p060_overrides == 0) {
        err = "Expected Amakano3.pfs.060 to override earlier PFS entries, got 0";
        return false;
    }
    if (!sample_p060_override.empty()) {
        std::vector<uint8_t> resolved, p060_direct;
        if (!pm.Read(sample_p060_override, resolved) ||
            !pm.Packs()[2]->Read(sample_p060_override, p060_direct) ||
            resolved != p060_direct) {
            err = ".060 patch precedence check failed for " + sample_p060_override;
            return false;
        }
    }

    if (out_xp3_overrides) *out_xp3_overrides = xp3_overrides;
    if (out_p060_overrides) *out_p060_overrides = p060_overrides;
    return true;
}

bool ValidateShaderSource(artc::LayerShaders &shaders, const std::string &name,
                          const std::string &src) {
    while (glGetError() != GL_NO_ERROR) {}
    if (!shaders.Load(name, src)) return false;
    return glGetError() == GL_NO_ERROR;
}

bool ValidatePsbAndRender(const std::vector<uint8_t> &bytes, artc::Compositor &comp,
                          std::string &err) {
    artc::PsbDocument doc;
    if (!artc::DecodePsb(bytes, doc, err)) return false;
    auto model = std::make_shared<artc::EmoteModel>();
    if (!model->Load(std::move(doc), err)) return false;
    artc::EmotePlayer player;
    if (!player.Load(std::move(model), err)) return false;
    player.SetLayerSize(3840, 2160);
    while (glGetError() != GL_NO_ERROR) {}
    const bool updated = player.Update(0.0, &comp, "audit_emote");
    if (updated) {
        comp.Update(0.0);
        comp.Draw();
    }
    player.RemoveLayers(comp, "audit_emote");
    comp.DeleteLayer("audit_emote");
    if (!updated) {
        err = "EmotePlayer::Update failed on ANGLE Metal";
        return false;
    }
    if (glGetError() != GL_NO_ERROR) {
        err = "GL error during Emote frame-0 offscreen render";
        return false;
    }
    return true;
}

bool ValidateVideoDecode(const std::shared_ptr<std::vector<uint8_t>> &bytes,
                         bool full_eof, size_t min_frames, bool check_audio,
                         size_t *out_frames, int *out_w, int *out_h, std::string &err) {
    artc::VideoDecoder dec;
    if (!dec.Open(bytes)) {
        err = "VideoDecoder::Open failed";
        return false;
    }
    artc::VideoDecoder::Frame frame;
    size_t frames = 0;
    if (full_eof) {
        while (dec.Next(frame)) {
            if (frames == 0) {
                if (out_w) *out_w = frame.width;
                if (out_h) *out_h = frame.height;
            }
            ++frames;
        }
    } else {
        const size_t target = (min_frames > 0) ? min_frames : 1;
        while (frames < target && dec.Next(frame)) {
            if (frames == 0) {
                if (out_w) *out_w = frame.width;
                if (out_h) *out_h = frame.height;
            }
            ++frames;
        }
    }
    if (frames < min_frames) {
        err = "decoded fewer than " + std::to_string(min_frames) +
              " video frames (got " + std::to_string(frames) + ")";
        return false;
    }
    if (out_frames) *out_frames = frames;
    if (check_audio) {
        auto aud = dec.OpenAudio(false);
        if (!aud) {
            err = "OpenAudio returned nullptr";
            return false;
        }
        std::vector<int16_t> pcm(4096);
        if (aud->ReadStereo(pcm.data(), 2048) == 0) {
            err = "ReadStereo returned 0 samples";
            return false;
        }
    }
    return true;
}

} // namespace

int main(int argc, char **argv) {
    setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);
    setenv("ARTC_MUTE", "1", 1);

    std::string mutation_mode;
    std::string cli_game_dir;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i] ? argv[i] : "";
        if (arg == "--mutation-check") {
            mutation_mode = "all";
        } else if (arg.rfind("--mutation-check=", 0) == 0) {
            mutation_mode = arg.substr(std::strlen("--mutation-check="));
            if (mutation_mode.empty()) mutation_mode = "all";
        } else if (!arg.empty() && arg[0] != '-' && cli_game_dir.empty()) {
            cli_game_dir = arg;
        }
    }

    const char *home_env = std::getenv("HOME");
    const std::string default_dir =
        (home_env && home_env[0]) ? (std::string(home_env) + "/Projects/Gal/《甜蜜女友》/Amakano3/game") : std::string();
    const std::string game_dir = !cli_game_dir.empty() ? cli_game_dir : default_dir;
    if (mutation_mode.empty()) {
        Require(!game_dir.empty(), "Usage: audit_amakano3_assets [--mutation-check[=kind]] <game_dir>");
    }

    // 1. Initialize offscreen ANGLE Metal pbuffer context (windowless, zero focus)
    PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplayEXT =
        reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
            eglGetProcAddress("eglGetProcAddress") ? eglGetProcAddress("eglGetPlatformDisplayEXT")
                                                   : eglGetProcAddress("eglGetPlatformDisplayEXT"));
    EGLDisplay dpy = EGL_NO_DISPLAY;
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
    Require(dpy != EGL_NO_DISPLAY && eglInitialize(dpy, nullptr, nullptr), "EGL init");
    eglBindAPI(EGL_OPENGL_ES_API);

    const EGLint cfgAttrs[] = {
        EGL_SURFACE_TYPE, EGL_PBUFFER_BIT,
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_NONE
    };
    EGLConfig cfg = nullptr;
    EGLint ncfg = 0;
    Require(eglChooseConfig(dpy, cfgAttrs, &cfg, 1, &ncfg) && ncfg > 0, "eglChooseConfig");
    const EGLint pbAttrs[] = {EGL_WIDTH, 64, EGL_HEIGHT, 64, EGL_NONE};
    EGLSurface surf = eglCreatePbufferSurface(dpy, cfg, pbAttrs);
    const EGLint ctxAttrs[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctxAttrs);
    Require(surf != EGL_NO_SURFACE && ctx != EGL_NO_CONTEXT &&
                eglMakeCurrent(dpy, surf, surf, ctx),
            "EGL pbuffer makeCurrent");

    const char *renderer = reinterpret_cast<const char *>(glGetString(GL_RENDERER));
    GLint max_tex = 0;
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, &max_tex);
    std::cout << "[Audit] GL_RENDERER = " << (renderer ? renderer : "null")
              << " | GL_MAX_TEXTURE_SIZE = " << max_tex << "\n";
    Require(renderer && std::strstr(renderer, "Metal") != nullptr,
            "ANGLE renderer must be Metal");
    Require(max_tex >= 16384, "GL_MAX_TEXTURE_SIZE >= 16384 for 4K scroll CGs");

    auto cleanup_egl = [&]() {
        artc::SetLogSink({});
        eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        eglDestroyContext(dpy, ctx);
        eglDestroySurface(dpy, surf);
        eglTerminate(dpy);
    };

    // Negative self-test mode: feed corrupted payloads through the exact real
    // validators and guarantee every single one is caught (never false-green).
    if (!mutation_mode.empty()) {
        bool ran_any = false;
        if (mutation_mode == "all" || mutation_mode == "bad-shader") {
            ran_any = true;
            artc::LayerShaders bad_shaders;
            const std::string broken_hlsl =
                "sampler2D samplerFore;\n"
                "float4 main_ps(float2 uv : TEXCOORD0) : COLOR0 {\n"
                "    return undeclared_broken_symbol_xyz(uv + * / ==);\n"
                "}\n";
            const bool accepted = ValidateShaderSource(
                bad_shaders, "system/shader/mutated_bad.hlsl", broken_hlsl);
            bad_shaders.ReleaseGl();
            if (accepted) {
                cleanup_egl();
                MutationEscape("bad-shader compiled without error");
            }
            std::cout << "[Audit][Mutation] bad-shader rejected as expected.\n";
        }
        if (mutation_mode == "all" || mutation_mode == "bad-psb") {
            ran_any = true;
            artc::Compositor comp;
            comp.Init(3840, 2160);
            const std::vector<uint8_t> broken_psb = {
                'P', 'S', 'B', '\0', 0xFF, 0xFF, 0x7F, 0x00, 0xDE, 0xAD, 0xBE, 0xEF
            };
            std::string err;
            const bool accepted = ValidatePsbAndRender(broken_psb, comp, err);
            comp.Shutdown();
            if (accepted) {
                cleanup_egl();
                MutationEscape("bad-psb passed DecodePsb + EmoteModel + EmotePlayer");
            }
            std::cout << "[Audit][Mutation] bad-psb rejected as expected (" << err << ").\n";
        }
        if (mutation_mode == "all" || mutation_mode == "bad-video") {
            ran_any = true;
            auto broken_vid = std::make_shared<std::vector<uint8_t>>(
                std::initializer_list<uint8_t>{'O', 'g', 'g', 'S', 0x00, 0x02, 0xDE, 0xAD, 0xBE, 0xEF});
            std::string err;
            const bool accepted = ValidateVideoDecode(
                broken_vid, /*full_eof=*/true, /*min_frames=*/2, /*check_audio=*/false,
                nullptr, nullptr, nullptr, err);
            if (accepted) {
                cleanup_egl();
                MutationEscape("bad-video passed VideoDecoder::Open + Next");
            }
            std::cout << "[Audit][Mutation] bad-video rejected as expected (" << err << ").\n";
        }
        if (mutation_mode == "all" || mutation_mode == "bad-utf8-script") {
            ran_any = true;
            const uint8_t invalid_utf8[] = {'a', 'b', 0xE4, 0xB8}; // truncated 3-byte sequence
            if (ValidateStrictUtf8(invalid_utf8, sizeof(invalid_utf8))) {
                cleanup_egl();
                MutationEscape("bad-utf8-script accepted truncated UTF-8 sequence");
            }
            lua_State *L = luaL_newstate();
            const std::string broken_lua = "ast = { [1] = function( ??? broken syntax !!! }\n";
            std::string lua_err;
            const bool lua_ok = ValidateLuaChunkSyntax(
                L, reinterpret_cast<const uint8_t *>(broken_lua.data()), broken_lua.size(),
                "script/mutated_bad.ast", lua_err);
            lua_close(L);
            if (lua_ok) {
                cleanup_egl();
                MutationEscape("bad-utf8-script accepted broken Lua/AST syntax");
            }
            artc::AsbScript bad_asb;
            const std::vector<uint8_t> broken_asb = {'B', 'A', 'D', '\0', 0xFF, 0x00};
            if (artc::ParseAsb(broken_asb, &bad_asb)) {
                cleanup_egl();
                MutationEscape("bad-utf8-script accepted malformed ASB header");
            }
            std::cout << "[Audit][Mutation] bad-utf8-script rejected truncated UTF-8, broken Lua ("
                      << lua_err << "), and malformed ASB as expected.\n";
        }
        if (mutation_mode == "all" || mutation_mode == "missing-pack") {
            ran_any = true;
            artc::PackManager bad_pm;
            std::string err;
            const bool accepted = ValidatePackChain(
                fs::path("/nonexistent/amakano3_missing_pack_chain_dir"), bad_pm,
                nullptr, nullptr, err);
            if (accepted) {
                cleanup_egl();
                MutationEscape("missing-pack passed ValidatePackChain");
            }
            std::cout << "[Audit][Mutation] missing-pack rejected as expected (" << err << ").\n";
        }
        cleanup_egl();
        if (!ran_any) {
            MutationEscape("unknown --mutation-check kind: " + mutation_mode);
        }
        Require(false, "[mutation-check=" + mutation_mode +
                           "] injected fault(s) caught by audit validators (expected non-zero exit)");
    }

    // Install strict engine error & E-mote texture size monitor for the real audit
    std::mutex log_mu;
    std::vector<std::string> engine_errors;
    std::vector<std::string> emote_tex_alerts;
    artc::SetLogSink([&](int level, const std::string &msg) {
        std::lock_guard<std::mutex> lk(log_mu);
        if (msg.find("invalid E-mote texture size") != std::string::npos) {
            emote_tex_alerts.push_back(msg);
        }
        if (level >= artc::kLogError) {
            engine_errors.push_back(msg);
        }
    });

    // 2. Open full AMAKANO3 pack chain + XP3 localization overlay & verify mount order + overrides
    artc::PackManager pm;
    size_t xp3_overrides = 0;
    size_t p060_overrides = 0;
    {
        std::string err;
        Require(ValidatePackChain(fs::path(game_dir), pm, &xp3_overrides, &p060_overrides, err), err);
    }
    std::cout << "[Audit] PFS volumes = " << pm.Packs().size()
              << " (.pfs -> .000 -> .060 -> .090..097) | XP3 overlays = "
              << pm.Xp3Overlays().size() << " (entries=4058, xp3_overrides="
              << xp3_overrides << ", patch060_overrides=" << p060_overrides << ")\n";

    std::vector<uint8_t> ini_bytes;
    Require(pm.Read("system.ini", ini_bytes), "Read system.ini from XP3");
    Require(ValidateStrictUtf8(ini_bytes.data(), ini_bytes.size()), "system.ini strict UTF-8");
    artc::Ini ini;
    ini.Parse(std::string(ini_bytes.begin(), ini_bytes.end()));
    Require(ini.GetInt("WINDOWS", "WIDTH", 0) == 3840 &&
                ini.GetInt("WINDOWS", "HEIGHT", 0) == 2160,
            "WINDOWS stage must be 3840x2160");

    // 2b. Verify ALL active UTF-8 text files & scripts (.lua, .ast, .ipt, .tbl, .iet, .asb, .ini, .csv, .sli)
    {
        std::map<std::string, std::string> norm_to_raw;
        for (const auto &pack : pm.Packs()) {
            for (const auto &e : pack->Entries()) {
                norm_to_raw[artc::NormalizeLookupKey(e.name)] = artc::NormalizePackName(e.name);
            }
        }
        for (const auto &ov : pm.Xp3Overlays()) {
            for (const auto &e : ov->Entries()) {
                norm_to_raw[artc::NormalizeLookupKey(e.name)] = artc::NormalizePackName(e.name);
            }
        }

        std::vector<uint8_t> tag_ini;
        if (pm.Read("system/tag.ini", tag_ini) || pm.Read("tag.ini", tag_ini)) {
            artc::InstallTagIniFromText(std::string(tag_ini.begin(), tag_ini.end()));
        }

        lua_State *L = luaL_newstate();
        Require(L != nullptr, "luaL_newstate for script syntax audit");

        size_t utf8_verified = 0;
        size_t lua_cnt = 0, ast_cnt = 0, ipt_cnt = 0, tbl_cnt = 0;
        size_t iet_cnt = 0, asb_cnt = 0, data_txt_cnt = 0;

        for (const auto &[key, raw_path] : norm_to_raw) {
            const size_t dot = key.rfind('.');
            if (dot == std::string::npos) continue;
            const std::string ext = key.substr(dot);
            const bool is_lua_chunk =
                (ext == ".lua" || ext == ".ast" || ext == ".ipt" || ext == ".tbl");
            const bool is_iet = (ext == ".iet");
            const bool is_asb = (ext == ".asb");
            const bool is_data_txt =
                (ext == ".ini" || ext == ".def" || ext == ".csv" || ext == ".sli" || ext == ".txt");
            if (!is_lua_chunk && !is_iet && !is_asb && !is_data_txt) continue;

            std::vector<uint8_t> bytes;
            Require(pm.Read(raw_path, bytes), "Read pack script/text entry " + raw_path);

            if (is_asb) {
                artc::AsbScript parsed_asb;
                Require(artc::ParseAsb(bytes, &parsed_asb) && !parsed_asb.lines.empty(),
                        "ParseAsb failed for " + raw_path);
                ++asb_cnt;
                continue;
            }

            Require(ValidateStrictUtf8(bytes.data(), bytes.size()),
                    "Invalid UTF-8 byte sequence in " + raw_path);
            ++utf8_verified;

            if (is_lua_chunk) {
                std::string lua_err;
                Require(ValidateLuaChunkSyntax(L, bytes.data(), bytes.size(), raw_path, lua_err),
                        "Lua/AST syntax error in " + raw_path + ": " + lua_err);
                if (ext == ".lua") ++lua_cnt;
                else if (ext == ".ast") ++ast_cnt;
                else if (ext == ".ipt") ++ipt_cnt;
                else ++tbl_cnt;
            } else if (is_iet) {
                const size_t off =
                    (bytes.size() >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF)
                        ? 3
                        : 0;
                const std::string txt(reinterpret_cast<const char *>(bytes.data() + off),
                                      bytes.size() - off);
                artc::AsbScript parsed_iet;
                Require(artc::ParseIetScript(artc::PreprocessScript(txt), &parsed_iet) &&
                            !parsed_iet.lines.empty(),
                        "ParseIetScript failed for " + raw_path);
                ++iet_cnt;
            } else {
                ++data_txt_cnt;
            }
        }
        lua_close(L);
        artc::ClearTagIni();

        const size_t total_scripts_and_texts = utf8_verified + asb_cnt;
        std::cout << "[Audit] UTF-8 text & scripts verified: " << total_scripts_and_texts
                  << " entries (strict_utf8=" << utf8_verified
                  << ", lua=" << lua_cnt << ", ast=" << ast_cnt
                  << ", ipt=" << ipt_cnt << ", tbl=" << tbl_cnt
                  << ", iet=" << iet_cnt << ", asb=" << asb_cnt
                  << ", csv_sli_ini=" << data_txt_cnt << ")\n";
        Require(lua_cnt == 61 && ast_cnt == 339 && iet_cnt == 7 && asb_cnt == 3 &&
                    utf8_verified > 20000,
                "Unexpected script/UTF-8 scan counts");
    }

    // 3. Compile ALL unique HLSL/GLSL shaders across XP3 overlay AND PFS packs (92 total)
    std::set<std::string> shader_paths;
    for (const auto &ov : pm.Xp3Overlays()) {
        for (const auto &entry : ov->Entries()) {
            const std::string norm = artc::NormalizePackName(entry.name);
            if (norm.rfind("system/shader/", 0) != 0) continue;
            if (EndsWith(norm, ".hlsl") || EndsWith(norm, ".glsl")) {
                shader_paths.insert(norm);
            }
        }
    }
    for (const auto &pack : pm.Packs()) {
        for (const auto &entry : pack->Entries()) {
            const std::string norm = artc::NormalizePackName(entry.name);
            if (norm.rfind("system/shader/", 0) != 0) continue;
            if (EndsWith(norm, ".hlsl") || EndsWith(norm, ".glsl")) {
                shader_paths.insert(norm);
            }
        }
    }
    artc::LayerShaders shaders;
    size_t shader_ok = 0;
    for (const auto &name : shader_paths) {
        std::vector<uint8_t> code;
        Require(pm.Read(name, code), "Read shader " + name);
        const std::string src(code.begin(), code.end());
        if (ValidateShaderSource(shaders, name, src)) {
            ++shader_ok;
        } else {
            std::cerr << "[Audit] Shader failed to compile on ANGLE Metal: " << name << "\n";
        }
    }
    std::cout << "[Audit] ANGLE Metal shaders compiled & linked: " << shader_ok << "/"
              << shader_paths.size() << "\n";
    Require(shader_paths.size() == 92 && shader_ok == shader_paths.size(),
            "Every one of the 92 shaders across XP3 + PFS must compile & link on ANGLE Metal");
    shaders.ReleaseGl();

    // 4. Load ALL 132 unique E-mote .psb models across XP3 + PFS & render frame 0 of EVERY model on ANGLE Metal
    artc::Compositor comp;
    comp.SetPackManager(&pm);
    comp.Init(3840, 2160);

    std::set<std::string> psb_paths;
    for (const auto &ov : pm.Xp3Overlays()) {
        for (const auto &entry : ov->Entries()) {
            const std::string norm = artc::NormalizePackName(entry.name);
            if (EndsWith(norm, ".psb")) psb_paths.insert(norm);
        }
    }
    for (const auto &pack : pm.Packs()) {
        for (const auto &entry : pack->Entries()) {
            const std::string norm = artc::NormalizePackName(entry.name);
            if (EndsWith(norm, ".psb")) psb_paths.insert(norm);
        }
    }
    size_t psb_count = 0;
    for (const auto &name : psb_paths) {
        std::vector<uint8_t> bytes;
        Require(pm.Read(name, bytes), "Read PSB " + name);
        std::string err;
        Require(ValidatePsbAndRender(bytes, comp, err),
                "E-mote PSB load + frame-0 Metal render failed for " + name + ": " + err);
        ++psb_count;
    }
    {
        std::lock_guard<std::mutex> lk(log_mu);
        Require(emote_tex_alerts.empty(),
                "Detected invalid E-mote texture size alert: " +
                    (emote_tex_alerts.empty() ? std::string() : emote_tex_alerts.front()));
    }
    std::cout << "[Audit] E-mote .psb models verified (all with frame-0 ANGLE Metal GPU render, 0 invalid texture size): "
              << psb_count << "/132\n";
    Require(psb_count == 132, "Expected all 132 E-mote models to load and render cleanly");

    // 5. Verify static FFmpeg decoding of all 3 WMV movies + full-EOF decode of all 56 OGV streams + _m.ogv mask VideoPlayer
    for (const char *rel : {"movie/op_chs.wmv", "movie/yukata_op_chs.wmv", "movie/lx2ymbutf.wmv"}) {
        auto movie_bytes = std::make_shared<std::vector<uint8_t>>();
        if (!pm.Read(rel, *movie_bytes)) {
            *movie_bytes = ReadDiskFile(fs::path(game_dir) / rel);
        }
        size_t wmv_frames = 0;
        int w = 0, h = 0;
        std::string err;
        Require(ValidateVideoDecode(movie_bytes, /*full_eof=*/false, /*min_frames=*/30,
                                    /*check_audio=*/true, &wmv_frames, &w, &h, err),
                std::string("WMV decode ") + rel + ": " + err);
        Require(w == 3840 && h == 2160,
                std::string("Expected 3840x2160 WMV for ") + rel + ", got " +
                    std::to_string(w) + "x" + std::to_string(h));
        std::cout << "[Audit] WMV decoded OK (video " << wmv_frames << " frames + stereo audio): "
                  << rel << " (" << w << "x" << h << ")\n";
    }

    std::set<std::string> ogv_paths;
    for (const auto &ov : pm.Xp3Overlays()) {
        for (const auto &entry : ov->Entries()) {
            const std::string norm = artc::NormalizePackName(entry.name);
            if (EndsWith(norm, ".ogv")) ogv_paths.insert(norm);
        }
    }
    for (const auto &pack : pm.Packs()) {
        for (const auto &entry : pack->Entries()) {
            const std::string norm = artc::NormalizePackName(entry.name);
            if (EndsWith(norm, ".ogv")) ogv_paths.insert(norm);
        }
    }
    size_t ogv_total_frames = 0;
    for (const auto &name : ogv_paths) {
        auto ogv_bytes = std::make_shared<std::vector<uint8_t>>();
        Require(pm.Read(name, *ogv_bytes), "Read OGV " + name);
        size_t frames = 0;
        int w = 0, h = 0;
        std::string err;
        Require(ValidateVideoDecode(ogv_bytes, /*full_eof=*/true, /*min_frames=*/2,
                                    /*check_audio=*/false, &frames, &w, &h, err),
                "Full-EOF OGV decode failed for " + name + ": " + err);
        Require(w > 0 && h > 0, "Invalid OGV dimensions for " + name);
        ogv_total_frames += frames;
    }
    std::cout << "[Audit] All OGV streams decoded to EOF (including 0-byte Theora repeat packets): "
              << ogv_paths.size() << "/56 files (" << ogv_total_frames << " total frames)\n";
    Require(ogv_paths.size() == 56, "Expected all 56 OGV streams in AMAKANO3 packs");

    {
        artc::Audio muted_audio;
        muted_audio.SetMasterMute(true);
        muted_audio.Init(&pm);
        auto base_ogv = std::make_shared<std::vector<uint8_t>>();
        auto mask_ogv = std::make_shared<std::vector<uint8_t>>();
        Require(pm.Read("image/anime/mourou_a.ogv", *base_ogv), "Read mourou_a.ogv");
        Require(pm.Read("image/anime/mourou_a_m.ogv", *mask_ogv), "Read mourou_a_m.ogv");
        artc::VideoPlayer vp(comp, muted_audio);
        while (glGetError() != GL_NO_ERROR) {}
        Require(vp.Start(base_ogv, "audit_video", false, false, 0, 0.0, mask_ogv),
                "VideoPlayer::Start(mourou_a.ogv + mourou_a_m.ogv)");
        Require(vp.Active() && vp.HasMask(), "VideoPlayer must report HasMask() for mourou_a_m.ogv");
        vp.Update(34.0);
        comp.Update(0.0);
        comp.Draw();
        vp.Stop();
        comp.DeleteLayer("audit_video");
        Require(glGetError() == GL_NO_ERROR, "GL clean after masked VideoPlayer draw");
        muted_audio.Shutdown();
        std::cout << "[Audit] Paired alpha-mask VideoPlayer (mourou_a + mourou_a_m.ogv) verified OK.\n";
    }

    comp.Shutdown();

    // 6. Verify BOWG Full-CG unlock archive & BOWX system save parsing
    {
        const auto cg_bytes = ReadDiskFile(fs::path(game_dir) / "全CG存档/amakano3/saveg.dat");
        artc::NativeGlobals globals;
        std::string err;
        Require(artc::DecodeNativeGlobals(cg_bytes, globals, err), "Decode Full-CG saveg.dat: " + err);
        Require(globals.variables.count("g.script") == 1, "Full-CG saveg.dat contains g.script");

        const auto sys_bytes = ReadDiskFile(fs::path(game_dir) / "savedata_chs/system.dat");
        std::map<std::string, std::string> sys_map;
        Require(artc::DecodeNativeSystem(sys_bytes, sys_map, err), "Decode BOWX system.dat: " + err);
        std::cout << "[Audit] BOWG & BOWX save structures verified OK.\n";
    }

    {
        std::lock_guard<std::mutex> lk(log_mu);
        Require(engine_errors.empty(),
                "Engine emitted unexpected kLogError during real-asset audit: " +
                    (engine_errors.empty() ? std::string() : engine_errors.front()));
    }

    cleanup_egl();
    std::cout << "[Audit] ALL AMAKANO3 STATIC & OFFSCREEN METAL AUDITS PASSED.\n";
    return 0;
}
