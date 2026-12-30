#import <dlfcn.h>
#import "SneakyCamCCModule.h"
#import "../SCPaths.h"
#import <notify.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/message.h>

// 折叠态：一个总开关磁贴（图标 + 隐私相机 + 已启用/已关闭）
// 展开态（长按）：两颗动作卡（拍照 / 录像）+ 底部总开关胶囊
// 相机 / 录像不再各占一个 CC 模块，动作直接从总开关面板里发原生 Darwin 通知。

static NSString *const kSCEnabledChanged = @"com.spark.SneakyCam.enabledchanged";
static NSString *const kSCStateChanged = @"com.spark.SneakyCam";
static NSString *const kSCPhotoDone = @"com.spark.SneakyCam.photodone";
static NSString *const kSCVideoState = @"com.spark.SneakyCam.videostate";

// 控制中心会在滚动/展开时反复问开关状态，这里做 0.4 秒合并缓存，
// 避免每次布局都去读一遍偏好文件
static NSDictionary *SCPrefsSnapshot;
static NSTimeInterval SCPrefsStamp;

static void SCPrefsInvalidate(void) {
    SCPrefsStamp = 0;
}

static NSDictionary *SCPrefsCached(void) {
    NSTimeInterval now = CACurrentMediaTime();
    if (SCPrefsSnapshot && SCPrefsStamp > 0 && now - SCPrefsStamp < 0.4) {
        return SCPrefsSnapshot;
    }
    SCPrefsSnapshot = SCReadPreferences() ?: @{};
    SCPrefsStamp = now;
    return SCPrefsSnapshot;
}

@interface SneakyCamCCModuleViewController ()
@property(nonatomic,strong) UIButton *button;
@property(nonatomic,strong) UIView *tileBackground;
@property(nonatomic,strong) UIImageView *glyphView;
@property(nonatomic,strong) UILabel *titleLabel;
@property(nonatomic,strong) UILabel *stateLabel;

@property(nonatomic,strong) UIButton *photoButton;
@property(nonatomic,strong) UIButton *videoButton;
@property(nonatomic,strong) UIImageView *photoGlyph;
@property(nonatomic,strong) UIImageView *videoGlyph;
@property(nonatomic,strong) UILabel *photoLabel;
@property(nonatomic,strong) UILabel *videoLabel;
@property(nonatomic,strong) UIButton *torchButton;
@property(nonatomic,strong) UIImageView *torchGlyph;
@property(nonatomic,strong) UILabel *torchLabel;
@property(nonatomic,assign) BOOL torchActive;
@property(nonatomic,strong) NSTimer *syncTimer;
@property(nonatomic,strong) UIButton *masterButton;
@property(nonatomic,strong) UIImageView *masterGlyph;
@property(nonatomic,strong) UILabel *masterLabel;

// 动作高亮：拍照进行中 / 录像进行中
@property(nonatomic,assign) BOOL photoBusy;
@property(nonatomic,assign) BOOL videoActive;

- (void)sc_handleStateNote:(NSString *)note;
- (void)refreshState;
@end

static void SCStateNoteCallback(CFNotificationCenterRef center,
                                void *observer,
                                CFStringRef name,
                                const void *object,
                                CFDictionaryRef userInfo) {
    SneakyCamCCModuleViewController *vc = (__bridge SneakyCamCCModuleViewController *)observer;
    if (!vc) {
        return;
    }
    NSString *note = (__bridge NSString *)name;
    SCPrefsInvalidate();
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc sc_handleStateNote:note];
    });
}

@implementation SneakyCamCCModuleViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.view.clipsToBounds = NO;

    [self buildCollapsedTile];
    [self buildExpandedPanel];
    [self sc_installStateObservers];
    [self sc_syncVideoState];
    [self refreshState];
}

