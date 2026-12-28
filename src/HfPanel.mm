// HugeFiles.macos — dockable chunk panel (upstream ChunkForm).
// NSOutlineView: root = file name, children = chunks ("start: preview...").
// Clicking a chunk row opens it in the chunk buffer. The viewing chunk is
// marked with "▶". Buttons mirror the upstream form: Choose file and
// first/previous/next/last navigation.

#import "HfUi.h"

#include <string>
#include <vector>

@interface HfPanelDataSource
    : NSObject <NSOutlineViewDataSource, NSOutlineViewDelegate>
@property(nonatomic, weak) HfController *controller;
@property(nonatomic, strong) NSString *rootTitle;
@property(nonatomic, strong) NSMutableArray<NSString *> *rows;
@property(nonatomic) NSInteger selectedChunk;
@end

static HfPanelDataSource *g_ds = nil;
static NSOutlineView *g_outline = nil;
static NSString *const kRootItem = @"root";

@implementation HfPanelDataSource

- (id)outlineView:(NSOutlineView *)ov child:(NSInteger)idx ofItem:(id)item {
    if (item == nil) return kRootItem;
    return @(idx);
}

- (NSInteger)outlineView:(NSOutlineView *)ov numberOfChildrenOfItem:(id)item {
    if (item == nil) return self.rootTitle.length > 0 ? 1 : 0;
    if (item == kRootItem) return (NSInteger)self.rows.count;
    return 0;
}

- (BOOL)outlineView:(NSOutlineView *)ov isItemExpandable:(id)item {
    return item == kRootItem;
}

- (NSView *)outlineView:(NSOutlineView *)ov
     viewForTableColumn:(NSTableColumn *)col
                   item:(id)item {
    NSTextField *tf = [ov makeViewWithIdentifier:@"hf.cell" owner:nil];
    if (!tf) {
        tf = [NSTextField labelWithString:@""];
        tf.identifier = @"hf.cell";
        tf.lineBreakMode = NSLineBreakByTruncatingTail;
        tf.font = [NSFont monospacedDigitSystemFontOfSize:[NSFont smallSystemFontSize]
                                                   weight:NSFontWeightRegular];
    }
    if (item == kRootItem) {
        tf.stringValue = self.rootTitle ?: @"";
        tf.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]
                                    weight:NSFontWeightSemibold];
    } else {
        NSInteger idx = [item integerValue];
        NSString *text = idx < (NSInteger)self.rows.count
                             ? self.rows[(NSUInteger)idx]
                             : @"";
        tf.stringValue = idx == self.selectedChunk
                             ? [@"▶ " stringByAppendingString:text]
                             : [@"  " stringByAppendingString:text];
    }
    return tf;
}

- (void)rowClicked:(id)sender {
    NSInteger row = g_outline.clickedRow;
    if (row < 0) return;
    id item = [g_outline itemAtRow:row];
    if (item == kRootItem || ![item isKindOfClass:[NSNumber class]]) return;
    [self.controller openChunk:(int)[item integerValue]];
}

@end

void hfPanelReload(void) {
    HfController *c = [HfController shared];
    if (!g_ds || !g_outline) return;
    auto chunker = c.chunker;
    if (!chunker) {
        g_ds.rootTitle = @"No file chosen — Plugins ▸ HugeFiles ▸ Choose file";
        [g_ds.rows removeAllObjects];
        g_ds.selectedChunk = -1;
    } else {
        g_ds.rootTitle =
            [NSString stringWithUTF8String:chunker->fname.c_str()];
        [g_ds.rows removeAllObjects];
        bool preview = c.settings->previewLength > 0;
        for (const hf::Chunk &chunk : chunker->chunks) {
            NSString *row;
            if (preview && !chunk.preview.empty()) {
                NSString *pv =
                    [[NSString alloc] initWithBytes:chunk.preview.data()
                                             length:chunk.preview.size()
                                           encoding:NSUTF8StringEncoding]
                        ?: @"";
                row = [NSString
                    stringWithFormat:@"%lld: %@...", (long long)chunk.start, pv];
            } else {
                row = [NSString stringWithFormat:@"%lld", (long long)chunk.start];
            }
            [g_ds.rows addObject:row];
        }
        g_ds.selectedChunk = chunker->chunkSelected;
    }
    [g_outline reloadData];
    [g_outline expandItem:kRootItem];
    if (g_ds.selectedChunk >= 0) {
        NSInteger row = [g_outline rowForItem:@(g_ds.selectedChunk)];
        if (row >= 0) [g_outline scrollRowToVisible:row];
    }
}

