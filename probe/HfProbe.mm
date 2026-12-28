// HfProbe — in-app test probe for HugeFiles.macos.
// Self-driving: NSTimer pump (0.1s, common modes), [PASS]/[FAIL] lines +
// final "RESULT:" to /tmp/claude-502/g02-probe/hf-probe.log, done marker
// hf-probe-done. Protects the user's tabs: only the chunk buffer the
// plugin itself created is closed (save point first). Requires the ini to
// be seeded by the orchestrator (quietMode=true) BEFORE launch — the probe
// re-seeds and hot-reloads it anyway via hfTestReloadSettings.

#import <Cocoa/Cocoa.h>

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"

#include <dlfcn.h>
#include <sys/stat.h>

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#define PROBE_DIR "/tmp/claude-502/g02-probe"
#define LOG_PATH PROBE_DIR "/hf-probe.log"
#define DONE_PATH PROBE_DIR "/hf-probe-done"

static NppData g_npp;
static FuncItem g_fi[1];
static FILE *g_log = nullptr;
static int g_pass = 0, g_fail = 0;
static int g_step = 0;
static int g_waitTicks = 0;
static NSTimer *g_timer = nil;

// dlsym'd HugeFiles test hooks
static int (*hfOpenPath)(const char *) = nullptr;
static int (*hfCommand)(int) = nullptr;
static int (*hfState)(char *, int) = nullptr;
static int (*hfChunkInfo)(int, long long *, long long *) = nullptr;
static int (*hfReload)(void) = nullptr;
static int (*hfToFolder)(const char *) = nullptr;

static void *g_keeperBuffer = nullptr;
static void *g_chunkBuffer = nullptr;
static void *g_chunkBuffer2 = nullptr;
static std::string g_textFixture;   // fixture file content
static long long g_lastChunkStart = -1, g_lastChunkEnd = -1;

static void logline(const char *fmt, ...) {
    if (!g_log) return;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(g_log, fmt, ap);
    va_end(ap);
    fputc('\n', g_log);
    fflush(g_log);
}

static void check(bool ok, const char *what) {
    if (ok) {
        g_pass++;
        logline("[PASS] %s", what);
    } else {
        g_fail++;
        logline("[FAIL] %s", what);
    }
}

static intptr_t sendNpp(uint32_t msg, uintptr_t w, intptr_t l) {
    return g_npp._sendMessage(g_npp._nppHandle, msg, w, l);
}

static intptr_t sendSci(uint32_t msg, uintptr_t w, intptr_t l) {
    int which = 0;
    g_npp._sendMessage(g_npp._nppHandle, NPPM_GETCURRENTSCINTILLA, 0,
                       (intptr_t)&which);
    NppHandle h = which == 1 ? g_npp._scintillaSecondHandle
                             : g_npp._scintillaMainHandle;
    return g_npp._sendMessage(h, msg, w, l);
}

static std::string sciText(void) {
    intptr_t len = sendSci(SCI_GETLENGTH, 0, 0);
    std::string out;
    out.resize((size_t)len + 1);
    sendSci(SCI_GETTEXT, (uintptr_t)len + 1, (intptr_t)out.data());
    out.resize((size_t)len);
    return out;
}

static std::string hfStateStr(void) {
    char buf[4096] = {0};
    if (hfState) hfState(buf, sizeof(buf));
    return buf;
}

static bool stateHas(const char *needle) {
    return hfStateStr().find(needle) != std::string::npos;
}

static void writeFileRaw(const char *path, const std::string &content) {
    FILE *f = fopen(path, "wb");
    if (!f) return;
    fwrite(content.data(), 1, content.size(), f);
    fclose(f);
}

static std::string readFileRaw(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return "";
    std::string out;
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), f)) > 0) out.append(buf, n);
    fclose(f);
    return out;
}

// find the HugeFiles submenu under Plugins
static NSMenu *findHugeFilesMenu(void) {
    // On this host the menu-bar ITEM's title is empty; the attached
    // NSMenu's title carries "Plugins" (proven probe pattern).
    for (NSMenuItem *top in [NSApp mainMenu].itemArray) {
        if (!top.submenu) continue;
        if (!([top.submenu.title isEqualToString:@"Plugins"] ||
              [top.title isEqualToString:@"Plugins"]))
            continue;
        for (NSMenuItem *item in top.submenu.itemArray) {
            if ([item.title isEqualToString:@"HugeFiles"] && item.submenu)
                return item.submenu;
        }
    }
    return nil;
}

