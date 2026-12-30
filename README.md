# 设备朝下锁屏

设备朝下锁屏：屏幕朝下静置时自动锁定设备（thin arm64e）

## 基本信息

- 包名：`com.facedowntolock`
- 当前版本：`1.1.5`
- 架构：`iphoneos-arm64e`
- 依赖：`mobilesubstrate, firmware (>= 15.0)`
- 构建：GitHub Actions，Intel 免 brew（macos-15-intel）

## 详细说明

屏幕朝下放置时自动锁定设备，注入 `com.apple.springboard`。面向 Dopamine 等
rootless / roothide 越狱，arm64e 单切片。

## 行为

- 用 `CMMotionManager` 的 `deviceMotion.gravity` 判定姿态：连续 2 帧接近水平且屏幕朝下
  （`fabs(y) <= 0.15 && z >= 0.8`）后，挂一个 **3 秒延迟锁**；静置满 3 秒才锁屏。
  朝下还须静止（角速度模长 ≤ 0.25 rad/s 且用户加速度模长 ≤ 0.08g）：走路/乘车时
  屏幕朝下不算静置，延迟期间移动也会取消待执行的锁，静止后重新计数。
- 采样 5Hz，运动队列本地计数、只在姿态变化时投递状态队列；锁屏/息屏时暂停采样、
  解锁后恢复。锁屏动作在主线程下发；延迟期间翻起 / 离开朝下即取消待执行的锁屏；
  触发时再确认仍朝下且未锁才执行。
- 已锁定时不再重复触发；设备转朝上后复位，允许下一次朝下再次锁屏。
- 锁屏走 `SpringBoard sharedApplication -> _simulateLockButtonPress`（模拟锁屏键，
  连同背光熄灭）；缺该选择器时回退 `SBLockScreenManager lockUIFromSource:withOptions:`；
  两条路径都失败时不记冷却，允许下次朝下重新触发。

## 打包方式

`build.sh` 用 clang 编单切片 **arm64e** dylib（libobjc 原生运行时，不链接
CydiaSubstrate / Logos），再手搓 deb。CI 为 macOS runner，产物 artifact `FaceDownLock-deb`。

```
FaceDownLock.m            姿态检测与锁屏逻辑
FaceDownLock.plist        Filter → Bundles → com.apple.springboard
control                   deb 元数据
build.sh                  clang 编译 + codesign 签名 + pack-deb 打包
scripts/pack-deb.sh       免 brew/dpkg 打包
.github/workflows/build.yml   CI：macos-15-intel，免 brew
```

## 备注

- 最低部署版本 15.0；编译 SDK 由 CI macOS runner 的 Xcode 默认提供，未写死版本。
- 若在某台设备上朝下/朝上判定反了（拿起时锁屏），把 `FDLClassify` 里 FaceUp / FaceDown
  两条的 `z` 阈值对调即可。
