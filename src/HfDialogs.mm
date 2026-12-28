// HugeFiles.macos — Settings window, Find/Replace window, About.
// Non-modal NSWindows (upstream used a modal PropertyGrid dialog and a
// modeless WinForms form; non-modal keeps automated runs modal-free).

#import "HfUi.h"

#include "HfFindReplace.h"
#include "Scintilla.h"

#include <atomic>
#include <vector>

// ── Settings window ──────────────────────────────────────────────────────────

@interface HfSettingsWC : NSObject
@property(nonatomic, weak) HfController *controller;
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTextField *delimField;
@property(nonatomic, strong) NSTextField *minField;
@property(nonatomic, strong) NSTextField *maxField;
@property(nonatomic, strong) NSTextField *previewField;
@property(nonatomic, strong) NSButton *autoInferBox;
@property(nonatomic, strong) NSButton *jsonAsJsonBox;
@property(nonatomic, strong) NSButton *nonJsonAsJsonBox;
@property(nonatomic, strong) NSButton *quietBox;
@end

static HfSettingsWC *g_settingsWC = nil;

static NSTextField *hfLabel(NSString *text) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    return l;
}

static NSTextField *hfField(NSString *ident, NSString *value) {
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSZeroRect];
    f.identifier = ident;
    f.stringValue = value ?: @"";
    [f.widthAnchor constraintGreaterThanOrEqualToConstant:140].active = YES;
    return f;
}

static NSButton *hfCheck(NSString *title, NSString *ident, bool on) {
    NSButton *b = [NSButton checkboxWithTitle:title target:nil action:nil];
    b.identifier = ident;
    b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    b.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    return b;
}

@implementation HfSettingsWC

- (void)build {
    hf::Settings *s = self.controller.settings;
    self.delimField = hfField(@"hf.set.delim",
                              [NSString stringWithUTF8String:s->delimiter.c_str()]);
    self.minField = hfField(@"hf.set.min",
                            [NSString stringWithFormat:@"%lld", (long long)s->minChunk]);
    self.maxField = hfField(@"hf.set.max",
                            [NSString stringWithFormat:@"%lld", (long long)s->maxChunk]);
    self.previewField =
        hfField(@"hf.set.preview",
                [NSString stringWithFormat:@"%d", s->previewLength]);
    self.autoInferBox =
        hfCheck(@"Auto-infer best delimiter and tolerance", @"hf.set.autoinfer",
                s->autoInferBestDelimiterAndTolerance);
    self.jsonAsJsonBox = hfCheck(@"Parse .json files as JSON",
                                 @"hf.set.jsonasjson", s->parseJsonAsJson);
    self.nonJsonAsJsonBox =
        hfCheck(@"Parse non-.json files as JSON too", @"hf.set.nonjson",
                s->parseNonJsonAsJson);
    self.quietBox = hfCheck(@"Quiet mode (suppress informational alerts)",
                            @"hf.set.quiet", s->quietMode);

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[ hfLabel(@"Delimiter (\\r \\n \\t allowed):"), self.delimField ],
        @[ hfLabel(@"Minimum chunk size (bytes):"), self.minField ],
        @[ hfLabel(@"Maximum chunk size (bytes):"), self.maxField ],
        @[ hfLabel(@"Preview length (chars, 0 = off):"), self.previewField ],
    ]];
    grid.rowSpacing = 6;
    grid.columnSpacing = 8;

    NSButton *ok = [NSButton buttonWithTitle:@"OK"
                                      target:self
                                      action:@selector(okPressed:)];
    ok.identifier = @"hf.set.ok";
    ok.keyEquivalent = @"\r";
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel"
                                          target:self
                                          action:@selector(cancelPressed:)];
    cancel.identifier = @"hf.set.cancel";
    NSStackView *buttons = [NSStackView stackViewWithViews:@[ cancel, ok ]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        grid, self.autoInferBox, self.jsonAsJsonBox, self.nonJsonAsJsonBox,
        self.quietBox, buttons
    ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    stack.edgeInsets = NSEdgeInsetsMake(14, 14, 14, 14);
    [stack setCustomSpacing:14 afterView:self.quietBox];

    NSWindow *w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 420, 300)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.title = @"HugeFiles Settings";
    w.identifier = @"hf.settings.window";
    w.releasedWhenClosed = NO;
    w.contentView = stack;
    [w setContentSize:stack.fittingSize];
    [w center];
    self.window = w;
}

