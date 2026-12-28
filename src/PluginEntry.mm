// HugeFiles.macos — macOS port of HugeFiles (original Windows plugin by
// Mark Johnston Olson (molsonkiko), Apache-2.0,
// https://github.com/molsonkiko/HugeFiles — C#/WinForms; this port is a
// native rewrite against the Nextpad++ macOS plugin API).
//
// Menu parity with Main.cs (mnemonics stripped — this host shows FuncItem
// names verbatim): Choose file / Settings / Exit file / First-Previous-
// Next-Last chunk / Open chunk panel / Search for text in file / Chunks to
// folder / About. Upstream's "Run tests" menu entry is replaced by the
// offline hf_test target. Settings live in
// plugins/Config/HugeFiles/HugeFiles.ini.
//
// Divergences (see README): the chunk buffer is tracked by BUFFERID and
// re-activated via NPPM_ACTIVATEDOC instead of upstream's tab-title-string
// matching (which upstream itself documents as broken for renamed untitled
// tabs); Alt-only default shortcuts became Ctrl+Option chords; quietMode
// suppresses informational alerts.

#import <Cocoa/Cocoa.h>

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"

#import "HfUi.h"

#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <string>

#define PLUGIN_NAME "HugeFiles"
static const int NB_FUNC = 14;
static const int kPanelCmdIndex = 9;
static const int IDM_FILE_NEW = 41001;

static NppData g_nppData;
static FuncItem g_funcItem[NB_FUNC];
static ShortcutKey g_keys[6];
static hf::Settings g_settings;
static HfController *g_controller = nil;

static std::string iniPath(void) {
    char buf[2048] = {0};
    g_nppData._sendMessage(g_nppData._nppHandle, NPPM_GETPLUGINSCONFIGDIR,
                           sizeof(buf), (intptr_t)buf);
    if (!buf[0]) return "";
    std::string dir = std::string(buf) + "/" PLUGIN_NAME;
    mkdir(dir.c_str(), 0755);
    return dir + "/HugeFiles.ini";
}

// ── HfController ─────────────────────────────────────────────────────────────

@implementation HfController

+ (HfController *)shared {
    return g_controller;
}

- (intptr_t)sendNpp:(uint32_t)msg w:(uintptr_t)w l:(intptr_t)l {
    return self.nppData._sendMessage(self.nppData._nppHandle, msg, w, l);
}

