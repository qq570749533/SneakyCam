#import "SneakyCamCCModule.h"
#import "../SCPaths.h"
#import <notify.h>
#import <AudioToolbox/AudioToolbox.h>

// 折叠态：一个总开关磁贴（图标 + 隐私相机 + 已启用/已关闭）
// 展开态（长按）：两颗动作卡（拍照 / 录像）+ 底部总开关胶囊
// 相机 / 录像不再各占一个 CC 模块，动作直接从总开关面板里发原生 Darwin 通知。

static NSString *const kSCActionPhoto = @"com.spark.SneakyCam.takephoto";
static NSString *const kSCActionVideo = @"com.spark.SneakyCam.startstopvideo";
static NSString *const kSCEnabledChanged = @"com.spark.SneakyCam.enabledchanged";
static NSString *const kSCStateChanged = @"com.spark.SneakyCam";

@interface SneakyCamCCModuleViewController ()
@property(nonatomic,strong) UIButton *button;
@property(nonatomic,strong) UIImageView *glyphView;
@property(nonatomic,strong) UILabel *titleLabel;
@property(nonatomic,strong) UILabel *stateLabel;

@property(nonatomic,strong) UIButton *photoButton;
@property(nonatomic,strong) UIButton *videoButton;
@property(nonatomic,strong) UIImageView *photoGlyph;
@property(nonatomic,strong) UIImageView *videoGlyph;
@property(nonatomic,strong) UILabel *photoLabel;
@property(nonatomic,strong) UILabel *videoLabel;
@property(nonatomic,strong) UIButton *masterButton;
@end

@implementation SneakyCamCCModuleViewController

#pragma mark - 生命周期

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    self.view.clipsToBounds = NO;

    [self buildCollapsedTile];
    [self buildExpandedPanel];
    [self refreshState];
}

- (void)buildCollapsedTile {
    _button = [UIButton buttonWithType:UIButtonTypeCustom];
    _button.backgroundColor = UIColor.clearColor;
    [_button addTarget:self action:@selector(toggle:) forControlEvents:UIControlEventTouchUpInside];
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
    l.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    return l;
}

- (UIButton *)cardButtonWithAction:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    b.layer.cornerRadius = 16.0;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    b.layer.borderWidth = 1.0 / UIScreen.mainScreen.scale;
    b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:b];
    return b;
}

- (void)buildExpandedPanel {
    UIImageSymbolConfiguration *big = [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightSemibold];
    UIImageSymbolConfiguration *small = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];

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

    // 底部总开关胶囊：展开态里也能直接开 / 关，不必退回折叠态
    _masterButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _masterButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    _masterButton.layer.cornerRadius = 20.0;
    _masterButton.layer.cornerCurve = kCACornerCurveContinuous;
    _masterButton.titleLabel.adjustsFontSizeToFitWidth = YES;
    _masterButton.titleLabel.minimumScaleFactor = 0.75;
    _masterButton.tintColor = [UIColor colorWithWhite:1.0 alpha:0.9];
    [_masterButton setImage:[UIImage systemImageNamed:@"power" withConfiguration:small] forState:UIControlStateNormal];
    _masterButton.imageEdgeInsets = UIEdgeInsetsMake(0, -2, 0, 2);
    _masterButton.titleEdgeInsets = UIEdgeInsetsMake(0, 2, 0, -2);
    _masterButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
    [_masterButton addTarget:self action:@selector(toggle:) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_masterButton];
}

- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated];[self refreshState];[self.view setNeedsLayout]; }
- (void)viewDidAppear:(BOOL)animated { [super viewDidAppear:animated];[self.view setNeedsLayout]; }

#pragma mark - 布局