- (void)buildCollapsedTile {
    // 开启态：白底高亮（对齐系统 CC 打开态），关闭态：原来的半透明底
    _tileBackground = [UIView new];
    _tileBackground.userInteractionEnabled = NO;
    _tileBackground.backgroundColor = UIColor.clearColor;
    [self.view addSubview:_tileBackground];

    _button = [UIButton buttonWithType:UIButtonTypeCustom];
    _button.backgroundColor = UIColor.clearColor;
    // 单击直接展开面板；总开关改由面板里的「总开关」按钮负责
    [_button addTarget:self action:@selector(sc_handleTileTap:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_button];

    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightSemibold];
    _glyphView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"camera.fill" withConfiguration:config]];
    _glyphView.contentMode = UIViewContentModeScaleAspectFit;
    [_button addSubview:_glyphView];

    _titleLabel = [UILabel new];
    _titleLabel.text = @"隐私相机";
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.adjustsFontSizeToFitWidth = YES;
    _titleLabel.minimumScaleFactor = 0.65;
    _titleLabel.numberOfLines = 1;
    _titleLabel.lineBreakMode = NSLineBreakByClipping;
    [_button addSubview:_titleLabel];

    _stateLabel = [UILabel new];
    _stateLabel.textAlignment = NSTextAlignmentCenter;
    _stateLabel.adjustsFontSizeToFitWidth = YES;
    _stateLabel.minimumScaleFactor = 0.70;
    _stateLabel.numberOfLines = 1;
    _stateLabel.lineBreakMode = NSLineBreakByClipping;
    [_button addSubview:_stateLabel];
}

- (UILabel *)cardLabelWithText:(NSString *)text {
    UILabel *l = [UILabel new];
    l.text = text;
    l.textAlignment = NSTextAlignmentCenter;
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.8;
    l.numberOfLines = 1;
    l.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    return l;
}

- (UIButton *)cardButtonWithAction:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    b.layer.cornerRadius = 14.0;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    // 白色描边 0.5pt，四种状态、开关态都保持同一套描边
    b.layer.borderWidth = 0.5;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.5].CGColor;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:b];
    return b;
}

- (void)buildExpandedPanel {
    UIImageSymbolConfiguration *big = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];

    _photoButton = [self cardButtonWithAction:@selector(takePhoto:)];
    _photoGlyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"camera.fill" withConfiguration:big]];
    _photoGlyph.contentMode = UIViewContentModeScaleAspectFit;
    [_photoButton addSubview:_photoGlyph];
    _photoLabel = [self cardLabelWithText:@"拍照"];
    [_photoButton addSubview:_photoLabel];

    _videoButton = [self cardButtonWithAction:@selector(toggleVideo:)];
    _videoGlyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"video.fill" withConfiguration:big]];
    _videoGlyph.contentMode = UIViewContentModeScaleAspectFit;
    [_videoButton addSubview:_videoGlyph];
    _videoLabel = [self cardLabelWithText:@"录像"];
    [_videoButton addSubview:_videoLabel];

    // 录像中手电筒：录像时系统相机占住闪光灯，控制中心那颗会变灰，这里给一个自己的开关
    _torchButton = [self cardButtonWithAction:@selector(toggleTorch:)];
    _torchGlyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"flashlight.on.fill" withConfiguration:big]];
    _torchGlyph.contentMode = UIViewContentModeScaleAspectFit;
    [_torchButton addSubview:_torchGlyph];
    _torchLabel = [self cardLabelWithText:@"手电筒"];
    [_torchButton addSubview:_torchLabel];

    // 总开关：展开态里也能直接开 / 关，做成与两侧同尺寸的卡片，仅保留电源图标 + 状态文案
    _masterButton = [self cardButtonWithAction:@selector(toggle:)];
    _masterButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _masterGlyph = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"power" withConfiguration:big]];
    _masterGlyph.contentMode = UIViewContentModeScaleAspectFit;
    [_masterButton addSubview:_masterGlyph];
    _masterLabel = [self cardLabelWithText:@"总开关"];
    [_masterButton addSubview:_masterLabel];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self sc_syncVideoState];
    self.torchActive = SCTorchEngineOn();
    [self refreshState];
    [self.view setNeedsLayout];
    [self sc_stopSyncTimer];
    self.syncTimer = [NSTimer scheduledTimerWithTimeInterval:0.4
                                                      target:self
                                                    selector:@selector(sc_syncTick:)
                                                    userInfo:nil
                                                     repeats:YES];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.view setNeedsLayout];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self sc_stopSyncTimer];
}

- (void)sc_stopSyncTimer {
    [self.syncTimer invalidate];
    self.syncTimer = nil;
}

