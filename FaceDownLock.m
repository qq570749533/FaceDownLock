// FaceDownLock —— 屏幕朝下静置 3 秒后自动锁定设备
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide（/var/jb、
// .jbroot）下都能加载。
//
// 检测：CMMotionManager deviceMotion gravity 判定朝下（fabs(y) <= 0.15 && z >= 0.8）。
// 连续 2 帧朝下挂一个 3 秒延迟锁；中途翻起 / 离开朝下即取消，触发时再确认仍未锁才执行。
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
static const NSInteger FDL_DOWN_STREAK_NEEDED = 2;  // 连续 N 帧朝下才挂延迟锁，滤抖动
static const NSTimeInterval FDL_LOCK_DELAY = 3.0;  // 朝下静置多久后锁屏

typedef NS_ENUM(NSInteger, FDLMotionType) {
    FDLMotionOther = 0,
    FDLMotionFaceUp,
    FDLMotionFaceDown,
};

#pragma mark - 状态

static CMMotionManager *fdl_motion;
static NSInteger fdl_downStreak = 0;
static BOOL fdl_lockedThisEpisode = NO;
static dispatch_block_t fdl_pendingLock;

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
        }
    }
}

#pragma mark - 延迟锁调度

static void FDLScheduleLock(void) {
    if (fdl_pendingLock) return;

    fdl_pendingLock = dispatch_block_create(0, ^{
        fdl_pendingLock = nil;
        if (!FDLIsDeviceLocked()) {
            FDLLockDevice();
            fdl_lockedThisEpisode = YES;
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FDL_LOCK_DELAY * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), fdl_pendingLock);
}

static void FDLCancelPendingLock(void) {
    if (fdl_pendingLock) {
        dispatch_block_cancel(fdl_pendingLock);
        fdl_pendingLock = nil;
    }
}

#pragma mark - 姿态判定

static FDLMotionType FDLClassify(CMDeviceMotion *motion) {
    double y = motion.gravity.y;
    double z = motion.gravity.z;

    if (fabs(y) <= FDL_SIDE_TOLERANCE && z >= FDL_GRAVITY_THRESHOLD) return FDLMotionFaceDown;
    if (fabs(y) <= FDL_SIDE_TOLERANCE && z <= -FDL_GRAVITY_THRESHOLD) return FDLMotionFaceUp;
    return FDLMotionOther;
}

static void FDLHandleMotion(CMDeviceMotion *motion) {
    if (!motion) return;

    FDLMotionType type = FDLClassify(motion);

    if (type == FDLMotionFaceDown) {
        fdl_downStreak++;
        if (fdl_downStreak >= FDL_DOWN_STREAK_NEEDED &&
            !fdl_lockedThisEpisode && !FDLIsDeviceLocked()) {
            FDLScheduleLock();
        }
    } else {
        // 离开朝下即取消待执行的延迟锁；转朝上后复位，允许下一次朝下再次触发。
        FDLCancelPendingLock();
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
        [marker setObject:@"1.1.0" forKey:@"version"];
        [marker synchronize];
    });
}