- (intptr_t)sendSci:(uint32_t)msg w:(uintptr_t)w l:(intptr_t)l {
    int which = 0;
    self.nppData._sendMessage(self.nppData._nppHandle,
                              NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    NppHandle h = which == 1 ? self.nppData._scintillaSecondHandle
                             : self.nppData._scintillaMainHandle;
    return self.nppData._sendMessage(h, msg, w, l);
}

- (void)alertInfo:(NSString *)title text:(NSString *)text {
    if (self.settings->quietMode) {
        fprintf(stderr, "[HugeFiles] %s: %s\n", title.UTF8String,
                text.UTF8String);
        return;
    }
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = title;
    a.informativeText = text;
    [a runModal];
}

- (void)alertError:(NSString *)title text:(NSString *)text {
    if (self.settings->quietMode) {
        fprintf(stderr, "[HugeFiles] ERROR %s: %s\n", title.UTF8String,
                text.UTF8String);
        return;
    }
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = title;
    a.informativeText = text;
    [a runModal];
}

- (BOOL)confirm:(NSString *)title text:(NSString *)text {
    if (self.settings->quietMode) return YES;
    NSAlert *a = [[NSAlert alloc] init];
    a.alertStyle = NSAlertStyleWarning;
    a.messageText = title;
    a.informativeText = text;
    [a addButtonWithTitle:@"Yes"];
    [a addButtonWithTitle:@"No"];
    return [a runModal] == NSAlertFirstButtonReturn;
}

- (BOOL)warnTooManyChunksGate:(int64_t)chunkSize {
    auto chunker = self.chunker;
    if (!chunker) return NO;
    int64_t estimated = chunker->estimatedChunkCount(chunkSize);
    if (estimated > hf::BaseChunker::kLargeChunkNumber) {
        return [self
            confirm:@"Warning: chunk size too small!"
               text:[NSString stringWithFormat:
                                  @"Adding all chunks of this file will "
                                  @"result in the creation of at least %lld "
                                  @"chunks. This could be very slow and "
                                  @"memory-intensive. Do you want to proceed?",
                                  (long long)estimated]];
    }
    return YES;
}

- (BOOL)whineIfNoChunker {
    if (!self.chunker) {
        [self alertError:@"No file selected for HugeFiles"
                    text:@"No open file to chunk!"];
        return YES;
    }
    return NO;
}

- (void)maybeReportChunkerError {
    auto chunker = self.chunker;
    if (chunker && !chunker->lastError.empty()) {
        [self alertError:@"Error while parsing JSON"
                    text:[NSString
                             stringWithUTF8String:chunker->lastError.c_str()]];
        chunker->lastError.clear();
    }
}

// ── file lifecycle ───────────────────────────────────────────────────────────

- (void)chooseFile {
    if (self.busy) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.title = @"Open file for chunking with HugeFiles";
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = NO;
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;
    [self openPath:panel.URL.path];
}

- (BOOL)openPath:(NSString *)path {
    if (self.busy) return NO;
    std::string fname = path.UTF8String;
    hf::Settings *s = self.settings;
    bool isJson = (s->parseJsonAsJson &&
                   [path.lowercaseString hasSuffix:@".json"]) ||
                  s->parseNonJsonAsJson;
    std::string err;
    auto chunker = self.chunker;
    if (!chunker || (self.chunkerIsJson && !isJson) ||
        (!self.chunkerIsJson && isJson)) {
        std::shared_ptr<hf::BaseChunker> fresh;
        if (isJson) {
            auto jc =
                std::make_shared<hf::JsonChunker>(s->minChunk, s->maxChunk);
            jc->previewLength = s->previewLength;
            fresh = jc;
        } else {
            auto tc = std::make_shared<hf::TextChunker>(
                s->delimiter, s->minChunk, s->maxChunk);
            tc->autoInferBestDelimiterAndTolerance =
                s->autoInferBestDelimiterAndTolerance;
            tc->previewLength = s->previewLength;
            fresh = tc;
        }
        if (!fresh->openFile(fname, err)) {
            [self alertError:@"HugeFiles"
                        text:[NSString stringWithUTF8String:err.c_str()]];
            return NO;
        }
        self.chunker = fresh;
        self.chunkerIsJson = isJson;
        self.chunkBufferID = nullptr;
    } else {
        if (!chunker->chooseNewFile(fname, err)) {
            [self alertError:@"HugeFiles"
                        text:[NSString stringWithUTF8String:err.c_str()]];
            return NO;
        }
        // upstream keeps the viewing buffer bound across a same-type switch
    }
    [self refreshPanel];
    // upstream recreates the find/replace form for the new file if open
    hfCloseFindReplaceWindow();
    return YES;
}

- (void)exitFile {
    if (self.busy) return;
    if (self.panelHandle && self.panelVisible) {
        [self sendNpp:NPPM_DMM_HIDEPANEL w:(uintptr_t)self.panelHandle l:0];
        self.panelVisible = NO;
        if (self.panelCmdID)
            [self sendNpp:NPPM_SETMENUITEMCHECK w:(uintptr_t)self.panelCmdID
                        l:0];
    }
    self.chunker = nullptr;
    self.chunkerIsJson = NO;
    self.chunkBufferID = nullptr;
    hfCloseFindReplaceWindow();
    [self refreshPanel];
}

// ── chunk viewing ────────────────────────────────────────────────────────────

- (BOOL)bufferStillOpen:(void *)bufferID {
    if (!bufferID) return NO;
    intptr_t pos =
        [self sendNpp:NPPM_GETPOSFROMBUFFERID w:(uintptr_t)bufferID l:0];
    return pos >= 0;
}

- (void)openChunk:(int)chunkNum {
    auto chunker = self.chunker;
    if (!chunker || self.busy) return;
    if (chunkNum < 0) return;
    std::string text;
    try {
        text = chunker->readChunk(chunkNum);
    } catch (const std::exception &e) {
        [self alertError:@"HugeFiles"
                    text:[NSString stringWithUTF8String:e.what()]];
        return;
    }
    [self maybeReportChunkerError];

    void *cur = (void *)[self sendNpp:NPPM_GETCURRENTBUFFERID w:0 l:0];
    if (![self bufferStillOpen:self.chunkBufferID]) {
        // no chunk buffer yet (or it was closed) — make a new one.
        // NPPM_MENUCOMMAND can complete asynchronously on this host, so
        // wait (bounded) for the new buffer to become current before
        // binding and writing.
        void *before = cur;
        [self sendNpp:NPPM_MENUCOMMAND w:0 l:IDM_FILE_NEW];
        [self bindFreshBufferAndShow:text before:before attempt:0];
        return;
    } else if (cur != self.chunkBufferID) {
        // divergence (improvement): activate the chunk buffer instead of
        // upstream's silent early-return on tab-title mismatch
        intptr_t pos = [self sendNpp:NPPM_GETPOSFROMBUFFERID
                                   w:(uintptr_t)self.chunkBufferID
                                   l:0];
        int view = (int)((pos >> 30) & 0x3);
        int index = (int)(pos & 0x3FFFFFFF);
        [self sendNpp:NPPM_ACTIVATEDOC w:(uintptr_t)view l:index];
        if ((void *)[self sendNpp:NPPM_GETCURRENTBUFFERID w:0 l:0] !=
            self.chunkBufferID)
            return;  // refuse to clobber a foreign buffer
    }
    [self sendSci:SCI_SETTEXT w:0 l:(intptr_t)text.c_str()];
    [self refreshPanel];
}

- (void)bindFreshBufferAndShow:(std::string)text
                        before:(void *)before
                       attempt:(int)attempt {
    void *now = (void *)[self sendNpp:NPPM_GETCURRENTBUFFERID w:0 l:0];
    if (now == before) {
        if (attempt >= 20) return;  // give up quietly after ~1s
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
            dispatch_get_main_queue(), ^{
              [self bindFreshBufferAndShow:text before:before
                                   attempt:attempt + 1];
            });
        return;
    }
    self.chunkBufferID = now;
    [self sendSci:SCI_SETTEXT w:0 l:(intptr_t)text.c_str()];
    [self refreshPanel];
}