- (void)sc_syncTick:(NSTimer *)timer {
    BOOL wasVideo = self.videoActive, wasTorch = self.torchActive;
    [self sc_syncVideoState];
    self.torchActive = SCTorchEngineOn();
    if (wasVideo != self.videoActive || wasTorch != self.torchActive) {
        [self refreshState];
    }
}

#pragma mark - 动作高亮

- (void)sc_installStateObservers {
    CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
    for (NSString *note in @[kSCPhotoDone, kSCVideoState]) {
        CFNotificationCenterAddObserver(darwin,
                                        (__bridge const void *)self,
                                        SCStateNoteCallback,
                                        (__bridge CFStringRef)note,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }
}

- (void)dealloc {
    CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
    for (NSString *note in @[kSCPhotoDone, kSCVideoState]) {
        CFNotificationCenterRemoveObserver(darwin, (__bridge const void *)self,
                                           (__bridge CFStringRef)note, NULL);
    }
}

// 录像状态以引擎写的状态文件为准，面板重开也能对上
- (void)sc_syncVideoState {
    NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/YinCamera.state.plist"];
    BOOL wasActive = self.videoActive;
    self.videoActive = [state[@"video"] boolValue];
    if (wasActive && !self.videoActive) {
        // 录像结束引擎一律关灯
        self.torchActive = SCTorchEngineOn();
    }
}

- (void)sc_handleStateNote:(NSString *)note {
    if ([note isEqualToString:kSCPhotoDone]) {
        self.photoBusy = NO;
    } else if ([note isEqualToString:kSCVideoState]) {
        [self sc_syncVideoState];
    }
    [self refreshState];
}

// 开启态底色：对齐系统 CC「竖屏锁定 / 静音」点亮时的纯白磁贴
static UIColor *SCCardActiveFill(void) {
    return [UIColor colorWithWhite:1.0 alpha:1.0];
}

// 高亮底色 = 开启态纯白 + 深色图标文字
- (void)sc_applyCard:(UIButton *)card
               glyph:(UIImageView *)glyph
               label:(UILabel *)label
              active:(BOOL)active
             enabled:(BOOL)enabled {
    if (!card) {
        return;
    }
    UIColor *warm = SCCardActiveFill();
    UIColor *ink = [UIColor colorWithWhite:0.10 alpha:1.0];
    // 底色与图标/文字颜色都不随总开关状态变化，避免面板出现轻微明暗差
    card.backgroundColor = active ? warm : [UIColor colorWithWhite:1.0 alpha:0.14];
    glyph.tintColor = active ? ink : [UIColor colorWithWhite:1.0 alpha:0.92];
    label.textColor = active ? ink : [UIColor colorWithWhite:1.0 alpha:0.92];
}

#pragma mark - 布局

- (void)layoutCardGlyph:(UIImageView *)glyph label:(UILabel *)label inCard:(UIButton *)card {
    CGFloat w = CGRectGetWidth(card.bounds), h = CGRectGetHeight(card.bounds);
    CGFloat side = MIN(20.0, h * 0.30);
    CGFloat labelH = 15.0;
    CGFloat spacing = 4.0;
    CGFloat blockH = side + spacing + labelH;
    CGFloat glyphY = floor((h - blockH) / 2.0);
    glyph.frame = CGRectIntegral(CGRectMake((w - side) / 2.0, glyphY, side, side));
    label.frame = CGRectIntegral(CGRectMake(2.0, CGRectGetMaxY(glyph.frame) + spacing,
                                             MAX(0.0, w - 4.0), labelH));
}

// 系统底板（platter）的真实圆角：原生 CC 是圆角方形磁贴，CC18/iOS27 是正圆。
// 不能写死正圆（原生下四角填不满、露出深色底板），也不能按某个 dylib 是否加载猜
// （iOS27 插件在原生布局下也加载着）。直接在祖先/兄弟视图里找与本模块同框的
// 底板视图，读它的 layer.cornerRadius，形状跟着系统走。
- (CGFloat)sc_platterCornerRadius {
    if (!self.view.window) {
        return 0.0;
    }
    CGRect own = [self.view convertRect:self.view.bounds toView:nil];
    CGFloat best = 0.0;
    UIView *ancestor = self.view.superview;
    for (int depth = 0; ancestor && depth < 8; depth++, ancestor = ancestor.superview) {
        NSMutableArray<UIView *> *candidates = [NSMutableArray arrayWithObject:ancestor];
        [candidates addObjectsFromArray:ancestor.subviews];
        for (UIView *candidate in candidates) {
            if (candidate == self.view) {
                continue;
            }
            CGRect rect = [candidate convertRect:candidate.bounds toView:nil];
            if (fabs(CGRectGetWidth(rect) - CGRectGetWidth(own)) > 8.0 ||
                fabs(CGRectGetHeight(rect) - CGRectGetHeight(own)) > 8.0 ||
                fabs(CGRectGetMidX(rect) - CGRectGetMidX(own)) > 8.0 ||
                fabs(CGRectGetMidY(rect) - CGRectGetMidY(own)) > 8.0) {
                continue;
            }
            CGFloat radius = candidate.layer.cornerRadius;
            if (candidate.layer.mask) {
                radius = MAX(radius, candidate.layer.mask.cornerRadius);
            }
            best = MAX(best, radius);
        }
    }
    return best;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    CGFloat w = CGRectGetWidth(bounds), h = CGRectGetHeight(bounds);
    BOOL compact = (w < 150.0 && h < 150.0);

    _button.frame = bounds;
    CGFloat tileSide = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds));
    // 开启态白底填满整个磁贴，圆角对齐系统底板：原生圆角方形就填满四角，
    // 圆形底板（CC18/iOS27）仍是居中正圆。找不到底板圆角时按原生磁贴比例兜底。
    CGFloat platterRadius = [self sc_platterCornerRadius];
    if (platterRadius >= tileSide / 2.0 - 2.0) {
        _tileBackground.frame = CGRectMake(round((w - tileSide) / 2.0),
                                           round((h - tileSide) / 2.0),
                                           tileSide, tileSide);
        _tileBackground.layer.cornerRadius = tileSide / 2.0;
    } else {
        _tileBackground.frame = bounds;
        _tileBackground.layer.cornerRadius = platterRadius > 4.0
            ? MIN(platterRadius, tileSide / 2.0)
            : tileSide * 0.30;
    }
    _tileBackground.layer.cornerCurve = kCACornerCurveContinuous;
    _tileBackground.layer.masksToBounds = YES;
    _tileBackground.clipsToBounds = YES;
    _tileBackground.hidden = !compact;
    _button.hidden = !compact;
    _photoButton.hidden = compact;
    _videoButton.hidden = compact;
    _masterButton.hidden = compact;
    _torchButton.hidden = compact;

    if (compact) {
        CGFloat icon = 24.0, titleH = 15.0, stateH = 12.0, gap = 2.0;
        CGFloat total = icon + gap + titleH + stateH;
        CGFloat y = floor(MAX(5.0, (h - total) / 2.0));
        _glyphView.frame = CGRectIntegral(CGRectMake((w - icon) / 2.0, y, icon, icon));
        y += icon + gap;
        _titleLabel.frame = CGRectIntegral(CGRectMake(3.0, y, MAX(0, w - 6.0), titleH));
        y += titleH;
        _stateLabel.frame = CGRectIntegral(CGRectMake(3.0, y, MAX(0, w - 6.0), stateH));
        _titleLabel.font = [UIFont systemFontOfSize:10.0 weight:UIFontWeightSemibold];
        _stateLabel.font = [UIFont systemFontOfSize:8.0 weight:UIFontWeightRegular];
        return;
    }

    // 四颗正圆等距居中：总开关 | 拍照 | 录像 | 手电筒
    CGFloat gap = 8.0;
    CGFloat side = MAX(38.0, floor((h - 12.0) * 0.75));
    side = MIN(side, floor((w - gap * 3.0 - 14.0) / 4.0));
    CGFloat rowW = side * 4.0 + gap * 3.0;
    CGFloat startX = floor((w - rowW) / 2.0);
    CGFloat top = floor((h - side) / 2.0);
    CGFloat radius = side / 2.0;

    _masterButton.frame = CGRectMake(startX, top, side, side);
    _photoButton.frame = CGRectMake(startX + side + gap, top, side, side);
    _videoButton.frame = CGRectMake(startX + (side + gap) * 2.0, top, side, side);
    _torchButton.frame = CGRectMake(startX + (side + gap) * 3.0, top, side, side);
    _photoButton.layer.cornerRadius = radius;
    _videoButton.layer.cornerRadius = radius;
    _torchButton.layer.cornerRadius = radius;
    _masterButton.layer.cornerRadius = radius;
    [self layoutCardGlyph:_photoGlyph label:_photoLabel inCard:_photoButton];
    [self layoutCardGlyph:_videoGlyph label:_videoLabel inCard:_videoButton];
    [self layoutCardGlyph:_torchGlyph label:_torchLabel inCard:_torchButton];
    [self layoutCardGlyph:_masterGlyph label:_masterLabel inCard:_masterButton];
}

