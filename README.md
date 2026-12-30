# SneakyCam 隐私相机

SneakyCam 隐私相机：iOS 15+ 息屏拍照/录像，控制中心一键开关（thin arm64e）

## 基本信息

- 包名：`com.huayuarc.sneakycam`
- 当前版本：`3.0.4`
- 架构：`iphoneos-arm64e`
- 依赖：`firmware (>= 15.0), mobilesubstrate, preferenceloader`
- 构建：GitHub Actions，Intel 免 brew（macos-15-intel）

## 功能

- 当前版在 feat/ysxj-engine 分支（默认分支），master 旧版已作废。
- 开启态白底填满磁贴：原生控制中心圆角方形填满四角，CC18/iOS27 圆形底板保持正圆。
- Darwin 通知已加鉴权，外部裸触发失效，音量键/控制中心不受影响。

## 详细说明

iOS 15+ 息屏状态拍照 / 录像插件：关闭屏幕后仍可通过音量键双击谨慎拍照或录制视频，照片/视频可保存至系统相册或 `/var/mobile/Media/Camera`。

- 包名：`com.huayuarc.sneakycam`
- 版本：`3.0.4`
- 注入进程：`SpringBoard`、`mediaserverd`、`com.apple.Celestial`、`Preferences`（过滤器见 `layout/Library/MobileSubstrate/DynamicLibraries/`）
- 架构：`arm64e`（rootless / roothide 同口径，单片不 thin）
- 最低系统：iOS 15.0

## 功能

1. **音量键触发**：双击音量上键开始/停止录像，双击音量下键拍照（可在面板关闭）。
2. **后台相机保活**：`FigCaptureClientSessionMonitor` / `FigCaptureClientSessionMonitorClient` 钩子，SpringBoard 持有后台相机访问，息屏不中断采集。
3. **控制中心模块**：只占一个 1x1 磁贴（`SneakyCamCC`）。点按 = 开关总开关；长按展开 = 「拍照 / 录像」两颗动作卡 + 底部总开关胶囊。相机、录像不再各占独立模块。
4. **偏好面板**：`SCRootListController` 提供摄像头、画质、帧率、麦克风、状态栏指示器偏移、单元格伪装等设置。

## Hook 落点

- `SBVolumeControl - increaseVolume` / `decreaseVolume`
- `FigCaptureClientSessionMonitor - _updateClientStateCondition:newValue:`
- `FigCaptureClientSessionMonitorClient - hasBackgroundCameraAccess`
- `SneakyCamCCModuleViewController`：CC 模块视图与状态刷新
- `SCRootListController`：偏好读写与 Darwin 通知

## 文件

- `Tweak.xm`：音量键触发与通知注册。
- `Support.xm`：后台相机会话监控钩子。
- `SCCaptureManager.m`：采集会话、拍照/录像、保存逻辑。
- `SCPaths.m`：隐根探测与偏好读写（AppGroup `.jbroot-` 探测）。
- `ControlCenter/`：CC 模块 bundle 源码与资源。
- `Preferences/`：设置面板控制器与 `Root.plist` 资源。
- `layout/`：注入过滤器与 PreferenceLoader 入口。

## 编译

arm64e 新 ABI 必须在 macOS（Xcode clang）上编译；Linux 旧 clang 只能出旧 ABI，iOS 15+ 会被 dyld 拒绝。

```sh
export THEOS=~/theos
make package FINALPACKAGE=1
```

推送到 GitHub 后，`Actions → Build SneakyCam` 自动准备 Theos + iPhoneOS16.5 SDK 并出包（产物在 `packages/`）。

## 边界

上游 CC 模块与采集逻辑为既有实现；本仓库只做入仓适配与打包口径对齐。包内路径仅 `Library/...`，不写死 `/var/jb` 前缀；`clean-repack.sh` 负责摊平 jbroot 前缀、ad-hoc SHA256 重签并复位 CodeDirectory identifier。

## 变更记录

- 2.2.5-2（CC 模块合并）：
  - 总开关磁贴长按展开面板重做：改为「拍照」「录像」两颗动作卡（SF Symbol + 圆角卡），底部加一条总开关胶囊，展开态即可开关，不必退回折叠态。
  - 动作走主插件原有 Darwin 通知 `com.spark.SneakyCam.takephoto` / `com.spark.SneakyCam.startstopvideo`；总开关关着时点动作会自动打开总开关（0.25s 后补发动作），不会再出现"点了没反应"。
  - 移除上游两个独立 CC 模块（`SneakyCamCCPhoto.bundle` / `SneakyCamCCVideo.bundle`）与 `SneakyCamCCRegistration`，包内只保留一个 CC 模块；`control` 增加 `Replaces/Conflicts: com.poq.sneakycam`，装本包时由 dpkg 顺手卸掉上游同功能包，避免两套模块并存。

- 入仓移植：固定 `arm64e` 单片；数据归档 xz（gzip 兜底）；dylib/bundle 重签复位本名；摊平 `var/jb` 前缀。
