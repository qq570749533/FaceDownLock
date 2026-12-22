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
static const NSTimeInterval FDL_RELOCK_COOLDOWN = 6.0;  // 锁屏后冷却窗：窗内不再挂锁，防息屏/亮屏振荡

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
static NSTimeInterval fdl_lastLockTime = 0;   // 最近一次成功锁屏时间，用于冷却窗节流

#pragma mark - 私有接口（运行时解析，不依赖私有头文件）

// 固定私有类指针缓存：运动回调高频判定，避免每帧重复字符串类查找。
static Class FDLSpringBoardClass(void) {
    static Class cls;
    if (!cls) cls = objc_getClass("SpringBoard");
    return cls;
}
static Class FDLLockScreenMgrClass(void) {
    static Class cls;
    if (!cls) cls = objc_getClass("SBLockScreenManager");
    return cls;
}

static BOOL FDLIsDeviceLocked(void) {
    @try {
        Class sbCls = FDLSpringBoardClass();
        if (sbCls) {
            id sb = ((id (*)(Class, SEL))objc_msgSend)(sbCls, @selector(sharedApplication));
            if (sb && [sb respondsToSelector:@selector(isLocked)]) {
                return ((BOOL (*)(id, SEL))objc_msgSend)(sb, @selector(isLocked));
            }
        }
        Class mgrCls = FDLLockScreenMgrClass();
        if (mgrCls) {
            id mgr = ((id (*)(Class, SEL))objc_msgSend)(mgrCls, @selector(sharedInstance));
            if (mgr && [mgr respondsToSelector:@selector(isUILocked)]) {
                return ((BOOL (*)(id, SEL))objc_msgSend)(mgr, @selector(isUILocked));
            }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

static void FDLLockDevice(void) {
    @try {
        // 主路径：模拟锁屏键按下（连同背光一起熄灭）。
        Class sbCls = FDLSpringBoardClass();
        if (sbCls) {
            id sb = ((id (*)(Class, SEL))objc_msgSend)(sbCls, @selector(sharedApplication));
            if (sb && [sb respondsToSelector:@selector(_simulateLockButtonPress)]) {
                ((void (*)(id, SEL))objc_msgSend)(sb, @selector(_simulateLockButtonPress));
                return;
            }
        }
        // 回退：锁 UI（不保证熄灭背光）。
        Class mgrCls = FDLLockScreenMgrClass();
        if (mgrCls) {
            id mgr = ((id (*)(Class, SEL))objc_msgSend)(mgrCls, @selector(sharedInstance));
            if (mgr && [mgr respondsToSelector:@selector(lockUIFromSource:withOptions:)]) {
                ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(
                    mgr, @selector(lockUIFromSource:withOptions:), 0, nil);
            }
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark - 延迟锁调度

static void FDLScheduleLock(void) {
    if (fdl_pendingLock) return;

    fdl_pendingLock = dispatch_block_create(0, ^{
        fdl_pendingLock = nil;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        // 已锁，或仍在锁屏冷却窗内：都不再重复模拟锁屏键，避免息屏/亮屏振荡。
        if (FDLIsDeviceLocked()) return;
        if (fdl_lastLockTime > 0 && now - fdl_lastLockTime < FDL_RELOCK_COOLDOWN) return;
        FDLLockDevice();
        fdl_lockedThisEpisode = YES;
        fdl_downStreak = 0;
        fdl_lastLockTime = now;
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
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        BOOL inCooldown = (fdl_lastLockTime > 0 && now - fdl_lastLockTime < FDL_RELOCK_COOLDOWN);
        if (fdl_downStreak >= FDL_DOWN_STREAK_NEEDED &&
            !fdl_lockedThisEpisode && !inCooldown && !FDLIsDeviceLocked()) {
            FDLScheduleLock();
        }
    } else {
        // 离开朝下即取消待执行的延迟锁，并复位本回合标记：
        // 只要不再处于朝下姿态（含竖立/斜握 Other），就允许下次朝下重新判定，
        // 避免只在 FaceUp 复位导致第二次朝下被永久挡住、需注销才恢复。
        FDLCancelPendingLock();
        fdl_downStreak = 0;
        fdl_lockedThisEpisode = NO;
    }
}

#pragma mark - 启动

static void FDLStartMotion(void) {
    @try {
        fdl_motion = [[CMMotionManager alloc] init];
        if (!fdl_motion || !fdl_motion.deviceMotionAvailable) return;

        fdl_motion.deviceMotionUpdateInterval = FDL_MOTION_INTERVAL;
        [fdl_motion startDeviceMotionUpdatesToQueue:[NSOperationQueue mainQueue]
                                         withHandler:^(CMDeviceMotion *motion, NSError *error) {
            FDLHandleMotion(motion);
        }];
    } @catch (__unused NSException *e) {}
}

__attribute__((constructor)) static void FDLInstall(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        FDLStartMotion();
    });
}
