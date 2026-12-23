#import "SCStatusDot.h"
#import "SCConfig.h"
#import "SCRecorder.h"
#import <UIKit/UIKit.h>

static const CGFloat SCStatusDotSize = 10.0;
static const CGFloat SCStatusDotMargin = 6.0;

static UIColor *SCStatusDotColorNamed(NSString *name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0) {
        name = @"green";
    }
    name = [name lowercaseString];
    if ([name isEqualToString:@"red"]) {
        return [UIColor colorWithRed:1.00 green:0.23 blue:0.19 alpha:0.95];
    }
    if ([name isEqualToString:@"orange"]) {
        return [UIColor colorWithRed:1.00 green:0.58 blue:0.00 alpha:0.95];
    }
    if ([name isEqualToString:@"yellow"]) {
        return [UIColor colorWithRed:1.00 green:0.84 blue:0.00 alpha:0.95];
    }
    if ([name isEqualToString:@"blue"]) {
        return [UIColor colorWithRed:0.00 green:0.48 blue:1.00 alpha:0.95];
    }
    if ([name isEqualToString:@"cyan"]) {
        return [UIColor colorWithRed:0.20 green:0.78 blue:0.85 alpha:0.95];
    }
    if ([name isEqualToString:@"purple"]) {
        return [UIColor colorWithRed:0.69 green:0.32 blue:0.87 alpha:0.95];
    }
    if ([name isEqualToString:@"pink"]) {
        return [UIColor colorWithRed:1.00 green:0.42 blue:0.65 alpha:0.95];
    }
    if ([name isEqualToString:@"white"]) {
        return [UIColor colorWithRed:1.00 green:1.00 blue:1.00 alpha:0.95];
    }
    return [UIColor colorWithRed:0.13 green:0.85 blue:0.35 alpha:0.95];
}

#pragma mark - 圆点视图

@interface SCStatusDotView : UIView
@end

@implementation SCStatusDotView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithRed:0.13 green:0.85 blue:0.35 alpha:0.95];
        self.layer.cornerRadius = frame.size.width / 2.0;
        self.layer.masksToBounds = NO;
        // 固定 shadowPath，避免每帧离屏重算阴影
        self.layer.shadowPath = [UIBezierPath bezierPathWithOvalInRect:self.bounds].CGPath;
        self.layer.shadowColor = [UIColor blackColor].CGColor;
        self.layer.shadowOpacity = 0.3;
        self.layer.shadowRadius = 2.0;
        self.layer.shadowOffset = CGSizeZero;
        self.userInteractionEnabled = NO;
    }
    return self;
}

@end

#pragma mark - 不拦事件的窗口

@interface SCStatusDotWindow : UIWindow
@end

@implementation SCStatusDotWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(nullable UIEvent *)event {
    return nil;
}

- (BOOL)pointInside:(CGPoint)point withEvent:(nullable UIEvent *)event {
    return NO;
}

@end

#pragma mark - 控制器

@interface SCStatusDot ()
@property (nonatomic, strong, nullable) SCStatusDotWindow *window;
@property (nonatomic, strong, nullable) SCStatusDotView *dot;
@property (nonatomic, assign) BOOL installed;
- (void)sc_dot_refresh;
- (void)sc_dot_preferencesChanged;
@end

static void SCStatusDotObserver(CFNotificationCenterRef center,
                                void *observer,
                                CFStringRef name,
                                const void *object,
                                CFDictionaryRef userInfo) {
    SCStatusDot *dot = (__bridge SCStatusDot *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [dot sc_dot_refresh];
    });
}

@implementation SCStatusDot

+ (instancetype)sc_dot_shared {
    static SCStatusDot *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[self alloc] init];
    });
    return shared;
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (![keyPath isEqualToString:@"sc_engine_isVideoRecording"]) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self sc_dot_refresh];
    });
}

- (void)sc_dot_preferencesChanged {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self sc_dot_refresh];
    });
}

#pragma mark - 展示