#pragma mark - 手电筒真实状态

// 面板和引擎在同一个进程里，直接取引擎的灯状态，避免本地猜
static BOOL SCTorchEngineOn(void) {
    static BOOL (*fn)(void) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (BOOL (*)(void))dlsym(RTLD_DEFAULT, "sc_engine_recordingTorchOn");
    });
    return fn ? fn() : NO;
}

#pragma mark - 状态

- (BOOL)isEnabled { id v = SCPrefsCached()[@"Enabled"]; return v ? [v boolValue] : NO; }

- (void)sc_handleTileTap:(id)sender {
    // 单击等于「展开」，不再切换总开关
    // 单参 BOOL（动画标志）的展开入口
    NSArray<NSString *> *boolSelectors = @[@"expandModuleAnimated:",
                                           @"_expandModuleAnimated:",
                                           @"presentExpandedModuleAnimated:"];
    // 单参对象（click interaction）的展开入口：CC18 的 C18ModuleView 走 _expandFromClickInteraction:
    NSArray<NSString *> *objectSelectors = @[@"_expandFromClickInteraction:"];
    // 无参展开入口
    NSArray<NSString *> *plainSelectors = @[@"expandModule"];

    UIResponder *responder = self;
    while (responder) {
        for (NSString *selectorName in boolSelectors) {
            SEL selector = NSSelectorFromString(selectorName);
            if (![responder respondsToSelector:selector]) { continue; }
            @try {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(responder, selector, YES);
                return;
            } @catch (NSException *exception) {
            }
        }
        for (NSString *selectorName in objectSelectors) {
            SEL selector = NSSelectorFromString(selectorName);
            if (![responder respondsToSelector:selector]) { continue; }
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(responder, selector, nil);
                return;
            } @catch (NSException *exception) {
            }
        }
        for (NSString *selectorName in plainSelectors) {
            SEL selector = NSSelectorFromString(selectorName);
            if (![responder respondsToSelector:selector]) { continue; }
            @try {
                ((void (*)(id, SEL))objc_msgSend)(responder, selector);
                return;
            } @catch (NSException *exception) {
            }
        }
        responder = responder.nextResponder;
    }
    // 找不到展开入口时至少别丢点击
    [self toggle:sender];
}

