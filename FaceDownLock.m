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
//
// 线程模型：运动回调在后台串行队列判定；共享状态由 state 串行队列守护；
// 锁屏动作在待执行块内（主线程）下发。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreMotion/CoreMotion.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <notify.h>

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
static NSOperationQueue *fdl_motionQueue;
static dispatch_queue_t fdl_stateQueue;   // 串行队列，守护共享状态与待执行锁块
static NSInteger fdl_downStreak = 0;
static BOOL fdl_lockedThisEpisode = NO;
static dispatch_block_t fdl_pendingLock;
static NSTimeInterval fdl_lastLockTime = 0;   // 最近一次成功锁屏时间，用于冷却窗节流
static BOOL fdl_motionRunning = NO;           // 仅在 stateQueue 上读写
static BOOL fdl_recheckScheduled = NO;        // 暂停复查拍去重，仅 stateQueue
static int fdl_blankedToken = -1;             // hasBlankedScreen notify token，-1=不可用
static volatile int fdl_motionGeneration = 0; // 每次恢复运行递增，handler 据此复位节流状态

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

// sharedApplication 在 SpringBoard 进程内是同一单例，取一次缓存复用，避免每帧重复 msgSend。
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

// 屏幕是否已熄灭（息屏但未必锁定，如自动锁定关闭时按电源键）。
// notify token 注册失败时按未熄灭处理，锁屏判定仍独立生效。
static BOOL FDLIsScreenBlanked(void) {
    if (fdl_blankedToken < 0) return NO;
    uint64_t state = 0;
    return notify_get_state(fdl_blankedToken, &state) == NOTIFY_STATUS_OK && state != 0;
}

static void FDLUpdateMotionState(void);  // 前置声明，定义在启动一节

// 返回是否成功下发锁屏动作；两条私有路径都缺选择器时返回 NO，调用方不记冷却/回合标记。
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

#pragma mark - 延迟锁调度

