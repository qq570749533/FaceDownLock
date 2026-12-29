// FaceDownLock —— 屏幕朝下静置 3 秒后自动锁定设备
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide（/var/jb、
// .jbroot）下都能加载。
//
// 检测：CMMotionManager deviceMotion gravity 判定朝下（fabs(y) <= 0.15 && z >= 0.8），
// 且须静止（rotationRate / userAcceleration 均低于门限，走路/乘车朝下不算静置）。
// 连续 2 帧朝下静止挂一个 3 秒延迟锁；中途翻起 / 离开朝下 / 移动即取消，
// 触发时再确认仍朝下且未锁才执行。
// 锁屏：SpringBoard sharedApplication -> _simulateLockButtonPress（私有头
// SpringBoard.h 已确认）；缺选择器时回退 SBLockScreenManager lockUIFromSource:withOptions:。
//
// 线程模型：运动回调在后台串行队列做本地 streak 计数，只在姿态类别变化时
// 投递 state 串行队列；state 队列只做判定，锁屏动作 hop 回主线程下发。
// 功耗：采样 5Hz（3 秒延迟判定足够）；锁屏/息屏时暂停采样，解锁后恢复
// （暂停期间主线程 2 秒一拍复查是否已解锁，不依赖通知名是否准确）。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 常量

static const double FDL_GRAVITY_THRESHOLD = 0.8;   // |z| 主导，设备接近水平
static const double FDL_SIDE_TOLERANCE    = 0.15;  // |y| 容差
static const NSTimeInterval FDL_MOTION_INTERVAL = 1.0 / 5.0;  // 5Hz：原 20Hz 常驻过频
static const NSInteger FDL_DOWN_STREAK_NEEDED = 2;  // 连续 N 帧朝下才挂延迟锁，滤抖动
static const NSTimeInterval FDL_LOCK_DELAY = 3.0;  // 朝下静置多久后锁屏
static const NSTimeInterval FDL_RELOCK_COOLDOWN = 6.0;  // 锁屏后冷却窗：窗内不再挂锁，防息屏/亮屏振荡
static const NSTimeInterval FDL_LOCKED_CHECK_INTERVAL = 1.0;  // 锁屏状态复查节流
// 静止门限（取宽松值防误杀静置）：角速度模长 rad/s、用户加速度模长 g。
// 走路摆动/乘车颠簸通常远超此值；桌面静置远低于此值。
static const double FDL_STILL_ROTATION_MAX = 0.25;
static const double FDL_STILL_ACCEL_MAX    = 0.08;

typedef NS_ENUM(NSInteger, FDLMotionType) {
    FDLMotionOther = 0,
    FDLMotionFaceUp,
    FDLMotionFaceDown,
};

#pragma mark - 状态

static CMMotionManager *fdl_motion;
static NSOperationQueue *fdl_motionQueue;
static dispatch_queue_t fdl_stateQueue;   // 串行队列，守护共享状态与待执行锁块
static FDLMotionType fdl_lastType = FDLMotionOther;  // state 队列守护，触发时复核姿态
static BOOL fdl_lockedThisEpisode = NO;
static dispatch_block_t fdl_pendingLock;
static NSTimeInterval fdl_lastLockTime = 0;   // 最近一次成功锁屏时间，用于冷却窗节流
static BOOL fdl_motionRunning = NO;           // 主线程守护：采样是否在跑

#pragma mark - 私有接口（运行时解析，不依赖私有头文件）

// 固定私有类指针缓存：避免重复字符串类查找。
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

// sharedApplication 在 SpringBoard 进程内是同一单例，取一次缓存复用。
static id FDLSpringBoardInstance(void) {
    static id sb;
    if (!sb) {
        Class cls = FDLSpringBoardClass();
        if (cls) {
            sb = ((id (*)(Class, SEL))objc_msgSend)(cls, @selector(sharedApplication));
        }
    }
    return sb;
}