- (void)okPressed:(id)sender {
    HfController *c = self.controller;
    hf::Settings *s = c.settings;
    int64_t minC = atoll(self.minField.stringValue.UTF8String);
    int64_t maxC = atoll(self.maxField.stringValue.UTF8String);
    if (minC < 1) minC = 1;
    if (maxC < 1) maxC = 1;
    if (minC > maxC) {
        [c alertError:@"Settings validation error"
                 text:@"minChunk can't be greater than maxChunk. Setting "
                      @"minChunk equal to maxChunk."];
        minC = maxC;
    }
    s->delimiter = self.delimField.stringValue.UTF8String;
    s->minChunk = minC;
    s->maxChunk = maxC;
    s->previewLength = (int)atoi(self.previewField.stringValue.UTF8String);
    s->autoInferBestDelimiterAndTolerance =
        self.autoInferBox.state == NSControlStateValueOn;
    s->parseJsonAsJson = self.jsonAsJsonBox.state == NSControlStateValueOn;
    s->parseNonJsonAsJson =
        self.nonJsonAsJsonBox.state == NSControlStateValueOn;
    s->quietMode = self.quietBox.state == NSControlStateValueOn;
    s->save();

    // upstream parity: apply to the live chunker
    auto chunker = c.chunker;
    if (chunker) {
        if (c.chunkerIsJson) {
            // "json chunkers don't handle resetting well" — recreate
            std::string fname = chunker->fname;
            auto fresh = std::make_shared<hf::JsonChunker>(s->minChunk,
                                                           s->maxChunk);
            fresh->previewLength = s->previewLength;
            std::string err;
            if (fresh->openFile(fname, err)) c.chunker = fresh;
        } else {
            chunker->reset(s->delimiter, s->minChunk, s->maxChunk);
            auto *tc = static_cast<hf::TextChunker *>(chunker.get());
            tc->autoInferBestDelimiterAndTolerance =
                s->autoInferBestDelimiterAndTolerance;
            tc->previewLength = s->previewLength;
            c.chunkBufferID = nullptr;  // upstream: buffName = ""
        }
        [c refreshPanel];
    }
    [self.window close];
}

- (void)cancelPressed:(id)sender {
    [self.window close];
}

@end

void hfShowSettingsWindow(HfController *c) {
    g_settingsWC = [HfSettingsWC new];  // rebuild each open (fresh values)
    g_settingsWC.controller = c;
    [g_settingsWC build];
    [g_settingsWC.window makeKeyAndOrderFront:nil];
}

// ── Find/Replace window ──────────────────────────────────────────────────────

@interface HfFindReplaceWC
    : NSObject <NSOutlineViewDataSource, NSOutlineViewDelegate>
@property(nonatomic, weak) HfController *controller;
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTextField *patternField;
@property(nonatomic, strong) NSTextField *replacementField;
@property(nonatomic, strong) NSButton *regexBox;
@property(nonatomic, strong) NSButton *ignoreCaseBox;
@property(nonatomic, strong) NSButton *overwriteBox;
@property(nonatomic, strong) NSTextField *targetField;
@property(nonatomic, strong) NSButton *searchButton;
@property(nonatomic, strong) NSButton *replaceButton;
@property(nonatomic, strong) NSOutlineView *results;
@property(nonatomic, strong) NSTextField *countLabel;
@property(nonatomic) std::vector<hf::ChunkMatches> matches;
@end

static HfFindReplaceWC *g_frWC = nil;

@implementation HfFindReplaceWC