static void FDLScheduleLock(void) {
    if (fdl_pendingLock) return;

    fdl_pendingLock = dispatch_block_create(0, ^{
        // 待执行块派发到主线程，内部状态更新仍走 state 串行队列，避免与运动回调竞争。
        dispatch_sync(fdl_stateQueue, ^{
            fdl_pendingLock = nil;
            NSTimeInterval now = CFAbsoluteTimeGetCurrent();
            // 已锁，或仍在锁屏冷却窗内：都不再重复模拟锁屏键，避免息屏/亮屏振荡。
            if (FDLIsDeviceLocked()) return;
            if (fdl_lastLockTime > 0 && now - fdl_lastLockTime < FDL_RELOCK_COOLDOWN) return;
            if (!FDLLockDevice()) return;  // 两条路径都失败：不记冷却，允许下次朝下重试
            fdl_lockedThisEpisode = YES;
            fdl_downStreak = 0;
            fdl_lastLockTime = now;
        });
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

    // motion 回调在串行队列上，以下静态量只在此队列访问。
    // 投递节流：只在姿态转换、朝下计数未满、或持续朝下满 1 秒复查时才投递
    // stateQueue，静止/持续朝下时不再 20Hz dispatch_async。
    static FDLMotionType lastType = FDLMotionOther;
    static NSInteger downFrames = 0;
    static NSTimeInterval lastDispatchAt = 0;
    static NSTimeInterval lastLockCheckAt = 0;
    static int lastGeneration = 0;
    if (lastGeneration != fdl_motionGeneration) {
        lastGeneration = fdl_motionGeneration;
        lastType = FDLMotionOther;
        downFrames = 0;
        lastDispatchAt = 0;
    }

    FDLMotionType type = FDLClassify(motion);
    NSTimeInterval now = CFAbsoluteTimeGetCurrent();

    // 1Hz 锁屏/息屏复查：通知万一没送达，也能在一秒内停掉 motion 省电。
    if (now - lastLockCheckAt >= 1.0) {
        lastLockCheckAt = now;
        if (FDLIsDeviceLocked() || FDLIsScreenBlanked()) {
            dispatch_async(fdl_stateQueue, ^{ FDLUpdateMotionState(); });
            lastType = type;
            return;
        }
    }

    BOOL shouldDispatch = NO;
    if (type == FDLMotionFaceDown) {
        downFrames++;
        if (lastType != FDLMotionFaceDown || downFrames <= FDL_DOWN_STREAK_NEEDED ||
            now - lastDispatchAt >= 1.0) {
            shouldDispatch = YES;
        }
    } else {
        if (lastType == FDLMotionFaceDown) shouldDispatch = YES;  // 离开朝下：取消待锁
        downFrames = 0;
    }
    lastType = type;
    if (!shouldDispatch) return;
    lastDispatchAt = now;

    dispatch_async(fdl_stateQueue, ^{
        if (type == FDLMotionFaceDown) {
            // 节流后每投递一次代表至少一帧朝下；计数按投递次数累计，
            // 首两帧逐帧投递，语义与逐帧计数一致。
            fdl_downStreak++;
            NSTimeInterval t = CFAbsoluteTimeGetCurrent();
            BOOL inCooldown = (fdl_lastLockTime > 0 && t - fdl_lastLockTime < FDL_RELOCK_COOLDOWN);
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
    });
}

#pragma mark - 启动

// 锁屏/息屏时暂停 deviceMotion（20Hz 常驻含锁屏是主要功耗来源），亮屏解锁恢复。
// 恢复触发三路冗余：Darwin 通知（lockstate/hasBlankedScreen）、受保护数据可用通知、
// 暂停期间每 5 秒低频复查兜底（通知在 SpringBoard 内万一不送达也不会永久停摆；
// 5 秒一次 isLocked 查询与 20Hz motion 相比可忽略）。状态恢复：暂停时取消待锁并
// 复位 streak/回合标记，冷却时间保留；恢复后需重新连续朝下才挂锁，不会误锁。
static void FDLUpdateMotionState(void) {
    // 仅在 stateQueue 调用。
    @try {
        if (!fdl_motion || !fdl_motion.deviceMotionAvailable) return;
        BOOL shouldRun = !FDLIsDeviceLocked() && !FDLIsScreenBlanked();
        if (shouldRun && !fdl_motionRunning) {
            fdl_downStreak = 0;
            fdl_lockedThisEpisode = NO;
            [fdl_motion startDeviceMotionUpdatesToQueue:fdl_motionQueue
                                             withHandler:^(CMDeviceMotion *motion, NSError *error) {
                FDLHandleMotion(motion);
            }];
            fdl_motionRunning = YES;
            fdl_motionGeneration++;
        } else if (!shouldRun) {
            if (fdl_motionRunning) {
                [fdl_motion stopDeviceMotionUpdates];
                fdl_motionRunning = NO;
                FDLCancelPendingLock();
                fdl_downStreak = 0;
                fdl_lockedThisEpisode = NO;
            }
            // 暂停期间低频复查，直到恢复运行为止；含开机即锁屏的情形。
            // 去重标志保证同时只有一拍在途，通知多次触发不叠加。
            if (!fdl_recheckScheduled) {
                fdl_recheckScheduled = YES;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                               fdl_stateQueue, ^{
                    fdl_recheckScheduled = NO;
                    if (!fdl_motionRunning) FDLUpdateMotionState();
                });
            }
        }
    } @catch (__unused NSException *e) {}
}

static void FDLRequestMotionStateUpdate(void) {
    dispatch_async(fdl_stateQueue, ^{ FDLUpdateMotionState(); });
}

static void FDLStartMotion(void) {
    @try {
        fdl_motion = [[CMMotionManager alloc] init];
        if (!fdl_motion || !fdl_motion.deviceMotionAvailable) return;

        fdl_motion.deviceMotionUpdateInterval = FDL_MOTION_INTERVAL;
        fdl_motionQueue = [[NSOperationQueue alloc] init];
        fdl_motionQueue.maxConcurrentOperationCount = 1;
        fdl_motionQueue.name = @"com.facedowntolock.motion";

        // 息屏状态 token + 锁屏/息屏变化通知
        notify_register_check("com.apple.springboard.hasBlankedScreen", &fdl_blankedToken);
        int token = 0;
        notify_register_dispatch("com.apple.springboard.lockstate", &token,
                                 dispatch_get_main_queue(), ^(int t) {
            FDLRequestMotionStateUpdate();
        });
        notify_register_dispatch("com.apple.springboard.hasBlankedScreen", &token,
                                 dispatch_get_main_queue(), ^(int t) {
            FDLRequestMotionStateUpdate();
        });
        // 解锁后受保护数据变为可用，作为恢复的另一路信号。
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationProtectedDataDidBecomeAvailable
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) { FDLRequestMotionStateUpdate(); }];
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationProtectedDataWillBecomeUnavailable
                        object:nil queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) { FDLRequestMotionStateUpdate(); }];

        FDLRequestMotionStateUpdate();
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
