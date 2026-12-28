// HugeFiles.macos — UI layer shared declarations.
#pragma once

#import <Cocoa/Cocoa.h>

#include <memory>
#include <string>

#include "HfChunker.h"
#include "HfSettings.h"
#include "NppPluginInterfaceMac.h"

// Central plugin controller (one instance). All host sends on main thread.
@interface HfController : NSObject
@property(nonatomic) NppData nppData;
@property(nonatomic) std::shared_ptr<hf::BaseChunker> chunker;
@property(nonatomic) BOOL chunkerIsJson;
@property(nonatomic) void *chunkBufferID;  // pointer-compare ONLY
@property(nonatomic) hf::Settings *settings;  // owned by PluginEntry
@property(nonatomic) intptr_t panelHandle;
@property(nonatomic) BOOL panelVisible;
@property(nonatomic) BOOL busy;  // background search/replace running
@property(nonatomic) int panelCmdIndex;
@property(nonatomic) int panelCmdID;  // host-assigned, for SETMENUITEMCHECK

+ (HfController *)shared;

// host helpers
- (intptr_t)sendNpp:(uint32_t)msg w:(uintptr_t)w l:(intptr_t)l;
- (intptr_t)sendSci:(uint32_t)msg w:(uintptr_t)w l:(intptr_t)l;
- (void)alertInfo:(NSString *)title text:(NSString *)text;
- (void)alertError:(NSString *)title text:(NSString *)text;
// Yes/No warning; quietMode auto-answers YES (returns YES)
- (BOOL)confirm:(NSString *)title text:(NSString *)text;

// core actions (menu commands call these)
- (void)chooseFile;
- (BOOL)openPath:(NSString *)path;  // create/retarget chunker
- (void)exitFile;
- (void)openSettings;
- (void)firstChunk;
- (void)previousChunk;
- (void)nextChunk;
- (void)lastChunk;
- (void)toggleChunkPanel;  // pure show/toggle (restore-safe)
- (void)openFindReplace;
- (void)chunksToFolder;
- (int)chunksToFolderAt:(NSString *)dir;  // returns files written, -1 error
- (void)showAbout;

// chunk viewing
- (void)openChunk:(int)chunkNum;
- (void)refreshPanel;

// notifications
- (void)onFileBeforeClose:(uintptr_t)bufferID;
- (void)onShutdown;

// too-many-chunks gate (upstream WarnTooManyChunks): YES = proceed
- (BOOL)warnTooManyChunksGate:(int64_t)chunkSize;
@end

// Panel (HfPanel.mm)
NSView *hfCreatePanelView(HfController *c);
void hfPanelReload(void);

// Dialogs (HfDialogs.mm)
void hfShowSettingsWindow(HfController *c);
void hfShowFindReplaceWindow(HfController *c);
void hfCloseFindReplaceWindow(void);
void hfShowAbout(void);