- (void)build {
    auto chunker = self.controller.chunker;
    self.patternField = hfField(@"hf.fr.pattern", @"");
    self.replacementField = hfField(@"hf.fr.replacement", @"");
    self.regexBox = hfCheck(@"Regular expression", @"hf.fr.regex", false);
    self.ignoreCaseBox = hfCheck(@"Ignore case", @"hf.fr.ignorecase", false);
    self.overwriteBox =
        hfCheck(@"Overwrite original file", @"hf.fr.overwrite", false);
    self.targetField = hfField(@"hf.fr.target", @"");
    self.searchButton = [NSButton buttonWithTitle:@"Search"
                                           target:self
                                           action:@selector(searchPressed:)];
    self.searchButton.identifier = @"hf.fr.search";
    self.searchButton.keyEquivalent = @"\r";
    self.replaceButton =
        [NSButton buttonWithTitle:@"Replace to file"
                           target:self
                           action:@selector(replacePressed:)];
    self.replaceButton.identifier = @"hf.fr.replace";
    self.countLabel = hfLabel(@"");
    self.countLabel.identifier = @"hf.fr.count";

    self.results = [[NSOutlineView alloc] initWithFrame:NSZeroRect];
    self.results.identifier = @"hf.fr.results";
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"r"];
    col.resizingMask = NSTableColumnAutoresizingMask;
    [self.results addTableColumn:col];
    self.results.outlineTableColumn = col;
    self.results.headerView = nil;
    self.results.rowSizeStyle = NSTableViewRowSizeStyleSmall;
    self.results.dataSource = self;
    self.results.delegate = self;
    self.results.target = self;
    self.results.action = @selector(resultClicked:);

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.documentView = self.results;
    scroll.hasVerticalScroller = YES;
    [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:160].active =
        YES;

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[ hfLabel(@"Find what:"), self.patternField ],
        @[ hfLabel(@"Replace with:"), self.replacementField ],
        @[ hfLabel(@"Replace to file:"), self.targetField ],
    ]];
    grid.rowSpacing = 6;
    grid.columnSpacing = 8;
    [self.patternField.widthAnchor constraintGreaterThanOrEqualToConstant:300]
        .active = YES;

    NSStackView *checks = [NSStackView stackViewWithViews:@[
        self.regexBox, self.ignoreCaseBox, self.overwriteBox
    ]];
    checks.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    NSStackView *buttons = [NSStackView
        stackViewWithViews:@[ self.searchButton, self.replaceButton ]];
    buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;

    NSStackView *stack = [NSStackView stackViewWithViews:@[
        grid, checks, buttons, scroll, self.countLabel
    ]];
    stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = NSLayoutAttributeLeading;
    stack.spacing = 8;
    stack.edgeInsets = NSEdgeInsetsMake(14, 14, 14, 14);
    [scroll.widthAnchor
        constraintEqualToAnchor:stack.widthAnchor
                       constant:-28]
        .active = YES;

    NSWindow *w = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 480, 420)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                            NSWindowStyleMaskResizable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    w.title = chunker
                  ? [NSString stringWithFormat:@"Find text in %s",
                                               chunker->fname.c_str()]
                  : @"Find text";
    w.identifier = @"hf.fr.window";
    w.releasedWhenClosed = NO;
    w.contentView = stack;
    [w setContentSize:stack.fittingSize];
    [w center];
    self.window = w;
}