static NSView *findViewByIdent(NSView *root, NSString *ident) {
    if ([root.identifier isEqualToString:ident]) return root;
    for (NSView *sub in root.subviews) {
        NSView *hit = findViewByIdent(sub, ident);
        if (hit) return hit;
    }
    return nil;
}

static NSWindow *findWindowByIdent(NSString *ident) {
    for (NSWindow *w in [NSApp windows])
        if ([w.identifier isEqualToString:ident]) return w;
    return nil;
}

static void finish(void) {
    logline("RESULT: %s (%d pass, %d fail)",
            g_fail ? "FAILURES" : "ALL PASS", g_pass, g_fail);
    if (g_log) fclose(g_log);
    g_log = nullptr;
    writeFileRaw(DONE_PATH, "done\n");
    [g_timer invalidate];
    g_timer = nil;
}

static void seedIni(void) {
    char cfg[2048] = {0};
    sendNpp(NPPM_GETPLUGINSCONFIGDIR, sizeof(cfg), (intptr_t)cfg);
    std::string dir = std::string(cfg) + "/HugeFiles";
    mkdir(dir.c_str(), 0755);
    writeFileRaw((dir + "/HugeFiles.ini").c_str(),
                 "delimiter=\\n\n"
                 "minChunk=1000\n"
                 "maxChunk=2000\n"
                 "previewLength=20\n"
                 "autoInferBestDelimiterAndTolerance=false\n"
                 "parseNonJsonAsJson=false\n"
                 "parseJsonAsJson=true\n"
                 "quietMode=true\n");
}