- (SCStatusDotWindow *)sc_dot_window {
    if (self.window) {
        return self.window;
    }
    SCStatusDotWindow *window = [[SCStatusDotWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    window.windowLevel = UIWindowLevelAlert + 1.0;
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    window.userInteractionEnabled = NO;
    window.rootViewController = [[UIViewController alloc] init];
    window.rootViewController.view.backgroundColor = [UIColor clearColor];
    window.hidden = YES;

    SCStatusDotView *dot = [[SCStatusDotView alloc] initWithFrame:CGRectMake(0, 0, SCStatusDotSize, SCStatusDotSize)];
    [window.rootViewController.view addSubview:dot];

    self.window = window;
    self.dot = dot;
    return window;
}

- (nullable UIWindowScene *)sc_dot_windowScene {
    if (@available(iOS 13.0, *)) {
        UIApplication *app = [UIApplication sharedApplication];
        for (UIScene *scene in app.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) {
                continue;
            }
            if (scene.activationState == UISceneActivationStateForegroundActive) {
                return (UIWindowScene *)scene;
            }
        }
        for (UIWindow *window in app.windows) {
            if (window.windowScene) {
                return window.windowScene;
            }
        }
        for (UIScene *scene in app.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                return (UIWindowScene *)scene;
            }
        }
    }
    return nil;
}

- (void)sc_dot_refresh {
    @try {
        SCEngineConfig *config = [SCEngineConfig sc_engine_shared];
        BOOL wanted = [config sc_engine_isEnabled] &&
                      [config sc_engine_boolForKey:@"RecordingIndicator" defaultValue:NO] &&
                      [[SCEngineRecorder sc_engine_sharedRecorder] sc_engine_isVideoRecording];
        if (!wanted) {
            if (self.window) {
                self.window.hidden = YES;
            }
            return;
        }

        SCStatusDotWindow *window = [self sc_dot_window];
        if (@available(iOS 13.0, *)) {
            UIWindowScene *scene = [self sc_dot_windowScene];
            if (scene && window.windowScene != scene) {
                window.windowScene = scene;
            }
        }
        window.frame = [UIScreen mainScreen].bounds;

        NSString *colorName = [config sc_engine_stringForKey:@"indicatorColor" defaultValue:@"green"];
        self.dot.backgroundColor = SCStatusDotColorNamed(colorName);

        double offsetX = [config sc_engine_doubleForKey:@"StatusBarIndicatorOffsetX" defaultValue:0.5];
        double offsetY = [config sc_engine_doubleForKey:@"StatusBarIndicatorOffsetY" defaultValue:0.05];
        offsetX = MAX(0.0, MIN(1.0, offsetX));
        offsetY = MAX(0.0, MIN(1.0, offsetY));

        CGRect bounds = window.bounds;
        CGFloat spanX = MAX(0.0, bounds.size.width - SCStatusDotSize - 2 * SCStatusDotMargin);
        CGFloat spanY = MAX(0.0, bounds.size.height - SCStatusDotSize - 2 * SCStatusDotMargin);
        self.dot.frame = CGRectMake(SCStatusDotMargin + offsetX * spanX,
                                    SCStatusDotMargin + offsetY * spanY,
                                    SCStatusDotSize,
                                    SCStatusDotSize);
        window.hidden = NO;
    } @catch (NSException *exception) {
        if (self.window) {
            self.window.hidden = YES;
        }
    }
}

#pragma mark - 安装

- (void)sc_dot_install {
    if (self.installed) {
        return;
    }
    self.installed = YES;

    @try {
        [[SCEngineRecorder sc_engine_sharedRecorder]
            addObserver:self
             forKeyPath:@"sc_engine_isVideoRecording"
                options:NSKeyValueObservingOptionNew
                context:NULL];
    } @catch (NSException *exception) {
    }

    // 同时盯引擎的状态广播：关总开关、异常收摊时也能第一时间把圆点收掉
    for (NSString *note in @[@"com.spark.SneakyCam.preferences-changed",
                             @"com.spark.SneakyCam",
                             @"com.spark.SneakyCam.enabledchanged",
                             @"com.spark.SneakyCam.videostate",
                             @"com.spark.SneakyCam.statechanged"]) {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)self,
                                        SCStatusDotObserver,
                                        (__bridge CFStringRef)note,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self sc_dot_refresh];
    });
}

@end