- (void)toggleTorch:(id)sender {
    if (!self.videoActive) {
        AudioServicesPlaySystemSound(1519);
        self.torchActive = NO;
        [self refreshState];
        return;
    }
    AudioServicesPlaySystemSound(1519);
    // 开关没开时用户主动按灯，就顺手把「录像中允许手电筒」打开，避免按钮看着是死的
    id torchPref = SCPrefsCached()[@"TorchDuringVideo"];
    BOOL torchAllowed = torchPref ? [torchPref boolValue] : NO;
    if (!torchAllowed) {
        SCWritePreference(@"TorchDuringVideo", @YES);
        SCPrefsInvalidate();
        notify_post("com.spark.SneakyCam.preferences-changed");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SCPostAuthorizedAction(@"toggleflashlight");
        });
    } else {
        SCPostAuthorizedAction(@"toggleflashlight");
    }
    self.torchActive = !SCTorchEngineOn();
    [self refreshState];
    // 引擎真正点灯/关灯有几十到几百毫秒延迟，回读几次把状态对上
    for (NSNumber *delay in @[@0.15, @0.45, @1.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            BOOL on = SCTorchEngineOn();
            if (on != self.torchActive) {
                self.torchActive = on;
                [self refreshState];
            }
        });
    }
}

- (void)toggle:(id)sender {
    BOOL enabled = ![self isEnabled];
    SCWritePreference(@"Enabled", @(enabled));
    SCPrefsInvalidate();
    notify_post(kSCEnabledChanged.UTF8String);
    notify_post(kSCStateChanged.UTF8String);
    if (!enabled) {
        // 关总开关后引擎会把录像收掉，面板先自己同步，别等状态文件
        self.videoActive = NO;
        self.torchActive = NO;
        self.photoBusy = NO;
    }
    // 单击开关给一下触感：系统音 1519 + 轻震，与动作按钮一致
    AudioServicesPlaySystemSound(1519);
    UIImpactFeedbackGenerator *haptic =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [haptic prepare];
    [haptic impactOccurred];
    [self refreshState];
}

