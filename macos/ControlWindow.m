// Included by ClaudeControl.m so the app and isolated tests share one controller.
@interface CCContentView : NSView
@end
@implementation CCContentView
- (BOOL)isFlipped { return YES; }
- (void)drawRect:(NSRect)rect {
    [NSColor.windowBackgroundColor setFill];
    NSRectFill(NSIntersectionRect(self.bounds, rect));
}
@end

static NSTextField *CCLabel(NSView *view, NSRect frame, NSString *text, CGFloat size, NSFontWeight weight) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.frame = frame;
    label.font = [NSFont systemFontOfSize:size weight:weight];
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    [view addSubview:label];
    return label;
}

static NSImageView *CCIcon(NSView *view, NSRect frame, NSString *name) {
    NSImageView *icon = [[NSImageView alloc] initWithFrame:frame];
    icon.image = [NSImage imageWithSystemSymbolName:name accessibilityDescription:nil];
    icon.imageScaling = NSImageScaleProportionallyUpOrDown;
    icon.contentTintColor = NSColor.secondaryLabelColor;
    [view addSubview:icon];
    return icon;
}

static const CGFloat CCWidth = 508, CCHeight = 428, CCExtraHeight = 166;
@interface CCDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property BOOL close;
@property BOOL busy;
@property BOOL expanded;
@property(strong) NSMutableDictionary<NSNumber *, CCProcess *> *targets;
@property(strong) NSWindow *window;
@property(strong) NSTextField *headline, *subtitle, *notice;
@property(strong) NSImageView *statusIcon;
@property(strong) NSProgressIndicator *spinner;
@property(strong) NSArray<NSTextField *> *values;
@property(strong) NSButton *recheck, *closeButton, *disclosure;
@property(strong) NSScrollView *scroll;
@property(strong) NSTextView *details;
@property(strong) NSView *footer;
@end

@implementation CCDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.targets = [NSMutableDictionary dictionary];
    [self buildWindow];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self run:self.close];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return YES; }
- (BOOL)windowShouldClose:(NSWindow *)sender { return !self.busy; }