static void step(void) {
    @try {
        switch (g_step) {
            case 0: {  // init: log, dlsym, settings
                mkdir("/tmp/claude-502", 0755);
                mkdir(PROBE_DIR, 0755);
                g_log = fopen(LOG_PATH, "wb");
                logline("HfProbe start");
                g_keeperBuffer =
                    (void *)sendNpp(NPPM_GETCURRENTBUFFERID, 0, 0);
                NSString *dylib = [NSHomeDirectory()
                    stringByAppendingPathComponent:
                        @"Library/Application Support/Nextpad++/plugins/"
                        @"HugeFiles/HugeFiles.dylib"];
                void *h = dlopen(dylib.UTF8String, RTLD_NOW);
                check(h != nullptr, "HugeFiles dylib handle");
                if (h) {
                    hfOpenPath = (int (*)(const char *))dlsym(h, "hfTestOpenPath");
                    hfCommand = (int (*)(int))dlsym(h, "hfTestCommand");
                    hfState = (int (*)(char *, int))dlsym(h, "hfTestState");
                    hfChunkInfo = (int (*)(int, long long *, long long *))dlsym(
                        h, "hfTestChunkInfo");
                    hfReload = (int (*)(void))dlsym(h, "hfTestReloadSettings");
                    hfToFolder =
                        (int (*)(const char *))dlsym(h, "hfTestChunksToFolder");
                }
                check(hfOpenPath && hfCommand && hfState && hfChunkInfo &&
                          hfReload && hfToFolder,
                      "test hooks resolved");
                if (!hfOpenPath || !hfReload) {
                    finish();
                    return;
                }
                seedIni();
                hfReload();
                check(stateHas("chunks=-1"), "no chunker at start");
                g_step = 1;
                break;
            }
            case 1: {  // menu parity
                NSMenu *menu = findHugeFilesMenu();
                check(menu != nil, "Plugins > HugeFiles menu present");
                if (menu) {
                    const char *names[] = {
                        "Choose file", "Settings", "Exit file", "First chunk",
                        "Previous chunk", "Next chunk", "Last chunk",
                        "Open chunk panel", "Search for text in file",
                        "Chunks to folder", "About"};
                    int found = 0, seps = 0;
                    for (NSMenuItem *mi in menu.itemArray) {
                        if (mi.separatorItem) { seps++; continue; }
                        for (const char *n : names)
                            if ([mi.title isEqualToString:@(n)]) { found++; break; }
                    }
                    check(found == 11, "all 11 named menu items");
                    check(seps == 3, "3 separators render as separators");
                }
                g_step = 2;
                break;
            }
            case 2: {  // text fixture + open
                g_textFixture.clear();
                for (int i = 0; i < 3000; i++) {
                    char line[64];
                    snprintf(line, sizeof(line),
                             "line %05d abcdefghijklmnopqrstuvwxyz\n", i);
                    g_textFixture += line;
                }
                writeFileRaw(PROBE_DIR "/hf-fixture.txt", g_textFixture);
                int rc = hfOpenPath(PROBE_DIR "/hf-fixture.txt");
                check(rc == 1, "openPath(text fixture)");
                check(stateHas("json=0") && stateHas("chunks=0"),
                      "text chunker ready, no chunks yet");
                hfCommand(4);  // First chunk (may bind buffer async)
                g_waitTicks = 0;
                g_step = 3;
                break;
            }
            case 3: {  // wait for first chunk buffer
                if (!stateHas("sel=0") ||
                    (void *)sendNpp(NPPM_GETCURRENTBUFFERID, 0, 0) ==
                        g_keeperBuffer) {
                    if (++g_waitTicks > 50) {
                        check(false, "first chunk opened (timeout)");
                        g_step = 20;
                    }
                    break;
                }
                void *cur = (void *)sendNpp(NPPM_GETCURRENTBUFFERID, 0, 0);
                check(cur != g_keeperBuffer, "chunk buffer is a new tab");
                g_chunkBuffer = cur;
                long long s0 = -1, e0 = -1;
                hfChunkInfo(0, &s0, &e0);
                std::string text = sciText();
                check(s0 == 0 && e0 >= 1000 && e0 <= 2000,
                      "chunk 0 bounds within [minChunk,maxChunk]");
                check(text == g_textFixture.substr(0, (size_t)e0),
                      "chunk 0 text == file bytes [0,end)");
                check(!text.empty() && text.back() == '\n',
                      "chunk 0 ends on the \\n delimiter");
                hfCommand(6);  // Next
                hfCommand(6);  // Next
                g_step = 4;
                break;
            }
            case 4: {  // chunk 2 exact window + buffer reuse
                check(stateHas("sel=2"), "next x2 lands on chunk 2");
                long long s2 = -1, e2 = -1;
                hfChunkInfo(2, &s2, &e2);
                std::string text = sciText();
                check(s2 > 0 && e2 > s2 &&
                          text == g_textFixture.substr((size_t)s2,
                                                       (size_t)(e2 - s2)),
                      "chunk 2 text == exact file window");
                check((void *)sendNpp(NPPM_GETCURRENTBUFFERID, 0, 0) ==
                          g_chunkBuffer,
                      "same chunk buffer reused");
                hfCommand(5);  // Previous
                check(stateHas("sel=1"), "previous lands on chunk 1");
                hfCommand(7);  // Last
                g_step = 5;
                break;
            }
            case 5: {  // last chunk + full coverage
                if (!stateHas("finished=1")) {
                    if (++g_waitTicks > 100) {
                        check(false, "last chunk finished (timeout)");
                        g_step = 20;
                    }
                    break;
                }
                std::string st = hfStateStr();
                check(true, "last chunk finished chunking");
                // contiguity + coverage
                long long prevEnd = 0, s = -1, e = -1;
                int idx = 0;
                bool contiguous = true;
                while (hfChunkInfo(idx, &s, &e)) {
                    if (s != prevEnd) contiguous = false;
                    prevEnd = e;
                    g_lastChunkStart = s;
                    g_lastChunkEnd = e;
                    idx++;
                }
                check(contiguous, "text chunks are contiguous");
                check(prevEnd == (long long)g_textFixture.size(),
                      "chunks cover the whole file");
                std::string text = sciText();
                check(text == g_textFixture.substr(
                                  (size_t)g_lastChunkStart,
                                  (size_t)(g_lastChunkEnd - g_lastChunkStart)),
                      "last chunk text == exact file tail");
                g_step = 6;
                break;
            }
            case 6: {  // panel toggle
                check(stateHas("panelVisible=0"), "panel hidden initially");
                hfCommand(9);
                check(stateHas("panelVisible=1"), "panel toggles visible");
                hfCommand(9);
                check(stateHas("panelVisible=0"), "panel toggles hidden");
                g_step = 7;
                break;
            }
            case 7: {  // JSON fixture
                std::string json = "[\n";
                for (int i = 0; i < 400; i++)
                    json += "  " + std::to_string(100000 + i) + ",\n";
                json += "  999\n]\n";
                writeFileRaw(PROBE_DIR "/hf-fixture.json", json);
                int rc = hfOpenPath(PROBE_DIR "/hf-fixture.json");
                check(rc == 1, "openPath(json fixture)");
                check(stateHas("json=1"), "json chunker selected by extension");
                hfCommand(7);  // Last chunk -> AddAllChunks
                g_waitTicks = 0;
                g_step = 8;
                break;
            }
            case 8: {  // JSON chunk checks
                if (!stateHas("finished=1") ||
                    (void *)sendNpp(NPPM_GETCURRENTBUFFERID, 0, 0) ==
                        g_chunkBuffer) {
                    if (++g_waitTicks > 100) {
                        check(false, "json chunking finished (timeout)");
                        g_step = 20;
                    }
                    break;
                }
                std::string st = hfStateStr();
                size_t cpos = st.find(";chunks=");
                int chunks = cpos != std::string::npos
                                 ? atoi(st.c_str() + cpos + 8)
                                 : -1;
                check(chunks >= 2, "json fixture split into >=2 chunks");
                g_chunkBuffer2 = (void *)sendNpp(NPPM_GETCURRENTBUFFERID, 0, 0);
                check(g_chunkBuffer2 != g_chunkBuffer,
                      "json chunks use a fresh buffer");
                std::string text = sciText();
                while (!text.empty() &&
                       (text.back() == '\n' || text.back() == '\r' ||
                        text.back() == ' ' || text.back() == '\t'))
                    text.pop_back();
                check(!text.empty() && text.front() == '[' &&
                          text.back() == ']',
                      "last json chunk bracket-wrapped (valid JSON window, "
                      "tail whitespace is the document's own)");
                hfCommand(4);  // First chunk
                std::string first = sciText();
                check(!first.empty() && first.front() == '[' &&
                          first.back() == ']',
                      "first json chunk bracket-wrapped");
                g_step = 9;
                break;
            }
            case 9: {  // find/replace: reopen text fixture, search
                hfOpenPath(PROBE_DIR "/hf-fixture.txt");
                hfCommand(10);  // Search for text in file
                NSWindow *w = findWindowByIdent(@"hf.fr.window");
                check(w != nil, "find/replace window opened");
                if (!w) { g_step = 20; break; }
                NSTextField *pat = (NSTextField *)findViewByIdent(
                    w.contentView, @"hf.fr.pattern");
                NSButton *search = (NSButton *)findViewByIdent(
                    w.contentView, @"hf.fr.search");
                check(pat && search, "find/replace fields found");
                if (!pat || !search) { g_step = 20; break; }
                pat.stringValue = @"line 00042";
                [search performClick:nil];
                g_waitTicks = 0;
                g_step = 10;
                break;
            }
            case 10: {  // wait for search result
                if (stateHas("busy=1")) {
                    if (++g_waitTicks > 100) {
                        check(false, "search completed (timeout)");
                        g_step = 20;
                    }
                    break;
                }
                NSWindow *w = findWindowByIdent(@"hf.fr.window");
                NSTextField *count = w ? (NSTextField *)findViewByIdent(
                                             w.contentView, @"hf.fr.count")
                                       : nil;
                if (!count || count.stringValue.length == 0) {
                    if (++g_waitTicks > 100) {
                        check(false, "search count label (timeout)");
                        g_step = 20;
                    }
                    break;
                }
                check([count.stringValue isEqualToString:@"Found 1 results"],
                      "search found exactly 1 result");
                // replace to a new file
                NSTextField *rep = (NSTextField *)findViewByIdent(
                    w.contentView, @"hf.fr.replacement");
                NSTextField *target = (NSTextField *)findViewByIdent(
                    w.contentView, @"hf.fr.target");
                NSButton *replace = (NSButton *)findViewByIdent(
                    w.contentView, @"hf.fr.replace");
                check(rep && target && replace, "replace fields found");
                if (!rep || !target || !replace) { g_step = 20; break; }
                unlink(PROBE_DIR "/hf-replaced.txt");
                rep.stringValue = @"LINE-REPLACED";
                target.stringValue = @(PROBE_DIR "/hf-replaced.txt");
                [replace performClick:nil];
                g_waitTicks = 0;
                g_step = 11;
                break;
            }
            case 11: {  // verify replaced file
                if (stateHas("busy=1")) {
                    if (++g_waitTicks > 200) {
                        check(false, "replace completed (timeout)");
                        g_step = 20;
                    }
                    break;
                }
                std::string replaced =
                    readFileRaw(PROBE_DIR "/hf-replaced.txt");
                if (replaced.empty() && ++g_waitTicks <= 100) break;
                std::string expected = g_textFixture;
                size_t pos = expected.find("line 00042");
                if (pos != std::string::npos)
                    expected.replace(pos, strlen("line 00042"),
                                     "LINE-REPLACED");
                check(replaced == expected,
                      "replace-to-file output byte-exact");
                NSWindow *w = findWindowByIdent(@"hf.fr.window");
                if (w) [w close];
                g_step = 12;
                break;
            }
            case 12: {  // chunks to folder
                mkdir(PROBE_DIR "/hf-chunks", 0755);
                int written = hfToFolder(PROBE_DIR "/hf-chunks");
                check(written >= 2, "chunks-to-folder wrote files");
                // concatenation == original (text chunks are contiguous)
                std::string concat;
                int idx = 0;
                long long s = -1, e = -1;
                while (hfChunkInfo(idx, &s, &e)) {
                    char p[512];
                    snprintf(p, sizeof(p), PROBE_DIR "/hf-chunks/chunk_%lld.txt",
                             s);
                    concat += readFileRaw(p);
                    idx++;
                }
                check(idx == written, "one file per chunk");
                check(concat == g_textFixture,
                      "concatenated chunk files == original");
                g_step = 13;
                break;
            }
            case 13: {  // exit file
                hfCommand(2);
                check(stateHas("chunks=-1"), "exit file clears chunker");
                g_step = 20;
                break;
            }
            case 20: {  // cleanup: close our chunk tabs, one per tick
                void *target = g_chunkBuffer ? g_chunkBuffer : g_chunkBuffer2;
                if (target) {
                    intptr_t pos = sendNpp(NPPM_GETPOSFROMBUFFERID,
                                           (uintptr_t)target, 0);
                    if (pos >= 0) {
                        sendNpp(NPPM_ACTIVATEDOC, (uintptr_t)((pos >> 30) & 3),
                                (intptr_t)(pos & 0x3FFFFFFF));
                        if ((void *)sendNpp(NPPM_GETCURRENTBUFFERID, 0, 0) ==
                            target) {
                            sendSci(SCI_SETSAVEPOINT, 0, 0);
                            sendNpp(NPPM_MENUCOMMAND, 0, 41003);  // close
                        }
                    }
                    if (target == g_chunkBuffer) g_chunkBuffer = nullptr;
                    else g_chunkBuffer2 = nullptr;
                    break;  // next tick closes the other / proceeds
                }
                g_waitTicks = 0;
                g_step = 21;
                break;
            }
            case 21: {  // confirm close settled, finish
                if (++g_waitTicks < 5) break;  // let the close settle
                finish();
                break;
            }
            default:
                finish();
                break;
        }
    } @catch (NSException *e) {
        logline("[FAIL] exception in step %d: %s", g_step,
                e.reason.UTF8String);
        g_fail++;
        finish();
    }
}

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) { g_npp = data; }

NPP_EXPORT const char *getName() { return "HfProbe"; }

static void probeNoop(void) {}

NPP_EXPORT FuncItem *getFuncsArray(int *count) {
    std::strncpy(g_fi[0]._itemName, "HfProbe (self-running)",
                 sizeof(g_fi[0]._itemName) - 1);
    g_fi[0]._pFunc = &probeNoop;
    g_fi[0]._init2Check = false;
    g_fi[0]._pShKey = nullptr;
    *count = 1;
    return g_fi;
}

NPP_EXPORT void beNotified(SCNotification *notification) {
    if (!notification) return;
    if (notification->nmhdr.code == NPPN_READY && !g_timer) {
        g_timer = [NSTimer timerWithTimeInterval:0.1
                                         repeats:YES
                                           block:^(NSTimer *t) {
                                             step();
                                           }];
        [[NSRunLoop mainRunLoop] addTimer:g_timer
                                  forMode:NSRunLoopCommonModes];
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }

NPP_EXPORT int isUnicode() { return 1; }

}  // extern "C"
