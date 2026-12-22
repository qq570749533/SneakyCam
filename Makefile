# 正式包口径：去 debug 版本后缀、strip 调试符号（对齐 SneakyCamMenu）
FINALPACKAGE = 1
DEBUG = 0
# 固定 arm64e 单片（rootless / roothide 同口径，不 thin 出 arm64）
ARCHS = arm64e
TARGET := iphone:clang:16.5:15.0
INSTALL_TARGET_PROCESSES = SpringBoard mediaserverd Preferences

include $(THEOS)/makefiles/common.mk

# 老 clang 不认这个开关，能识别才加（ysxj 引擎的 ObjC class RO ptrauth 加固）
SC_PAC_CFLAGS := $(shell printf 'int main(void){return 0;}' | clang -x c -fno-ptrauth-objc-class-ro -fsyntax-only - 2>/dev/null && echo -fno-ptrauth-objc-class-ro)

SC_COMMON_CFLAGS = -fobjc-arc -Wno-unused-variable -Wno-unused-value \
    -Wno-deprecated-declarations -Wno-nullability-completeness \
    -Wno-unused-function -Wno-incompatible-pointer-types

TWEAK_NAME = SneakyCamCore
SneakyCamCore_FILES = Engine/SCInstall.mm Engine/SCConfig.m Engine/SCController.m \
    Engine/SCGestureHandler.m Engine/SCIndicatorHook.m Engine/SCKeyState.m Engine/SCStatusDot.m Engine/SCCameraAuth.m \
    Engine/SCRecorder.m Engine/SCCompat.m SCPaths.m
SneakyCamCore_CFLAGS = $(SC_COMMON_CFLAGS) $(SC_PAC_CFLAGS)
SneakyCamCore_FRAMEWORKS = Foundation UIKit AVFoundation AVFAudio Photos \
    AudioToolbox CoreMedia CoreGraphics QuartzCore CoreHaptics

TWEAK_NAME += SneakySupport
SneakySupport_FILES = Support.xm
SneakySupport_CFLAGS = $(SC_COMMON_CFLAGS)
SneakySupport_FRAMEWORKS = Foundation AVFoundation

BUNDLE_NAME = SneakyCam SneakyCamCC
SneakyCam_FILES = Preferences/SCRootListController.m SCPaths.m
SneakyCam_CFLAGS = $(SC_COMMON_CFLAGS)
SneakyCam_FRAMEWORKS = UIKit Foundation
SneakyCam_PRIVATE_FRAMEWORKS = Preferences
SneakyCam_INSTALL_PATH = /Library/PreferenceBundles
SneakyCam_RESOURCE_DIRS = Preferences/Resources

SneakyCamCC_FILES = ControlCenter/SneakyCamCCModule.m ControlCenter/SneakyCamCCModuleViewController.m SCPaths.m
SneakyCamCC_CFLAGS = -fobjc-arc
SneakyCamCC_FRAMEWORKS = Foundation UIKit AudioToolbox
SneakyCamCC_PRIVATE_FRAMEWORKS = ControlCenterUIKit
SneakyCamCC_INSTALL_PATH = /Library/ControlCenter/Bundles
SneakyCamCC_RESOURCE_DIRS = ControlCenter/resources

include $(THEOS_MAKE_PATH)/tweak.mk
include $(THEOS_MAKE_PATH)/bundle.mk

before-package::
	core=$$(find $(THEOS_STAGING_DIR) -name 'SneakyCamCore.dylib' -type f | head -1); if [ -n "$$core" ]; then mv "$$core" "$${core%/*}/SneakyCam.dylib"; fi
	find $(THEOS_STAGING_DIR) -name 'SneakyCamCore.plist' -type f -delete
	find $(THEOS_STAGING_DIR) \( -name '*.dylib' -o -path '*/SneakyCam.bundle/SneakyCam' -o -path '*/SneakyCamCC.bundle/SneakyCamCC' \) -type f | while read f; do ldid -S "$$f" 2>/dev/null || true; done

after-install::
	install.exec "killall -9 SpringBoard mediaserverd 2>/dev/null || true"