// 执行拍照 / 录像：总开关关着就先自动打开再发动作，避免点了没反应
- (void)fireActionVideo:(BOOL)video {
    AudioServicesPlaySystemSound(1519);
    BOOL needEnable = ![self isEnabled];
    if (needEnable) {
        SCWritePreference(@"Enabled", @YES);
        SCPrefsInvalidate();
        notify_post(kSCEnabledChanged.UTF8String);
        notify_post(kSCStateChanged.UTF8String);
        [self refreshState];
    }
    NSString *action = video ? @"startstopvideo" : @"takephoto";
    if (needEnable) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            SCPostAuthorizedAction(action);
        });
    } else {
        SCPostAuthorizedAction(action);
    }
}

- (void)takePhoto:(id)sender {
    [self fireActionVideo:NO];
    // 点击即变白底，拍完（收到 photodone）再恢复；万一通知丢了 4 秒兜底
    self.photoBusy = YES;
    [self refreshState];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.photoBusy) {
            self.photoBusy = NO;
            [self refreshState];
        }
    });
}
- (void)toggleVideo:(id)sender {
    [self fireActionVideo:YES];
    // 乐观切换，真实状态随后由 videostate 通知校正（包含启动失败、被系统打断）
    self.videoActive = !self.videoActive;
    [self refreshState];
}

- (void)refreshState {
    BOOL enabled = [self isEnabled];

    UIColor *inkColor = [UIColor colorWithWhite:0.10 alpha:1.0];
    _glyphView.tintColor = enabled ? inkColor : [UIColor colorWithWhite:1.0 alpha:0.78];
    _titleLabel.textColor = enabled ? inkColor : [UIColor colorWithWhite:1.0 alpha:0.84];
    _stateLabel.textColor = enabled ? [UIColor colorWithWhite:0.25 alpha:1.0]
                                    : [UIColor colorWithWhite:1.0 alpha:0.58];
    _stateLabel.text = enabled ? @"已启用" : @"已关闭";
    // 原生开启态：暖白实底铺满整个磁贴；关闭态完全透明，露出系统底板
    _tileBackground.backgroundColor = enabled ? SCCardActiveFill() : UIColor.clearColor;

    [self sc_applyCard:_photoButton glyph:_photoGlyph label:_photoLabel
                active:self.photoBusy enabled:enabled];
    [self sc_applyCard:_videoButton glyph:_videoGlyph label:_videoLabel
                active:self.videoActive enabled:enabled];
    [self sc_applyCard:_torchButton glyph:_torchGlyph label:_torchLabel
                active:self.torchActive enabled:enabled];

    _masterButton.backgroundColor = enabled
        ? SCCardActiveFill()
        : [UIColor colorWithWhite:1.0 alpha:0.14];
    _masterGlyph.tintColor = enabled ? [UIColor colorWithWhite:0.10 alpha:1.0]
                                     : [UIColor colorWithWhite:1.0 alpha:0.92];
    _masterLabel.text = @"总开关";
    _masterLabel.textColor = enabled ? [UIColor colorWithWhite:0.10 alpha:1.0]
                                     : [UIColor colorWithWhite:1.0 alpha:0.92];
}

#pragma mark - CC 展开

- (BOOL)shouldBeginTransitionToExpandedContentModule { return YES; }
- (void)willTransitionToExpandedContentMode:(BOOL)animated { [self refreshState];[self.view setNeedsLayout]; }
- (void)willReturnToExpandedContentModule { [self refreshState];[self.view setNeedsLayout]; }
- (CGFloat)preferredExpandedContentHeight { return 104.0; }
- (CGFloat)preferredExpandedContentWidth { CGFloat w = CGRectGetWidth(UIScreen.mainScreen.bounds) - 48.0;return MIN(MAX(w,240.0),340.0); }
- (BOOL)providesOwnPlatter { return NO; }
@end