// ── navigation (ChunkForm statics parity) ────────────────────────────────────

- (void)firstChunk {
    if ([self whineIfNoChunker] || self.busy) return;
    auto chunker = self.chunker;
    int prevSelected = chunker->chunkSelected;
    if (chunker->chunks.empty()) {
        if (!self.chunkerIsJson) {
            static_cast<hf::TextChunker *>(chunker.get())->addChunk();
        } else {
            hf::Settings *s = self.settings;
            if (![self warnTooManyChunksGate:(s->minChunk + s->maxChunk) / 2])
                return;
            chunker->addAllChunks();
            [self maybeReportChunkerError];
        }
    }
    if (prevSelected == 0) return;
    [self openChunk:0];
}

- (void)previousChunk {
    if ([self whineIfNoChunker] || self.busy) return;
    auto chunker = self.chunker;
    if (chunker->chunkSelected <= 0) return;
    [self openChunk:chunker->chunkSelected - 1];
}

- (void)nextChunk {
    if ([self whineIfNoChunker] || self.busy) return;
    auto chunker = self.chunker;
    int prevSelected = chunker->chunkSelected;
    if (prevSelected == (int)chunker->chunks.size() - 1 ||
        chunker->chunks.empty()) {
        if (chunker->finished && !chunker->chunks.empty()) return;
        if (!self.chunkerIsJson) {
            static_cast<hf::TextChunker *>(chunker.get())->addChunk();
        } else {
            hf::Settings *s = self.settings;
            if (![self warnTooManyChunksGate:(s->minChunk + s->maxChunk) / 2])
                return;
            chunker->addAllChunks();
            [self maybeReportChunkerError];
        }
    }
    [self openChunk:prevSelected + 1];
}

