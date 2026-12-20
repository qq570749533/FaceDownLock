// FaceDownLock —— 屏幕朝下放置时自动锁定设备
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide（/var/jb、
// .jbroot）下都能加载。
//
// 检测：CMMotionManager deviceMotion gravity 判定设备姿态，连续多帧朝下才触发，避免
// 抖动误锁。姿态阈值参考现行抬手亮屏类插件：
//   FaceUp  : fabs(y) <= 0.15 && z <= -0.8
//   FaceDown: fabs(y) <= 0.15 && z >=  0.8
// 锁屏：SpringBoard sharedApplication -> _simulateLockButtonPress（私有头
// SpringBoard.h 已确认）；缺选择器时回退 SBLockScreenManager lockUIFromSource:withOptions:。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 常量

static const double FDL_GRAVITY_THRESHOLD = 0.8;   // |z| 主导，设备接近水平
static const double FDL_SIDE_TOLERANCE    = 0.15;  // |y| 容差
static const NSTimeInterval FDL_MOTION_INTERVAL = 1.0 / 20.0;
static const NSInteger FDL_DOWN_STREAK_NEEDED = 2; // 连续 N 帧朝下才触发，滤掉抖动

typedef NS_ENUM(NSInteger, FDLMotionType) {
    FDLMotionUnknown = 0,
    FDLMotionPortrait,
    FDLMotionFaceUp,
    FDLMotionFaceDown,
    FDLMotionOther,
};

#pragma mark - 状态

static CMMotionManager *fdl_motion;
static NSInteger fdl_downStreak = 0;
static BOOL fdl_lockedThisEpisode = NO;

#pragma mark - 私有接口（运行时解析，不依赖私有头文件）

static BOOL FDLIsDeviceLocked(void) {
    Class sbCls = objc_getClass("SpringBoard");
    if (sbCls) {
        id sb = ((id (*)(Class, SEL))objc_msgSend)(sbCls, @selector(sharedApplication));
        if (sb && [sb respondsToSelector:@selector(isLocked)]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(sb, @selector(isLocked));
        }
    }
    Class mgrCls = objc_getClass("SBLockScreenManager");
    if (mgrCls) {
        id mgr = ((id (*)(Class, SEL))objc_msgSend)(mgrCls, @selector(sharedInstance));
        if (mgr && [mgr respondsToSelector:@selector(isUILocked)]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(isUILocked));
        }
    }
    return NO;
}

static void FDLLockDevice(void) {
    // 主路径：模拟锁屏键按下（连同背光一起熄灭）。
    Class sbCls = objc_getClass("SpringBoard");
    if (sbCls) {
        id sb = ((id (*)(Class, SEL))objc_msgSend)(sbCls, @selector(sharedApplication));
        if (sb && [sb respondsToSelector:@selector(_simulateLockButtonPress)]) {
            ((void (*)(id, SEL))objc_msgSend)(sb, @selector(_simulateLockButtonPress));
            return;
        }
    }
    // 回退：锁 UI（不保证熄灭背光）。
    Class mgrCls = objc_getClass("SBLockScreenManager");
    if (mgrCls) {
        id mgr = ((id (*)(Class, SEL))objc_msgSend)(mgrCls, @selector(sharedInstance));
        if (mgr && [mgr respondsToSelector:@selector(lockUIFromSource:withOptions:)]) {
            ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(
                mgr, @selector(lockUIFromSource:withOptions:), 0, nil);
            return;
        }
    }
}

#pragma mark - 姿态判定

static FDLMotionType FDLClassify(CMDeviceMotion *motion) {
    double x = motion.gravity.x;
    double y = motion.gravity.y;
    double z = motion.gravity.z;

    if (fabs(y) <= FDL_SIDE_TOLERANCE && z <= -FDL_GRAVITY_THRESHOLD) return FDLMotionFaceUp;
    if (fabs(y) <= FDL_SIDE_TOLERANCE && z >=  FDL_GRAVITY_THRESHOLD) return FDLMotionFaceDown;
    if (fabs(x) < 0.45 && y < -0.45 && y > -1.0 && z <= 0.0 && z > -0.6) return FDLMotionPortrait;
    return FDLMotionOther;
}

static void FDLHandleMotion(CMDeviceMotion *motion) {
    if (!motion) return;

    FDLMotionType type = FDLClassify(motion);

    if (type == FDLMotionFaceDown) {
        fdl_downStreak++;
        if (fdl_downStreak >= FDL_DOWN_STREAK_NEEDED &&
            !fdl_lockedThisEpisode && !FDLIsDeviceLocked()) {
            fdl_lockedThisEpisode = YES;
            FDLLockDevice();
        }
    } else {
        // 离开朝下（朝上 / 竖持 / 横持）即复位，允许下一次朝下再次触发。
        fdl_downStreak = 0;
        if (type == FDLMotionFaceUp) fdl_lockedThisEpisode = NO;
    }
}

#pragma mark - 启动

static void FDLStartMotion(void) {
    fdl_motion = [[CMMotionManager alloc] init];
    if (!fdl_motion || !fdl_motion.deviceMotionAvailable) return;

    fdl_motion.deviceMotionUpdateInterval = FDL_MOTION_INTERVAL;
    [fdl_motion startDeviceMotionUpdatesToQueue:[NSOperationQueue mainQueue]
                                     withHandler:^(CMDeviceMotion *motion, NSError *error) {
        FDLHandleMotion(motion);
    }];
}

__attribute__((constructor)) static void FDLInstall(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        FDLStartMotion();

        // 载入标记：确认 dylib 真的被注入（Filza 可见对应偏好文件）。
        NSUserDefaults *marker = [[NSUserDefaults alloc] initWithSuiteName:@"com.facedowntolock"];
        [marker setObject:[NSDate date] forKey:@"loadedAt"];
        [marker setObject:@"1.0.0" forKey:@"version"];
        [marker synchronize];
    });
}