// data source: top level = chunk groups, children = matches
- (id)outlineView:(NSOutlineView *)ov child:(NSInteger)idx ofItem:(id)item {
    if (item == nil) return @(idx << 16);  // group token
    NSInteger group = [item integerValue] >> 16;
    return @((group << 16) | (idx + 1));
}
- (NSInteger)outlineView:(NSOutlineView *)ov numberOfChildrenOfItem:(id)item {
    if (item == nil) return (NSInteger)self.matches.size();
    NSInteger v = [item integerValue];
    if ((v & 0xFFFF) != 0) return 0;  // match row
    NSInteger group = v >> 16;
    return (NSInteger)self.matches[(size_t)group].shown.size();
}
- (BOOL)outlineView:(NSOutlineView *)ov isItemExpandable:(id)item {
    return ([item integerValue] & 0xFFFF) == 0;
}
- (NSView *)outlineView:(NSOutlineView *)ov
     viewForTableColumn:(NSTableColumn *)c
                   item:(id)item {
    NSTextField *tf = [ov makeViewWithIdentifier:@"hf.fr.cell" owner:nil];
    if (!tf) {
        tf = [NSTextField labelWithString:@""];
        tf.identifier = @"hf.fr.cell";
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.font = [NSFont monospacedDigitSystemFontOfSize:[NSFont smallSystemFontSize]
                                                   weight:NSFontWeightRegular];
    }
    NSInteger v = [item integerValue];
    NSInteger group = v >> 16;
    if (group >= (NSInteger)self.matches.size()) return tf;
    const hf::ChunkMatches cm = self.matches[(size_t)group];
    if ((v & 0xFFFF) == 0) {
        if ((int64_t)cm.shown.size() == cm.totalMatches)
            tf.stringValue = [NSString
                stringWithFormat:@"%lld: %zu results", (long long)cm.chunkStart,
                                 cm.shown.size()];
        else
            tf.stringValue = [NSString
                stringWithFormat:@"%lld: showing %zu of %lld results",
                                 (long long)cm.chunkStart, cm.shown.size(),
                                 (long long)cm.totalMatches];
    } else {
        size_t mi = (size_t)((v & 0xFFFF) - 1);
        if (mi < cm.shown.size()) {
            NSString *txt =
                [[NSString alloc]
                    initWithBytes:cm.shown[mi].second.data()
                           length:cm.shown[mi].second.size()
                         encoding:NSUTF8StringEncoding]
                    ?: @"(non-UTF-8 match)";
            tf.stringValue = [NSString
                stringWithFormat:@"%lld: %@", (long long)cm.shown[mi].first,
                                 txt];
        }
    }
    return tf;
}

- (void)resultClicked:(id)sender {
    NSInteger row = self.results.clickedRow;
    if (row < 0) return;
    NSInteger v = [[self.results itemAtRow:row] integerValue];
    NSInteger group = v >> 16;
    if (group >= (NSInteger)self.matches.size()) return;
    const hf::ChunkMatches cm = self.matches[(size_t)group];
    int64_t offset = 0;
    if ((v & 0xFFFF) != 0) {
        size_t mi = (size_t)((v & 0xFFFF) - 1);
        if (mi < cm.shown.size()) offset = cm.shown[mi].first;
    }
    HfController *c = self.controller;
    auto chunker = c.chunker;
    if (!chunker) return;
    if (chunker->chunkSelected != cm.chunkIndex) [c openChunk:cm.chunkIndex];
    [c sendSci:SCI_GOTOPOS w:(uintptr_t)offset l:0];
}

- (void)searchPressed:(id)sender {
    HfController *c = self.controller;
    auto chunker = c.chunker;
    if (!chunker || c.busy) return;
    hf::Settings *s = c.settings;
    int64_t chunkSize = self.controller.chunkerIsJson
                            ? (s->minChunk + s->maxChunk) / 2
                            : s->maxChunk;
    if (![c warnTooManyChunksGate:chunkSize]) return;
    std::string pattern = self.patternField.stringValue.UTF8String;
    bool isRegex = self.regexBox.state == NSControlStateValueOn;
    bool icase = self.ignoreCaseBox.state == NSControlStateValueOn;
    c.busy = YES;
    self.searchButton.enabled = NO;
    self.replaceButton.enabled = NO;
    self.countLabel.stringValue = @"Searching…";
    dispatch_async(
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
          chunker->addAllChunks();
          hf::SearchResult sr =
              hf::searchChunks(*chunker, pattern, isRegex, icase, nullptr);
          dispatch_async(dispatch_get_main_queue(), ^{
            HfController *cc = self.controller;
            cc.busy = NO;
            self.searchButton.enabled = YES;
            self.replaceButton.enabled = YES;
            [cc refreshPanel];
            if (!sr.ok) {
                self.countLabel.stringValue = @"Search failed";
                [cc alertError:@"Error during find/replace in chunk"
                          text:[NSString stringWithUTF8String:sr.error.c_str()]];
                return;
            }
            self.matches = sr.perChunk;
            [self.results reloadData];
            for (size_t g = 0; g < self.matches.size(); g++)
                [self.results expandItem:@((NSInteger)g << 16)];
            self.countLabel.stringValue =
                sr.shownMatchCount < sr.totalMatchCount
                    ? [NSString stringWithFormat:@"Showing %lld of %lld results",
                                                 (long long)sr.shownMatchCount,
                                                 (long long)sr.totalMatchCount]
                    : [NSString stringWithFormat:@"Found %lld results",
                                                 (long long)sr.totalMatchCount];
          });
        });
}