- (void)lastChunk {
    if ([self whineIfNoChunker] || self.busy) return;
    auto chunker = self.chunker;
    hf::Settings *s = self.settings;
    int64_t chunkSize =
        self.chunkerIsJson ? (s->minChunk + s->maxChunk) / 2 : s->maxChunk;
    if (![self warnTooManyChunksGate:chunkSize]) return;
    chunker->addAllChunks();
    [self maybeReportChunkerError];
    if (chunker->chunks.empty()) return;
    [self openChunk:(int)chunker->chunks.size() - 1];
}

// ── panel ────────────────────────────────────────────────────────────────────

- (void)toggleChunkPanel {
    if (!self.panelHandle) {
        NSView *view = hfCreatePanelView(self);
        intptr_t handle = [self sendNpp:NPPM_DMM_REGISTERPANEL
                                      w:(uintptr_t)view
                                      l:(intptr_t) "HugeFiles chunks"];
        if (!handle) return;  // host too old / no main window
        self.panelHandle = handle;
        NppPanelInfo info{PLUGIN_NAME, kPanelCmdIndex};
        [self sendNpp:NPPM_DMM_SETPANELINFO w:(uintptr_t)handle
                    l:(intptr_t)&info];
    }
    if (!self.panelVisible) {
        [self sendNpp:NPPM_DMM_SHOWPANEL w:(uintptr_t)self.panelHandle l:0];
        self.panelVisible = YES;
        [self refreshPanel];
    } else {
        [self sendNpp:NPPM_DMM_HIDEPANEL w:(uintptr_t)self.panelHandle l:0];
        self.panelVisible = NO;
    }
    if (self.panelCmdID)
        [self sendNpp:NPPM_SETMENUITEMCHECK w:(uintptr_t)self.panelCmdID
                    l:self.panelVisible ? 1 : 0];
}

- (void)refreshPanel {
    hfPanelReload();
}

// ── other commands ───────────────────────────────────────────────────────────

- (void)openSettings {
    if (self.busy) return;
    hfShowSettingsWindow(self);
}

- (void)openFindReplace {
    if ([self whineIfNoChunker] || self.busy) return;
    hfShowFindReplaceWindow(self);
}

- (void)chunksToFolder {
    if ([self whineIfNoChunker] || self.busy) return;
    hf::Settings *s = self.settings;
    int64_t chunkSize =
        self.chunkerIsJson ? (s->minChunk + s->maxChunk) / 2 : s->maxChunk;
    if (![self warnTooManyChunksGate:chunkSize]) return;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.prompt = @"Write chunks here";
    auto chunker = self.chunker;
    panel.directoryURL = [NSURL
        fileURLWithPath:[[NSString stringWithUTF8String:chunker->fname.c_str()]
                            stringByDeletingLastPathComponent]];
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;
    [self chunksToFolderAt:panel.URL.path];
}