- (void)buildWindow {
    NSRect bounds = NSMakeRect(0, 0, CCWidth, CCHeight);
    self.window = [[NSWindow alloc] initWithContentRect:bounds
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
        backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Claude 一键工具";
    self.window.releasedWhenClosed = NO;
    self.window.delegate = self;
    CCContentView *view = [[CCContentView alloc] initWithFrame:bounds];
    self.window.contentView = view;

    self.statusIcon = CCIcon(view, NSMakeRect(24, 21, 36, 36), @"checkmark.circle.fill");
    self.spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(26, 23, 32, 32)];
    self.spinner.style = NSProgressIndicatorStyleSpinning;
    self.spinner.displayedWhenStopped = NO;
    [view addSubview:self.spinner];
    self.headline = CCLabel(view, NSMakeRect(74, 15, 410, 27), @"", 19, NSFontWeightSemibold);
    self.subtitle = CCLabel(view, NSMakeRect(74, 44, 410, 20), @"", 12, NSFontWeightRegular);
    self.subtitle.textColor = NSColor.secondaryLabelColor;

    NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(24, 81, 460, 177)];
    box.boxType = NSBoxCustom;
    box.titlePosition = NSNoTitle;
    box.cornerRadius = 10;
    box.borderColor = NSColor.separatorColor;
    box.fillColor = NSColor.controlBackgroundColor;
    box.borderWidth = 1;
    [view addSubview:box];
    NSArray *names = @[@"Claude Desktop", @"Claude Code", @"Claude Duet", @"关联子进程"];
    NSArray *symbols = @[@"macwindow", @"terminal", @"rectangle.on.rectangle", @"point.3.connected.trianglepath.dotted"];
    NSMutableArray *values = [NSMutableArray array];
    for (NSUInteger i = 0; i < names.count; i++) {
        CGFloat y = 81 + 44 * i;
        CCIcon(view, NSMakeRect(41, y+13, 19, 18), symbols[i]);
        CCLabel(view, NSMakeRect(72, y+12, 203, 22), names[i], 14, NSFontWeightMedium);
        NSTextField *value = CCLabel(view, NSMakeRect(280, y+13, 184, 20), @"", 13, NSFontWeightMedium);
        value.alignment = NSTextAlignmentRight;
        [values addObject:value];
        if (i == 0) continue;
        NSBox *line = [[NSBox alloc] initWithFrame:NSMakeRect(72, y, 394, 1)];
        line.boxType = NSBoxSeparator;
        [view addSubview:line];
    }
    self.values = values;
    self.notice = CCLabel(view, NSMakeRect(25, 271, 458, 41), @"", 12, NSFontWeightRegular);
    self.notice.textColor = NSColor.secondaryLabelColor;
    self.notice.lineBreakMode = NSLineBreakByWordWrapping;
    self.notice.maximumNumberOfLines = 2;
    self.disclosure = [NSButton buttonWithTitle:@"查看进程详情" target:self action:@selector(toggleDetails:)];
    self.disclosure.bezelStyle = NSBezelStyleDisclosure;
    [self.disclosure setButtonType:NSButtonTypePushOnPushOff];
    self.disclosure.frame = NSMakeRect(23, 314, 16, 20);
    self.disclosure.title = @"";
    [self.disclosure setAccessibilityLabel:@"展开或收起进程详情"];
    [view addSubview:self.disclosure];
    NSButton *link = [NSButton buttonWithTitle:@"进程详情与提示" target:self action:@selector(toggleDetails:)];
    link.bordered = NO;
    link.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    link.frame = NSMakeRect(43, 312, 112, 24);
    link.alignment = NSTextAlignmentLeft;
    [view addSubview:link];

    self.scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(24, 345, 460, 154)];
    self.scroll.hasVerticalScroller = YES;
    self.scroll.borderType = NSBezelBorder;
    self.scroll.hidden = YES;
    self.details = [[NSTextView alloc] initWithFrame:self.scroll.bounds];
    self.details.editable = NO;
    self.details.font = [NSFont systemFontOfSize:12];
    self.details.textContainerInset = NSMakeSize(8, 8);
    self.details.autoresizingMask = NSViewWidthSizable;
    self.details.textContainer.widthTracksTextView = YES;
    self.scroll.documentView = self.details;
    [view addSubview:self.scroll];

    self.footer = [[CCContentView alloc] initWithFrame:NSMakeRect(0, 350, CCWidth, 78)];
    [view addSubview:self.footer];
    NSBox *divider = [[NSBox alloc] initWithFrame:NSMakeRect(0, 0, CCWidth, 1)];
    divider.boxType = NSBoxSeparator;
    [self.footer addSubview:divider];
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *foot = version ? [@"本地离线检查   ·   v" stringByAppendingString:version] : @"本地离线检查";
    CCLabel(self.footer, NSMakeRect(25, 29, 196, 20), foot, 12, NSFontWeightRegular).textColor = NSColor.secondaryLabelColor;
    self.recheck = [NSButton buttonWithTitle:@"重新检查" target:self action:@selector(checkAgain:)];
    self.recheck.frame = NSMakeRect(370, 17, 119, 40);
    self.recheck.keyEquivalent = @"r";
    self.recheck.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    [self.footer addSubview:self.recheck];
    self.closeButton = [NSButton buttonWithTitle:@"一键关闭" target:self action:@selector(closeRequested:)];
    self.closeButton.frame = NSMakeRect(231, 17, 135, 40);
    self.closeButton.hasDestructiveAction = YES;
    [self.footer addSubview:self.closeButton];
}

- (void)showDetails:(BOOL)expanded {
    self.disclosure.state = expanded ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.expanded == expanded) return;
    self.expanded = expanded;
    self.scroll.hidden = !expanded;
    CGFloat delta = expanded ? CCExtraHeight : -CCExtraHeight;
    NSRect frame = self.window.frame;
    frame.origin.y -= delta;
    frame.size.height += delta;
    NSScreen *screen = self.window.screen;
    if (screen) frame.origin.y = MAX(frame.origin.y, NSMinY(screen.visibleFrame));
    [self.window setFrame:frame display:YES];
    [self.footer setFrameOrigin:NSMakePoint(0, 350 + (expanded ? CCExtraHeight : 0))];
}

- (void)toggleDetails:(id)sender { [self showDetails:!self.expanded]; }
- (void)checkAgain:(id)sender { [self run:NO]; }
- (void)closeRequested:(id)sender { if (self.closeButton.enabled && !self.closeButton.hidden) [self run:YES]; }