- (void)layoutCardGlyph:(UIImageView *)glyph label:(UILabel *)label inCard:(UIButton *)card {
    CGFloat w = CGRectGetWidth(card.bounds), h = CGRectGetHeight(card.bounds);
    CGFloat side = MIN(26.0, h * 0.30);
    CGFloat glyphY = floor(h * 0.34 - side * 0.5);
    glyph.frame = CGRectIntegral(CGRectMake((w - side) / 2.0, glyphY, side, side));
    label.frame = CGRectIntegral(CGRectMake(4.0, CGRectGetMaxY(glyph.frame) + 7.0, MAX(0.0, w - 8.0), 17.0));
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    CGFloat w = CGRectGetWidth(bounds), h = CGRectGetHeight(bounds);
    BOOL compact = (w < 150.0 && h < 150.0);

    _button.frame = bounds;
    _button.hidden = !compact;
    _photoButton.hidden = compact;
    _videoButton.hidden = compact;
    _masterButton.hidden = compact;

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

    // 三键并排居中、间距一致：拍照 | 总开关 | 录像
    CGFloat pad = 12.0, gap = 10.0;
    CGFloat avail = MAX(0.0, w - pad * 2.0 - gap * 2.0);
    CGFloat masterW = floor(avail * 0.36);
    CGFloat cardW = floor((avail - masterW) / 2.0);
    CGFloat cardH = MAX(64.0, h - 20.0);
    CGFloat masterH = MIN(40.0, cardH);
    CGFloat masterY = floor(10.0 + (cardH - masterH) / 2.0);

    _photoButton.frame = CGRectMake(pad, 10.0, cardW, cardH);
    _masterButton.frame = CGRectMake(pad + cardW + gap, masterY, masterW, masterH);
    _videoButton.frame = CGRectMake(pad + cardW + gap + masterW + gap, 10.0, cardW, cardH);
    [self layoutCardGlyph:_photoGlyph label:_photoLabel inCard:_photoButton];
    [self layoutCardGlyph:_videoGlyph label:_videoLabel inCard:_videoButton];
    _masterButton.layer.cornerRadius = masterH / 2.0;
}

#pragma mark - 状态

- (BOOL)isEnabled { id v = SCReadPreferences()[@"Enabled"]; return v ? [v boolValue] : NO; }

- (void)toggle:(id)sender {
    BOOL enabled = ![self isEnabled];
    SCWritePreference(@"Enabled", @(enabled));
    notify_post(kSCEnabledChanged.UTF8String);
    notify_post(kSCStateChanged.UTF8String);
    [self refreshState];
}

// 执行拍照 / 录像：总开关关着就先自动打开再发动作，避免点了没反应
- (void)fireActionVideo:(BOOL)video {
    AudioServicesPlaySystemSound(1519);
    BOOL needEnable = ![self isEnabled];
    if (needEnable) {
        SCWritePreference(@"Enabled", @YES);
        notify_post(kSCEnabledChanged.UTF8String);
        notify_post(kSCStateChanged.UTF8String);
        [self refreshState];
    }
    const char *name = video ? kSCActionVideo.UTF8String : kSCActionPhoto.UTF8String;
    if (needEnable) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            notify_post(name);
        });
    } else {
        notify_post(name);
    }
}

- (void)takePhoto:(id)sender { [self fireActionVideo:NO]; }
- (void)toggleVideo:(id)sender { [self fireActionVideo:YES]; }

- (void)refreshState {
    BOOL enabled = [self isEnabled];

    _glyphView.tintColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 1.0 : 0.78];
    _titleLabel.textColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 1.0 : 0.84];
    _stateLabel.textColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.72 : 0.58];
    _stateLabel.text = enabled ? @"已启用" : @"已关闭";

    _photoGlyph.tintColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 1.0 : 0.70];
    _videoGlyph.tintColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 1.0 : 0.70];
    _photoLabel.textColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.95 : 0.70];
    _videoLabel.textColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.95 : 0.70];
    _photoButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.14 : 0.10];
    _videoButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.14 : 0.10];

    _masterButton.backgroundColor = [UIColor colorWithWhite:1.0 alpha:enabled ? 0.24 : 0.10];
    [_masterButton setTitle:(enabled ? @"总开关：已开启" : @"总开关：已关闭") forState:UIControlStateNormal];
    [_masterButton setTitleColor:[UIColor colorWithWhite:1.0 alpha:enabled ? 1.0 : 0.82] forState:UIControlStateNormal];
    _masterButton.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
}

#pragma mark - CC 展开

- (BOOL)shouldBeginTransitionToExpandedContentModule { return YES; }
- (void)willTransitionToExpandedContentMode:(BOOL)animated { [self refreshState];[self.view setNeedsLayout]; }
- (void)willReturnToExpandedContentModule { [self refreshState];[self.view setNeedsLayout]; }
- (CGFloat)preferredExpandedContentHeight { return 118.0; }
- (CGFloat)preferredExpandedContentWidth { CGFloat w = CGRectGetWidth(UIScreen.mainScreen.bounds) - 48.0;return MIN(MAX(w,240.0),340.0); }
- (BOOL)providesOwnPlatter { return NO; }
@end