- (int)chunksToFolderAt:(NSString *)dir {
    auto chunker = self.chunker;
    if (!chunker) return -1;
    chunker->addAllChunks();
    [self maybeReportChunkerError];
    NSString *ext = [[NSString stringWithUTF8String:chunker->fname.c_str()]
                        pathExtension];
    std::string extension =
        ext.length ? std::string(".") + ext.UTF8String : "";
    int written = 0;
    for (int ii = 0; ii < (int)chunker->chunks.size(); ii++) {
        const hf::Chunk &chunk = chunker->chunks[(size_t)ii];
        std::string text = chunker->readChunk(ii);
        std::string path = std::string(dir.UTF8String) + "/chunk_" +
                           std::to_string(chunk.start) + extension;
        int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
        bool ok = fd >= 0;
        if (ok) {
            ok = ::write(fd, text.data(), text.size()) ==
                 (ssize_t)text.size();
            ::close(fd);
        }
        if (!ok) {
            [self alertError:@"Failed to write chunk to file"
                        text:[NSString
                                 stringWithFormat:
                                     @"Failed to create a file for chunk "
                                     @"starting at position %lld. No more "
                                     @"chunks will be written to file.",
                                     (long long)chunk.start]];
            return -1;
        }
        written++;
    }
    [self alertInfo:@"New folder created!"
               text:[NSString stringWithFormat:
                                  @"Succeeded in writing chunks to files in "
                                  @"folder %@",
                                  dir]];
    [self refreshPanel];
    return written;
}

- (void)showAbout {
    hfShowAbout();
}

// ── notifications ────────────────────────────────────────────────────────────

- (void)onFileBeforeClose:(uintptr_t)bufferID {
    // pointer-compare only, never bridge (ARC trap)
    if (self.chunkBufferID && bufferID == (uintptr_t)self.chunkBufferID)
        self.chunkBufferID = nullptr;
}

- (void)onShutdown {
    if (self.panelHandle) {
        [self sendNpp:NPPM_DMM_UNREGISTERPANEL w:(uintptr_t)self.panelHandle
                    l:0];
        self.panelHandle = 0;
    }
}

@end

// ── menu command trampolines ─────────────────────────────────────────────────

static void cmdChooseFile(void) { [g_controller chooseFile]; }
static void cmdSettings(void) { [g_controller openSettings]; }
static void cmdExitFile(void) { [g_controller exitFile]; }
static void cmdFirstChunk(void) { [g_controller firstChunk]; }
static void cmdPreviousChunk(void) { [g_controller previousChunk]; }
static void cmdNextChunk(void) { [g_controller nextChunk]; }
static void cmdLastChunk(void) { [g_controller lastChunk]; }
static void cmdOpenChunkPanel(void) { [g_controller toggleChunkPanel]; }
static void cmdFindReplace(void) { [g_controller openFindReplace]; }
static void cmdChunksToFolder(void) { [g_controller chunksToFolder]; }
static void cmdAbout(void) { [g_controller showAbout]; }

// ── plugin exports ───────────────────────────────────────────────────────────

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) {
    g_nppData = data;
    g_controller = [HfController new];
    g_controller.nppData = data;
    g_controller.settings = &g_settings;
    g_controller.panelCmdIndex = kPanelCmdIndex;
    g_settings.load(iniPath());
}

NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

NPP_EXPORT FuncItem *getFuncsArray(int *count) {
    auto setItem = [](int i, const char *name, PFUNCPLUGINCMD fn,
                      ShortcutKey *key) {
        std::strncpy(g_funcItem[i]._itemName, name,
                     sizeof(g_funcItem[i]._itemName) - 1);
        g_funcItem[i]._pFunc = fn;
        g_funcItem[i]._init2Check = false;
        g_funcItem[i]._pShKey = key;
    };
    auto key = [](int slot, bool ctrl, bool alt, bool shift, bool cmd,
                  unsigned char k) {
        g_keys[slot] = ShortcutKey{ctrl, alt, shift, cmd, k};
        return &g_keys[slot];
    };
    // Divergence: upstream used Alt-only/Alt+Shift chords (dropped by this
    // host) and Alt+arrow keys (macOS window-tiling territory). Ctrl+Option
    // letter/digit chords instead; all remappable in the Shortcut Mapper.
    setItem(0, "Choose file", &cmdChooseFile,
            key(0, true, true, false, false, 'F'));
    setItem(1, "Settings", &cmdSettings, nullptr);
    setItem(2, "Exit file", &cmdExitFile, nullptr);
    setItem(3, "-", nullptr, nullptr);
    setItem(4, "First chunk", &cmdFirstChunk,
            key(1, true, true, false, false, '1'));
    setItem(5, "Previous chunk", &cmdPreviousChunk,
            key(2, true, true, false, false, '2'));
    setItem(6, "Next chunk", &cmdNextChunk,
            key(3, true, true, false, false, '3'));
    setItem(7, "Last chunk", &cmdLastChunk,
            key(4, true, true, false, false, '4'));
    setItem(8, "-", nullptr, nullptr);
    setItem(9, "Open chunk panel", &cmdOpenChunkPanel,
            key(5, true, true, false, false, 'H'));
    setItem(10, "Search for text in file", &cmdFindReplace, nullptr);
    setItem(11, "Chunks to folder", &cmdChunksToFolder, nullptr);
    setItem(12, "-", nullptr, nullptr);
    setItem(13, "About", &cmdAbout, nullptr);
    *count = NB_FUNC;
    return g_funcItem;
}