static BOOL FDLIsDeviceLocked(void) {
    @try {
        id sb = FDLSpringBoardInstance();
        if (sb && [sb respondsToSelector:@selector(isLocked)]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(sb, @selector(isLocked));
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

// 返回是否成功下发锁屏动作；两条私有路径都缺选择器时返回 NO，调用方不记冷却/回合标记。
// 只在主线程调用（私有 SpringBoard 调用离主线程是未定义行为）。
static BOOL FDLLockDevice(void) {
    @try {
        // 主路径：模拟锁屏键按下（连同背光一起熄灭）。
        id sb = FDLSpringBoardInstance();
        if (sb && [sb respondsToSelector:@selector(_simulateLockButtonPress)]) {
            ((void (*)(id, SEL))objc_msgSend)(sb, @selector(_simulateLockButtonPress));
            return YES;
        }
        // 回退：锁 UI（不保证熄灭背光）。
        Class mgrCls = FDLLockScreenMgrClass();
        if (mgrCls) {
            id mgr = ((id (*)(Class, SEL))objc_msgSend)(mgrCls, @selector(sharedInstance));
            if (mgr && [mgr respondsToSelector:@selector(lockUIFromSource:withOptions:)]) {
                ((void (*)(id, SEL, NSUInteger, id))objc_msgSend)(
                    mgr, @selector(lockUIFromSource:withOptions:), 0, nil);
                return YES;
            }
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

#pragma mark - 采样启停（主线程）

static void FDLHandleMotion(CMDeviceMotion *motion);

static void FDLStartMotionLocked(void) {
    if (fdl_motionRunning || !fdl_motion) return;
    if (!fdl_motion.deviceMotionAvailable) return;
    fdl_motionRunning = YES;
    [fdl_motion startDeviceMotionUpdatesToQueue:fdl_motionQueue
                                     withHandler:^(CMDeviceMotion *motion, NSError *error) {
        FDLHandleMotion(motion);
    }];
}

static void FDLStopMotionLocked(void) {
    if (!fdl_motionRunning) return;
    fdl_motionRunning = NO;
    [fdl_motion stopDeviceMotionUpdates];
}

// 锁屏暂停后 2 秒一拍复查：已解锁就恢复采样，仍锁着就再等一拍。
// 不依赖 Darwin 通知名，通知失效也不会让功能永久停摆。
static void FDLScheduleResumeCheck(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (fdl_motionRunning) return;
        if (FDLIsDeviceLocked()) {
            FDLScheduleResumeCheck();
        } else {
            FDLStartMotionLocked();
        }
    });
}

static void FDLPauseMotionForLock(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!fdl_motionRunning) return;
        FDLStopMotionLocked();
        FDLScheduleResumeCheck();
    });
}

#pragma mark - 延迟锁调度（state 队列判定，主线程执行）

// state 队列内调用：条件满足才挂延迟锁；冷却窗内则在窗后复查一次
// （仍朝下才挂），避免「进入朝下时正冷却、之后一直朝下却永不挂锁」。
static void FDLScheduleLock(void);
static void FDLTryScheduleLock(void) {
    if (fdl_pendingLock || fdl_lockedThisEpisode) return;
    if (fdl_lastType != FDLMotionFaceDown) return;
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (fdl_lastLockTime > 0 && now - fdl_lastLockTime < FDL_RELOCK_COOLDOWN) {
        NSTimeInterval wait = FDL_RELOCK_COOLDOWN - (now - fdl_lastLockTime) + 0.1;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                       fdl_stateQueue, ^{ FDLTryScheduleLock(); });
        return;
    }
    if (FDLIsDeviceLocked()) return;
    FDLScheduleLock();
}