- (void)run:(BOOL)closing {
    if (self.busy) return;
    self.busy = YES;
    self.closeButton.enabled = self.recheck.enabled = NO;
    self.statusIcon.hidden = YES;
    [self.spinner startAnimation:nil];
    self.headline.stringValue = closing ? @"正在关闭并复查…" : @"正在检查本机进程…";
    self.subtitle.stringValue = closing ? @"正在核对残留任务和自动重启的进程。" : @"仅检查当前用户的进程，不会启动 Claude。";
    self.notice.stringValue = @"";
    self.details.string = @"";
    for (NSTextField *value in self.values) value.stringValue = @"—";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSDictionary *result;
            @try { result = closing ? CCCloseTracked(self.targets) : CCCheckTracked(self.targets); }
            @catch (NSException *exception) {
                result = CCResult(@[], 0, @[], @[exception.reason ?: @"无法读取进程，请重新检查。"]);
            }
            dispatch_async(dispatch_get_main_queue(), ^{ [self showResult:result closed:closing]; });
        }
    });
}

- (void)showResult:(NSDictionary *)result closed:(BOOL)closing {
    self.busy = NO;
    [self.spinner stopAnimation:nil];
    self.statusIcon.hidden = NO;
    NSUInteger count = [result[@"remaining_count"] unsignedIntegerValue];
    NSUInteger protected = [result[@"protected_count"] unsignedIntegerValue];
    BOOL incomplete = ![result[@"scan_complete"] boolValue] || [result[@"errors"] count] > 0;
    NSString *symbol = incomplete ? @"exclamationmark.triangle.fill" :
        count ? (closing ? @"exclamationmark.circle.fill" : @"info.circle.fill") : @"checkmark.circle.fill";
    self.statusIcon.image = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
    self.statusIcon.contentTintColor = incomplete ? NSColor.systemOrangeColor :
        count ? (closing ? NSColor.systemRedColor : NSColor.systemBlueColor) : NSColor.systemGreenColor;
    self.headline.stringValue = incomplete ? @"未能确认全部关闭" :
        count ? [NSString stringWithFormat:@"%@ %lu 个相关进程", closing ? @"仍有" : @"发现", (unsigned long)count] :
        (closing ? @"复查未发现残留进程" : @"未检测到相关进程");
    self.subtitle.stringValue = incomplete ? @"部分信息读取或关闭失败，请查看详情后重新检查。" :
        protected ? @"已保护启动本工具的进程，请从访达独立打开后重试。" :
        count ? @"仅检查当前用户的本地进程，不提供网络隔离。" : @"仅代表本次本机检查结果，不提供网络隔离。";
    NSArray *keys = @[CCDesktopKind, CCCodeKind, CCDuetKind, CCChildKind];
    NSDictionary *counts = CCGroupCounts(result);
    for (NSUInteger i = 0; i < keys.count; i++) {
        NSUInteger total = [counts[keys[i]] unsignedIntegerValue];
        NSTextField *value = self.values[i];
        value.stringValue = total ? [NSString stringWithFormat:@"%lu 个进程", (unsigned long)total] :
            incomplete ? @"未确认" : @"未发现";
        value.textColor = total ? (closing ? NSColor.systemRedColor : NSColor.labelColor) : NSColor.secondaryLabelColor;
    }
    BOOL canClose = [result[@"closable_count"] unsignedIntegerValue] > 0;
    self.notice.stringValue = canClose ?
        @"请先保存工作。关闭会中断 Claude、Duet 和关联任务。\nSSH 会话和开发服务也可能中断，受保护进程会保留。" :
        @"检查不覆盖网页、虚拟机内部或远程任务。检查后，应用仍可能自行重启。";
    NSString *details = CCDetails(result);
    self.details.string = details.length ? details : @"本次检查没有可列出的进程或警告。";
    [self.details scrollRangeToVisible:NSMakeRange(0, 0)];
    if (incomplete || protected || (closing && count)) [self showDetails:YES];
    self.closeButton.title = closing ? @"重试关闭" : @"一键关闭";
    self.closeButton.hidden = !canClose;
    self.closeButton.enabled = canClose;
    self.recheck.enabled = YES;
}
@end
