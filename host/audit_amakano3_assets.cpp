// audit_amakano3_assets.cpp — Read-only static & offscreen ANGLE Metal pbuffer
// verification of AMAKANO3 packs, XP3 overlay, 69 shaders, 132 E-mote models,
// WMV/OGV static FFmpeg decoding, and BOWX/BOWG save structures.
// Never opens a window and never touches user save directories.

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>

#include "config/ini.h"
#include "pack/pack_manager.h"
#include "render/compositor.h"
#include "render/emote_model.h"
#include "render/emote_player.h"
#include "render/layer_shader.h"
#include "render/video_decoder.h"
#include "save/native_save.h"

#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <memory>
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

std::vector<uint8_t> ReadDiskFile(const fs::path &p) {
    std::ifstream in(p, std::ios::binary | std::ios::ate);
    Require(bool(in), "open file " + p.string());
    const auto sz = static_cast<size_t>(in.tellg());
    std::vector<uint8_t> buf(sz);
    in.seekg(0);
    if (sz > 0) Require(bool(in.read(reinterpret_cast<char *>(buf.data()), sz)), "read " + p.string());
    return buf;
}

} // namespace

int main(int argc, char **argv) {
    const char *home_env = std::getenv("HOME");
    const std::string default_dir =
        (home_env && home_env[0]) ? (std::string(home_env) + "/Projects/AMAKANO3") : std::string();
    const std::string game_dir = (argc >= 2) ? argv[1] : default_dir;
    Require(!game_dir.empty(), "Usage: audit_amakano3_assets <game_dir>");
    setenv("ANGLE_DEFAULT_PLATFORM", "metal", 1);

    // 1. Initialize offscreen ANGLE Metal pbuffer context
    PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplayEXT =
        reinterpret_cast<PFNEGLGETPLATFORMDISPLAYEXTPROC>(
            eglGetProcAddress("eglGetPlatformDisplayEXT"));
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

    // 2. Open full AMAKANO3 pack chain + XP3 localization overlay
    artc::PackManager pm;
    Require(pm.OpenChain((fs::path(game_dir) / "Amakano3.pfs").string(), {}),
            "PackManager::OpenChain(Amakano3.pfs)");
    std::cout << "[Audit] PFS volumes = " << pm.Packs().size()
              << " | XP3 overlays = " << pm.Xp3Overlays().size() << "\n";
    Require(pm.Packs().size() == 11, "Expected all 11 PFS volumes (.pfs + .000 + .060 + .090..097)");
    Require(pm.Xp3Overlays().size() >= 1 && pm.Xp3Overlays()[0]->FileCount() == 4058,
            "Expected Amakano3_chs.xp3 with 4058 entries");
    Require(pm.FindFont() == "font/SourceHanSansSC-Medium.otf",
            "FindFont must resolve SourceHanSansSC-Medium.otf from XP3");

    std::vector<uint8_t> ini_bytes;
    Require(pm.Read("system.ini", ini_bytes), "Read system.ini from XP3");
    artc::Ini ini;
    ini.Parse(std::string(ini_bytes.begin(), ini_bytes.end()));
    Require(ini.GetInt("WINDOWS", "WIDTH", 0) == 3840 &&
                ini.GetInt("WINDOWS", "HEIGHT", 0) == 2160,
            "WINDOWS stage must be 3840x2160");

    // 3. Compile ALL HLSL/GLSL shaders in Amakano3_chs.xp3 on ANGLE Metal
    artc::LayerShaders shaders;
    size_t shader_ok = 0, shader_total = 0;
    for (const auto &entry : pm.Xp3Overlays()[0]->Entries()) {
        if (entry.name.rfind("system/shader/", 0) != 0) continue;
        if (entry.name.find(".hlsl") == std::string::npos &&
            entry.name.find(".glsl") == std::string::npos) continue;
        ++shader_total;
        std::vector<uint8_t> code;
        Require(pm.Read(entry.name, code), "Read shader " + entry.name);
        const std::string src(code.begin(), code.end());
        if (shaders.Load(entry.name, src)) {
            ++shader_ok;
        } else {
            std::cerr << "[Audit] Shader failed to compile on ANGLE Metal: " << entry.name << "\n";
        }
    }
    std::cout << "[Audit] ANGLE Metal shaders compiled: " << shader_ok << "/" << shader_total << "\n";
    Require(shader_total > 0 && shader_ok == shader_total,
            "Every shader in Amakano3_chs.xp3 must compile on ANGLE Metal");
    shaders.ReleaseGl();

    // 4. Load ALL E-mote .psb models across .091..097 & render a 4K E-mote frame on ANGLE Metal
    artc::Compositor comp;
    comp.SetPackManager(&pm);
    comp.Init(3840, 2160);

    size_t psb_count = 0;
    bool rendered_sample_emote = false;
    for (const auto &pack : pm.Packs()) {
        for (const auto &entry : pack->Entries()) {
            if (entry.name.size() < 4 ||
                entry.name.substr(entry.name.size() - 4) != ".psb") continue;
            std::vector<uint8_t> bytes;
            Require(pm.Read(entry.name, bytes), "Read PSB " + entry.name);
            artc::PsbDocument doc;
            std::string err;
            Require(artc::DecodePsb(bytes, doc, err), "DecodePsb " + entry.name + ": " + err);
            auto model = std::make_shared<artc::EmoteModel>();
            Require(model->Load(std::move(doc), err), "EmoteModel::Load " + entry.name + ": " + err);
            artc::EmotePlayer player;
            Require(player.Load(std::move(model), err), "EmotePlayer::Load " + entry.name + ": " + err);
            if (!rendered_sample_emote) {
                player.SetLayerSize(3840, 2160);
                Require(player.Update(0.0, &comp, "audit_emote"),
                        "EmotePlayer::Update GPU upload on ANGLE Metal: " + entry.name);
                comp.Update(0.0);
                comp.Draw();
                player.RemoveLayers(comp, "audit_emote");
                rendered_sample_emote = true;
            }
            ++psb_count;
        }
    }
    comp.Shutdown();
    std::cout << "[Audit] E-mote .psb models verified (with live ANGLE Metal GPU render): " << psb_count << "\n";
    Require(psb_count == 132, "Expected all 132 E-mote models to load cleanly");

    // 5. Verify static FFmpeg decoding of WMV (wmv2+wmav2 & wmv2+wmalossless) and OGV (theora)
    for (const char *rel : {"movie/op_chs.wmv", "movie/lx2ymbutf.wmv", "image/anime/3_say09_a.ogv"}) {
        auto movie_bytes = std::make_shared<std::vector<uint8_t>>();
        Require(pm.Read(rel, *movie_bytes), std::string("Read movie ") + rel);
        artc::VideoDecoder dec;
        Require(dec.Open(movie_bytes), std::string("VideoDecoder::Open ") + rel);
        artc::VideoDecoder::Frame frame;
        Require(dec.Next(frame) && frame.width == 3840 && frame.height == 2160,
                std::string("Decode 4K first frame of ") + rel);
        if (std::strstr(rel, ".wmv") != nullptr) {
            auto aud = dec.OpenAudio(false);
            Require(aud != nullptr, std::string("OpenAudio ") + rel);
            std::vector<int16_t> pcm(4096);
            Require(aud->ReadStereo(pcm.data(), 2048) > 0, std::string("Decode audio ") + rel);
        }
        std::cout << "[Audit] Movie decoded OK: " << rel << " (" << frame.width << "x" << frame.height << ")\n";
    }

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

    eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroyContext(dpy, ctx);
    eglDestroySurface(dpy, surf);
    eglTerminate(dpy);
    std::cout << "[Audit] ALL AMAKANO3 STATIC & OFFSCREEN METAL AUDITS PASSED.\n";
    return 0;
}