static void FDLScheduleLock(void) {
    if (fdl_pendingLock) return;

    fdl_pendingLock = dispatch_block_create(0, ^{
        // 待执行块在主线程：先在 state 队列做判定（复核仍朝下、未锁、冷却），
        // 判定通过后锁屏动作在本线程（主线程）下发，不再 dispatch_sync 进
        // state 队列执行私有调用。
        __block BOOL shouldLock = NO;
        dispatch_sync(fdl_stateQueue, ^{
            fdl_pendingLock = nil;
            if (fdl_lastType != FDLMotionFaceDown) return;  // 已翻起，竞态下不误锁
            NSTimeInterval now = CFAbsoluteTimeGetCurrent();
            if (fdl_lastLockTime > 0 && now - fdl_lastLockTime < FDL_RELOCK_COOLDOWN) return;
            if (FDLIsDeviceLocked()) return;
            shouldLock = YES;
        });
        if (!shouldLock) return;
        if (!FDLLockDevice()) return;  // 两条路径都失败：不记冷却，允许下次朝下重试
        NSTimeInterval lockedAt = CFAbsoluteTimeGetCurrent();
        dispatch_async(fdl_stateQueue, ^{
            fdl_lockedThisEpisode = YES;
            fdl_lastLockTime = lockedAt;
        });
        FDLPauseMotionForLock();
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

// 静止判定：只看 gravity 时走路/乘车屏幕朝下保持 3 秒也会误锁，
// 故朝下还须角速度与用户加速度都低（真静置），移动中一律按 Other 处理，
// 从而走既有「离开朝下」路径取消待执行锁、静止后重新计数。
static BOOL FDLIsStill(CMDeviceMotion *motion) {
    CMRotationRate r = motion.rotationRate;
    CMAcceleration a = motion.userAcceleration;
    double rot = sqrt(r.x * r.x + r.y * r.y + r.z * r.z);
    double acc = sqrt(a.x * a.x + a.y * a.y + a.z * a.z);
    return rot <= FDL_STILL_ROTATION_MAX && acc <= FDL_STILL_ACCEL_MAX;
}

static FDLMotionType FDLClassify(CMDeviceMotion *motion) {
    double y = motion.gravity.y;
    double z = motion.gravity.z;

    if (fabs(y) <= FDL_SIDE_TOLERANCE && z >= FDL_GRAVITY_THRESHOLD && FDLIsStill(motion))
        return FDLMotionFaceDown;
    if (fabs(y) <= FDL_SIDE_TOLERANCE && z <= -FDL_GRAVITY_THRESHOLD) return FDLMotionFaceUp;
    return FDLMotionOther;
}

// 运动队列（串行）本地计数：只在姿态类别变化时投递 state 队列，
// 静止朝下/竖握期间每帧零投递、零 block 分配。
static void FDLHandleMotion(CMDeviceMotion *motion) {
    if (!motion) return;

    static FDLMotionType localLastType = FDLMotionOther;
    static NSInteger localDownStreak = 0;
    static BOOL localDownReported = NO;
    static NSTimeInterval localLastLockedCheck = 0;

    FDLMotionType type = FDLClassify(motion);

    // 锁屏/息屏暂停采样：1 秒节流复查一次锁屏状态（原每帧查）。
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (now - localLastLockedCheck >= FDL_LOCKED_CHECK_INTERVAL) {
        localLastLockedCheck = now;
        if (FDLIsDeviceLocked()) {
            localLastType = FDLMotionOther;
            localDownStreak = 0;
            localDownReported = NO;
            dispatch_async(fdl_stateQueue, ^{
                fdl_lastType = FDLMotionOther;
                FDLCancelPendingLock();
                fdl_lockedThisEpisode = NO;
            });
            FDLPauseMotionForLock();
            return;
        }
    }

    if (type == FDLMotionFaceDown) {
        localDownStreak++;
        if (localDownStreak >= FDL_DOWN_STREAK_NEEDED && !localDownReported) {
            localDownReported = YES;
            localLastType = type;
            dispatch_async(fdl_stateQueue, ^{
                fdl_lastType = FDLMotionFaceDown;
                FDLTryScheduleLock();
            });
        }
    } else if (localLastType != type || localDownReported) {
        // 离开朝下即取消待执行的延迟锁，并复位本回合标记：
        // 只要不再处于朝下姿态（含竖立/斜握 Other），就允许下次朝下重新判定，
        // 避免只在 FaceUp 复位导致第二次朝下被永久挡住、需注销才恢复。
        localLastType = type;
        localDownStreak = 0;
        localDownReported = NO;
        dispatch_async(fdl_stateQueue, ^{
            fdl_lastType = type;
            FDLCancelPendingLock();
            fdl_lockedThisEpisode = NO;
        });
    } else {
        localDownStreak = 0;
    }
}

#pragma mark - 启动

static void FDLStartMotion(void) {
    @try {
        fdl_motion = [[CMMotionManager alloc] init];
        if (!fdl_motion || !fdl_motion.deviceMotionAvailable) return;

        fdl_motion.deviceMotionUpdateInterval = FDL_MOTION_INTERVAL;
        fdl_motionQueue = [[NSOperationQueue alloc] init];
        fdl_motionQueue.maxConcurrentOperationCount = 1;
        fdl_motionQueue.name = @"com.facedowntolock.motion";
        if (FDLIsDeviceLocked()) {
            FDLScheduleResumeCheck();
        } else {
            FDLStartMotionLocked();
        }
    } @catch (__unused NSException *e) {}
}

__attribute__((constructor)) static void FDLInstall(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fdl_stateQueue = dispatch_queue_create("com.facedowntolock.state", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        FDLStartMotion();
    });
}