NPP_EXPORT void beNotified(SCNotification *notification) {
    if (!notification || !g_controller) return;
    unsigned int code = notification->nmhdr.code;
    if (code == NPPN_READY) {
        // host-assigned cmdID for the panel toggle (menu checkmark)
        g_controller.panelCmdID = g_funcItem[kPanelCmdIndex]._cmdID;
    } else if (code == NPPN_FILEBEFORECLOSE) {
        [g_controller onFileBeforeClose:(uintptr_t)notification->nmhdr.idFrom];
    } else if (code == NPPN_SHUTDOWN) {
        [g_controller onShutdown];
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }

NPP_EXPORT int isUnicode() { return 1; }

// ── test hooks (used by the in-app probe via dlsym; main thread only) ───────

NPP_EXPORT int hfTestOpenPath(const char *path) {
    if (!g_controller || !path) return 0;
    return [g_controller openPath:[NSString stringWithUTF8String:path]] ? 1
                                                                        : 0;
}

NPP_EXPORT int hfTestCommand(int index) {
    if (index < 0 || index >= NB_FUNC || !g_funcItem[index]._pFunc) return 0;
    g_funcItem[index]._pFunc();
    return 1;
}

NPP_EXPORT int hfTestChunksToFolder(const char *dir) {
    if (!g_controller || !dir) return -1;
    return [g_controller chunksToFolderAt:[NSString stringWithUTF8String:dir]];
}

NPP_EXPORT int hfTestChunkInfo(int index, long long *start, long long *end) {
    if (!g_controller) return 0;
    auto chunker = g_controller.chunker;
    if (!chunker || index < 0 || index >= (int)chunker->chunks.size())
        return 0;
    if (start) *start = chunker->chunks[(size_t)index].start;
    if (end) *end = chunker->chunks[(size_t)index].end;
    return 1;
}

NPP_EXPORT int hfTestReloadSettings(void) {
    if (!g_controller) return 0;
    g_settings.load(iniPath());
    return 1;
}

NPP_EXPORT int hfTestState(char *out, int cap) {
    if (!g_controller || !out || cap <= 0) return 0;
    auto chunker = g_controller.chunker;
    std::string s = "fname=";
    s += chunker ? chunker->fname : "";
    s += ";chunks=" +
         std::to_string(chunker ? (long long)chunker->chunks.size() : -1);
    s += ";sel=" + std::to_string(chunker ? chunker->chunkSelected : -2);
    s += ";finished=" + std::to_string(chunker && chunker->finished ? 1 : 0);
    s += ";json=" + std::to_string(g_controller.chunkerIsJson ? 1 : 0);
    s += ";panelVisible=" +
         std::to_string(g_controller.panelVisible ? 1 : 0);
    s += ";busy=" + std::to_string(g_controller.busy ? 1 : 0);
    std::snprintf(out, (size_t)cap, "%s", s.c_str());
    return 1;
}

}  // extern "C"