- (void)replacePressed:(id)sender {
    HfController *c = self.controller;
    auto chunker = c.chunker;
    if (!chunker || c.busy) return;
    hf::Settings *s = c.settings;
    int64_t chunkSize = self.controller.chunkerIsJson
                            ? (s->minChunk + s->maxChunk) / 2
                            : s->maxChunk;
    if (![c warnTooManyChunksGate:chunkSize]) return;
    std::string pattern = self.patternField.stringValue.UTF8String;
    std::string replacement = self.replacementField.stringValue.UTF8String;
    std::string target = self.targetField.stringValue.UTF8String;
    bool isRegex = self.regexBox.state == NSControlStateValueOn;
    bool icase = self.ignoreCaseBox.state == NSControlStateValueOn;
    bool overwrite = self.overwriteBox.state == NSControlStateValueOn;
    bool isJson = c.chunkerIsJson;
    if (!overwrite && target.empty()) {
        [c alertError:@"Invalid filename to replace to"
                 text:@"Either the original file must be overwritten or you "
                      @"must enter a valid file name to write to"];
        return;
    }
    c.busy = YES;
    self.searchButton.enabled = NO;
    self.replaceButton.enabled = NO;
    dispatch_async(
        dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
          chunker->addAllChunks();
          hf::ReplaceResult rr = hf::replaceChunksToFile(
              *chunker, pattern, isRegex, icase, replacement, overwrite,
              target, isJson, nullptr);
          dispatch_async(dispatch_get_main_queue(), ^{
            HfController *cc = self.controller;
            cc.busy = NO;
            self.searchButton.enabled = YES;
            self.replaceButton.enabled = YES;
            [cc refreshPanel];
            if (!rr.ok) {
                [cc alertError:@"Find/replace failed"
                          text:[NSString stringWithUTF8String:rr.error.c_str()]];
                return;
            }
            [cc alertInfo:@"Find/replace successful!"
                     text:[NSString
                              stringWithFormat:
                                  @"Succeeded in performing find/replace and "
                                  @"writing results to %s",
                                  rr.writtenPath.c_str()]];
          });
        });
}

@end

void hfShowFindReplaceWindow(HfController *c) {
    // upstream recreates the form each time (fresh fname title)
    if (g_frWC) [g_frWC.window close];
    g_frWC = [HfFindReplaceWC new];
    g_frWC.controller = c;
    [g_frWC build];
    [g_frWC.window makeKeyAndOrderFront:nil];
    [g_frWC.window makeFirstResponder:g_frWC.patternField];
}

void hfCloseFindReplaceWindow(void) {
    if (g_frWC) [g_frWC.window close];
    g_frWC = nil;
}

// ── About ────────────────────────────────────────────────────────────────────

void hfShowAbout(void) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"HugeFiles for Nextpad++ 1.0.0";
    alert.informativeText =
        @"Read, search and edit very large files, one chunk at a time.\n\n"
        @"Original Windows plugin by Mark Johnston Olson (molsonkiko), "
        @"Apache-2.0.\nmacOS port by Andrew Letov.\n\n"
        @"https://github.com/molsonkiko/HugeFiles";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}