static NSButton *hfButton(NSString *title, NSString *ident, id target,
                          SEL action) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:action];
    b.identifier = ident;
    b.bezelStyle = NSBezelStyleRounded;
    b.controlSize = NSControlSizeSmall;
    b.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    return b;
}

@interface HfPanelActions : NSObject
@property(nonatomic, weak) HfController *controller;
@end
@implementation HfPanelActions
- (void)doChoose:(id)s { [self.controller chooseFile]; }
- (void)doFirst:(id)s { [self.controller firstChunk]; }
- (void)doPrev:(id)s { [self.controller previousChunk]; }
- (void)doNext:(id)s { [self.controller nextChunk]; }
- (void)doLast:(id)s { [self.controller lastChunk]; }
@end

static HfPanelActions *g_actions = nil;

NSView *hfCreatePanelView(HfController *c) {
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 280, 400)];
    root.identifier = @"hf.panel";

    g_actions = [HfPanelActions new];
    g_actions.controller = c;

    NSButton *chooseBtn =
        hfButton(@"Choose file…", @"hf.choose", g_actions, @selector(doChoose:));
    NSButton *firstBtn =
        hfButton(@"⏮", @"hf.first", g_actions, @selector(doFirst:));
    NSButton *prevBtn =
        hfButton(@"◀", @"hf.prev", g_actions, @selector(doPrev:));
    NSButton *nextBtn =
        hfButton(@"▶", @"hf.next", g_actions, @selector(doNext:));
    NSButton *lastBtn =
        hfButton(@"⏭", @"hf.last", g_actions, @selector(doLast:));
    firstBtn.toolTip = @"First chunk";
    prevBtn.toolTip = @"Previous chunk";
    nextBtn.toolTip = @"Next chunk";
    lastBtn.toolTip = @"Last chunk";

    NSStackView *bar = [NSStackView
        stackViewWithViews:@[ chooseBtn, firstBtn, prevBtn, nextBtn, lastBtn ]];
    bar.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    bar.spacing = 4;
    bar.translatesAutoresizingMaskIntoConstraints = NO;

    g_ds = [HfPanelDataSource new];
    g_ds.controller = c;
    g_ds.rows = [NSMutableArray array];
    g_ds.selectedChunk = -1;

    g_outline = [[NSOutlineView alloc] initWithFrame:NSZeroRect];
    g_outline.identifier = @"hf.tree";
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"chunk"];
    col.title = @"Chunks";
    col.resizingMask = NSTableColumnAutoresizingMask;
    [g_outline addTableColumn:col];
    g_outline.outlineTableColumn = col;
    g_outline.headerView = nil;
    g_outline.rowSizeStyle = NSTableViewRowSizeStyleSmall;
    g_outline.dataSource = g_ds;
    g_outline.delegate = g_ds;
    g_outline.target = g_ds;
    g_outline.action = @selector(rowClicked:);
    g_outline.autoresizesOutlineColumn = YES;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.documentView = g_outline;
    scroll.hasVerticalScroller = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;

    [root addSubview:bar];
    [root addSubview:scroll];
    [NSLayoutConstraint activateConstraints:@[
        [bar.topAnchor constraintEqualToAnchor:root.topAnchor constant:6],
        [bar.leadingAnchor constraintEqualToAnchor:root.leadingAnchor
                                          constant:8],
        [bar.trailingAnchor constraintLessThanOrEqualToAnchor:root.trailingAnchor
                                                     constant:-8],
        [scroll.topAnchor constraintEqualToAnchor:bar.bottomAnchor constant:6],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor],
    ]];

    hfPanelReload();
    return root;
}
