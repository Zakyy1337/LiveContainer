//
//  EnvProfileMotion.m
//  LiveContainer
//
//  Physically coherent per-container CoreMotion hand-held synthesis & tremor.
//  Activated ONLY in guest app processes via EnvProfileMotionHooksInit().
//

@import Foundation;
@import CoreMotion;
@import ObjectiveC;
#include <math.h>
#include <stdlib.h>

// MARK: - Per-Container Motion State (immutable after init)

static BOOL gMotionEnabled = NO;
static double gMotionT0 = 0.0;
static double gMotionAmp = 1.0;
static double gBasePitchRad = 0.78;  // ~45 deg upright
static double gBaseRollRad = 0.0;
static double gBaseYawRad = 0.0;

static double gFreqLow1 = 0.23;
static double gFreqLow2 = 0.37;
static double gFreqTremor1 = 9.2;
static double gFreqTremor2 = 10.6;
static double gBurstPeriod = 7.5;
static double gPhase[6] = {0};

static const void *kAttitudeTimestampKey = &kAttitudeTimestampKey;
static const void *kAttitudeStaticKey = &kAttitudeStaticKey;

typedef struct {
    double pitch;
    double roll;
    double yaw;
    CMRotationRate rotationRate;
    CMAcceleration gravity;
    CMAcceleration userAcceleration;
    CMAcceleration totalAcceleration;
    CMQuaternion quaternion;
    CMRotationMatrix rotationMatrix;
} EnvMotionSample;

static void env_swizzle_inst(Class cls, SEL origSel, SEL swizSel) {
    if (!cls) return;
    Method m1 = class_getInstanceMethod(cls, origSel);
    Method m2 = class_getInstanceMethod(cls, swizSel);
    if (m1 && m2) {
        method_exchangeImplementations(m1, m2);
    }
}

static void env_eval_angles(double t, double *outPitch, double *outRoll, double *outYaw, double *outBurstDeriv) {
    double w1 = 2.0 * M_PI * gFreqLow1;
    double w2 = 2.0 * M_PI * gFreqLow2;
    double wT1 = 2.0 * M_PI * gFreqTremor1;
    double wT2 = 2.0 * M_PI * gFreqTremor2;

    double phaseInPeriod = fmod(fabs(t) + gPhase[0], gBurstPeriod);
    double u = (phaseInPeriod - 2.0) / 0.45;
    double burst = exp(-(u * u));
    double burstDeriv = burst * (-2.0 * u / 0.45);

    double pitch = gBasePitchRad + gMotionAmp * (
        0.042 * sin(w1 * t + gPhase[0]) +
        0.024 * sin(w2 * t + gPhase[1]) +
        0.0038 * sin(wT1 * t + gPhase[2]) +
        0.065 * burst
    );
    double roll = gBaseRollRad + gMotionAmp * (
        0.032 * cos(w1 * 0.83 * t + gPhase[3]) +
        0.018 * sin(w2 * 1.17 * t + gPhase[4]) +
        0.0032 * sin(wT2 * t + gPhase[5]) +
        0.042 * burst
    );
    double yaw = gBaseYawRad + gMotionAmp * (
        0.028 * sin(w1 * 0.61 * t + gPhase[2]) +
        0.0024 * cos(wT1 * 0.91 * t + gPhase[4])
    );

    *outPitch = pitch;
    *outRoll = roll;
    *outYaw = yaw;
    if (outBurstDeriv) *outBurstDeriv = burstDeriv;
}

static EnvMotionSample env_synthesize_sample(NSTimeInterval sampleTimestamp) {
    double t = (sampleTimestamp > 0.0) ? sampleTimestamp : (CFAbsoluteTimeGetCurrent() - gMotionT0);
    double pitch = 0.0, roll = 0.0, yaw = 0.0, burstDeriv = 0.0;
    env_eval_angles(t, &pitch, &roll, &yaw, &burstDeriv);

    const double dt = 0.005;
    double pPlus, rPlus, yPlus, pMinus, rMinus, yMinus;
    env_eval_angles(t + dt, &pPlus, &rPlus, &yPlus, NULL);
    env_eval_angles(t - dt, &pMinus, &rMinus, &yMinus, NULL);

    EnvMotionSample s;
    s.pitch = pitch;
    s.roll = roll;
    s.yaw = yaw;

    // Physically coherent angular velocity (rad/s)
    s.rotationRate.x = (pPlus - pMinus) / (2.0 * dt);
    s.rotationRate.y = (rPlus - rMinus) / (2.0 * dt);
    s.rotationRate.z = (yPlus - yMinus) / (2.0 * dt);

    // Unit gravity vector in portrait hand-held frame
    double cp = cos(pitch), sp = sin(pitch);
    double cr = cos(roll), sr = sin(roll);
    s.gravity.x = sr * cp;
    s.gravity.y = -sp;
    s.gravity.z = -cr * cp;

    // Small physiological tremor & micro-sway user acceleration (in G)
    double w1 = 2.0 * M_PI * gFreqLow1;
    double w2 = 2.0 * M_PI * gFreqLow2;
    double wT1 = 2.0 * M_PI * gFreqTremor1;
    double wT2 = 2.0 * M_PI * gFreqTremor2;
    double bd = fmax(-1.0, fmin(1.0, burstDeriv * 0.25));

    s.userAcceleration.x = gMotionAmp * (0.007 * sin(wT1 * t + gPhase[1]) + 0.004 * sin(w1 * t + gPhase[3]) + 0.012 * bd);
    s.userAcceleration.y = gMotionAmp * (0.009 * cos(wT2 * t + gPhase[2]) + 0.005 * cos(w2 * t + gPhase[0]) + 0.015 * bd);
    s.userAcceleration.z = gMotionAmp * (0.008 * sin(wT1 * 1.07 * t + gPhase[5]) + 0.004 * sin(w2 * 0.9 * t + gPhase[4]));

    s.totalAcceleration.x = s.gravity.x + s.userAcceleration.x;
    s.totalAcceleration.y = s.gravity.y + s.userAcceleration.y;
    s.totalAcceleration.z = s.gravity.z + s.userAcceleration.z;

    // Coherent quaternion (Z-X-Y / Euler) & 3x3 rotation matrix
    double cy = cos(yaw * 0.5), sy = sin(yaw * 0.5);
    double cph = cos(pitch * 0.5), sph = sin(pitch * 0.5);
    double crh = cos(roll * 0.5), srh = sin(roll * 0.5);

    double qw = crh * cph * cy + srh * sph * sy;
    double qx = crh * sph * cy + srh * cph * sy;
    double qy = srh * cph * cy - crh * sph * sy;
    double qz = crh * cph * sy - srh * sph * cy;

    s.quaternion.w = qw;
    s.quaternion.x = qx;
    s.quaternion.y = qy;
    s.quaternion.z = qz;

    s.rotationMatrix.m11 = 1.0 - 2.0 * (qy * qy + qz * qz);
    s.rotationMatrix.m12 = 2.0 * (qx * qy - qz * qw);
    s.rotationMatrix.m13 = 2.0 * (qx * qz + qy * qw);
    s.rotationMatrix.m21 = 2.0 * (qx * qy + qz * qw);
    s.rotationMatrix.m22 = 1.0 - 2.0 * (qx * qx + qz * qz);
    s.rotationMatrix.m23 = 2.0 * (qy * qz - qx * qw);
    s.rotationMatrix.m31 = 2.0 * (qx * qz - qy * qw);
    s.rotationMatrix.m32 = 2.0 * (qy * qz + qx * qw);
    s.rotationMatrix.m33 = 1.0 - 2.0 * (qx * qx + qy * qy);

    return s;
}

static BOOL env_is_flat_on_table(CMAcceleration g) {
    return (fabs(g.z) > 0.85 && fabs(g.x) < 0.25 && fabs(g.y) < 0.25);
}

// MARK: - CoreMotion Data Class Hooks (covers both pull & push APIs)

@implementation CMAccelerometerData (HuntXEnvMotion)

- (CMAcceleration)huntx_env_acceleration {
    CMAcceleration real = [self huntx_env_acceleration];
    if (!gMotionEnabled) return real;
    EnvMotionSample s = env_synthesize_sample(self.timestamp);
    if (env_is_flat_on_table(real)) {
        return s.totalAcceleration;
    }
    real.x += s.userAcceleration.x * 0.5;
    real.y += s.userAcceleration.y * 0.5;
    real.z += s.userAcceleration.z * 0.5;
    return real;
}

@end

@implementation CMGyroData (HuntXEnvMotion)

- (CMRotationRate)huntx_env_rotationRate {
    CMRotationRate real = [self huntx_env_rotationRate];
    if (!gMotionEnabled) return real;
    EnvMotionSample s = env_synthesize_sample(self.timestamp);
    if (fabs(real.x) < 0.03 && fabs(real.y) < 0.03 && fabs(real.z) < 0.03) {
        return s.rotationRate;
    }
    real.x += s.rotationRate.x * 0.35;
    real.y += s.rotationRate.y * 0.35;
    real.z += s.rotationRate.z * 0.35;
    return real;
}

@end

@implementation CMDeviceMotion (HuntXEnvMotion)

- (CMAcceleration)huntx_env_gravity {
    CMAcceleration real = [self huntx_env_gravity];
    if (!gMotionEnabled) return real;
    if (env_is_flat_on_table(real)) {
        EnvMotionSample s = env_synthesize_sample(self.timestamp);
        return s.gravity;
    }
    return real;
}

- (CMAcceleration)huntx_env_userAcceleration {
    CMAcceleration real = [self huntx_env_userAcceleration];
    if (!gMotionEnabled) return real;
    CMAcceleration realG = [self huntx_env_gravity];
    EnvMotionSample s = env_synthesize_sample(self.timestamp);
    if (env_is_flat_on_table(realG)) {
        return s.userAcceleration;
    }
    real.x += s.userAcceleration.x * 0.5;
    real.y += s.userAcceleration.y * 0.5;
    real.z += s.userAcceleration.z * 0.5;
    return real;
}

- (CMRotationRate)huntx_env_dm_rotationRate {
    CMRotationRate real = [self huntx_env_dm_rotationRate];
    if (!gMotionEnabled) return real;
    CMAcceleration realG = [self huntx_env_gravity];
    EnvMotionSample s = env_synthesize_sample(self.timestamp);
    if (env_is_flat_on_table(realG) || (fabs(real.x) < 0.03 && fabs(real.y) < 0.03 && fabs(real.z) < 0.03)) {
        return s.rotationRate;
    }
    real.x += s.rotationRate.x * 0.35;
    real.y += s.rotationRate.y * 0.35;
    real.z += s.rotationRate.z * 0.35;
    return real;
}

- (CMAttitude *)huntx_env_attitude {
    CMAttitude *att = [self huntx_env_attitude];
    if (gMotionEnabled && att) {
        CMAcceleration realG = [self huntx_env_gravity];
        BOOL isStatic = env_is_flat_on_table(realG);
        objc_setAssociatedObject(att, kAttitudeTimestampKey, @(self.timestamp), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(att, kAttitudeStaticKey, @(isStatic), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return att;
}

@end

@implementation CMAttitude (HuntXEnvMotion)

- (BOOL)huntx_env_shouldSynthesizeWithTimestamp:(NSTimeInterval *)outTS {
    if (!gMotionEnabled) return NO;
    NSNumber *isStatic = objc_getAssociatedObject(self, kAttitudeStaticKey);
    if (!isStatic || !isStatic.boolValue) return NO;
    NSNumber *ts = objc_getAssociatedObject(self, kAttitudeTimestampKey);
    if (outTS) *outTS = ts ? ts.doubleValue : 0.0;
    return YES;
}

- (double)huntx_env_pitch {
    NSTimeInterval ts = 0.0;
    if ([self huntx_env_shouldSynthesizeWithTimestamp:&ts]) {
        return env_synthesize_sample(ts).pitch;
    }
    return [self huntx_env_pitch];
}

- (double)huntx_env_roll {
    NSTimeInterval ts = 0.0;
    if ([self huntx_env_shouldSynthesizeWithTimestamp:&ts]) {
        return env_synthesize_sample(ts).roll;
    }
    return [self huntx_env_roll];
}

- (double)huntx_env_yaw {
    NSTimeInterval ts = 0.0;
    if ([self huntx_env_shouldSynthesizeWithTimestamp:&ts]) {
        return env_synthesize_sample(ts).yaw;
    }
    return [self huntx_env_yaw];
}

- (CMQuaternion)huntx_env_quaternion {
    NSTimeInterval ts = 0.0;
    if ([self huntx_env_shouldSynthesizeWithTimestamp:&ts]) {
        return env_synthesize_sample(ts).quaternion;
    }
    return [self huntx_env_quaternion];
}

- (CMRotationMatrix)huntx_env_rotationMatrix {
    NSTimeInterval ts = 0.0;
    if ([self huntx_env_shouldSynthesizeWithTimestamp:&ts]) {
        return env_synthesize_sample(ts).rotationMatrix;
    }
    return [self huntx_env_rotationMatrix];
}

@end

@implementation CMMagnetometerData (HuntXEnvMotion)

- (CMMagneticField)huntx_env_magneticField {
    CMMagneticField real = [self huntx_env_magneticField];
    if (!gMotionEnabled) return real;
    double t = (self.timestamp > 0.0) ? self.timestamp : (CFAbsoluteTimeGetCurrent() - gMotionT0);
    double w1 = 2.0 * M_PI * gFreqLow1;
    real.x += gMotionAmp * 0.65 * sin(w1 * t + gPhase[0]);
    real.y += gMotionAmp * 0.55 * cos(w1 * 0.8 * t + gPhase[2]);
    real.z += gMotionAmp * 0.60 * sin(w1 * 1.1 * t + gPhase[4]);
    return real;
}

@end

// MARK: - CMMotionManager Push Wrapper Hooks (ensure callbacks always flow through hooked objects)

@implementation CMMotionManager (HuntXEnvMotion)

- (void)huntx_env_startAccelerometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMAccelerometerHandler)handler {
    if (!gMotionEnabled || !handler) {
        [self huntx_env_startAccelerometerUpdatesToQueue:queue withHandler:handler];
        return;
    }
    CMAccelerometerHandler wrapped = ^(CMAccelerometerData * _Nullable data, NSError * _Nullable error) {
        handler(data, error);
    };
    [self huntx_env_startAccelerometerUpdatesToQueue:queue withHandler:wrapped];
}

- (void)huntx_env_startGyroUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMGyroHandler)handler {
    if (!gMotionEnabled || !handler) {
        [self huntx_env_startGyroUpdatesToQueue:queue withHandler:handler];
        return;
    }
    CMGyroHandler wrapped = ^(CMGyroData * _Nullable data, NSError * _Nullable error) {
        handler(data, error);
    };
    [self huntx_env_startGyroUpdatesToQueue:queue withHandler:wrapped];
}

- (void)huntx_env_startDeviceMotionUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMDeviceMotionHandler)handler {
    if (!gMotionEnabled || !handler) {
        [self huntx_env_startDeviceMotionUpdatesToQueue:queue withHandler:handler];
        return;
    }
    CMDeviceMotionHandler wrapped = ^(CMDeviceMotion * _Nullable motion, NSError * _Nullable error) {
        handler(motion, error);
    };
    [self huntx_env_startDeviceMotionUpdatesToQueue:queue withHandler:wrapped];
}

- (void)huntx_env_startDeviceMotionUpdatesUsingReferenceFrame:(CMAttitudeReferenceFrame)referenceFrame toQueue:(NSOperationQueue *)queue withHandler:(CMDeviceMotionHandler)handler {
    if (!gMotionEnabled || !handler) {
        [self huntx_env_startDeviceMotionUpdatesUsingReferenceFrame:referenceFrame toQueue:queue withHandler:handler];
        return;
    }
    CMDeviceMotionHandler wrapped = ^(CMDeviceMotion * _Nullable motion, NSError * _Nullable error) {
        handler(motion, error);
    };
    [self huntx_env_startDeviceMotionUpdatesUsingReferenceFrame:referenceFrame toQueue:queue withHandler:wrapped];
}

- (void)huntx_env_startMagnetometerUpdatesToQueue:(NSOperationQueue *)queue withHandler:(CMMagnetometerHandler)handler {
    if (!gMotionEnabled || !handler) {
        [self huntx_env_startMagnetometerUpdatesToQueue:queue withHandler:handler];
        return;
    }
    CMMagnetometerHandler wrapped = ^(CMMagnetometerData * _Nullable data, NSError * _Nullable error) {
        handler(data, error);
    };
    [self huntx_env_startMagnetometerUpdatesToQueue:queue withHandler:wrapped];
}

@end

// MARK: - Init Entry Point

static double env_seeded_unit(uint32_t *state) {
    uint32_t x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *state = x;
    return (double)x / (double)UINT32_MAX;
}

void EnvProfileMotionHooksInit(NSDictionary *profile) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        BOOL enabled = [profile[@"motionNoise"] isKindOfClass:[NSNumber class]]
            ? [profile[@"motionNoise"] boolValue]
            : YES;
        if (!enabled) {
            gMotionEnabled = NO;
            return;
        }

        uint32_t seed = [profile[@"motionSeed"] isKindOfClass:[NSNumber class]]
            ? [profile[@"motionSeed"] unsignedIntValue]
            : arc4random();
        if (seed == 0) seed = 0xA511E9B3u;

        double amp = [profile[@"motionAmplitude"] isKindOfClass:[NSNumber class]]
            ? [profile[@"motionAmplitude"] doubleValue] : 1.0;
        if (amp < 0.3 || amp > 2.5) amp = 1.0;

        double pitchDeg = [profile[@"motionPitchDeg"] isKindOfClass:[NSNumber class]]
            ? [profile[@"motionPitchDeg"] doubleValue] : 45.0;
        if (pitchDeg < 20.0 || pitchDeg > 75.0) pitchDeg = 45.0;

        double rollDeg = [profile[@"motionRollDeg"] isKindOfClass:[NSNumber class]]
            ? [profile[@"motionRollDeg"] doubleValue] : 0.0;
        if (rollDeg < -20.0 || rollDeg > 20.0) rollDeg = 0.0;

        gMotionT0 = CFAbsoluteTimeGetCurrent();
        gMotionAmp = amp;
        gBasePitchRad = pitchDeg * M_PI / 180.0;
        gBaseRollRad = rollDeg * M_PI / 180.0;
        gBaseYawRad = (env_seeded_unit(&seed) - 0.5) * 2.0 * M_PI;

        gFreqLow1 = 0.14 + env_seeded_unit(&seed) * 0.24;     // 0.14..0.38 Hz
        gFreqLow2 = 0.22 + env_seeded_unit(&seed) * 0.26;     // 0.22..0.48 Hz
        gFreqTremor1 = 8.2 + env_seeded_unit(&seed) * 2.2;    // 8.2..10.4 Hz
        gFreqTremor2 = 9.6 + env_seeded_unit(&seed) * 2.2;    // 9.6..11.8 Hz
        gBurstPeriod = 5.5 + env_seeded_unit(&seed) * 5.5;    // 5.5..11.0 s
        for (int i = 0; i < 6; i++) {
            gPhase[i] = env_seeded_unit(&seed) * 2.0 * M_PI;
        }

        gMotionEnabled = YES;

        // Swizzle CoreMotion data classes
        env_swizzle_inst([CMAccelerometerData class], @selector(acceleration), @selector(huntx_env_acceleration));
        env_swizzle_inst([CMGyroData class], @selector(rotationRate), @selector(huntx_env_rotationRate));
        env_swizzle_inst([CMDeviceMotion class], @selector(gravity), @selector(huntx_env_gravity));
        env_swizzle_inst([CMDeviceMotion class], @selector(userAcceleration), @selector(huntx_env_userAcceleration));
        env_swizzle_inst([CMDeviceMotion class], @selector(rotationRate), @selector(huntx_env_dm_rotationRate));
        env_swizzle_inst([CMDeviceMotion class], @selector(attitude), @selector(huntx_env_attitude));
        env_swizzle_inst([CMAttitude class], @selector(pitch), @selector(huntx_env_pitch));
        env_swizzle_inst([CMAttitude class], @selector(roll), @selector(huntx_env_roll));
        env_swizzle_inst([CMAttitude class], @selector(yaw), @selector(huntx_env_yaw));
        env_swizzle_inst([CMAttitude class], @selector(quaternion), @selector(huntx_env_quaternion));
        env_swizzle_inst([CMAttitude class], @selector(rotationMatrix), @selector(huntx_env_rotationMatrix));
        env_swizzle_inst([CMMagnetometerData class], @selector(magneticField), @selector(huntx_env_magneticField));

        // Swizzle CMMotionManager push handlers
        env_swizzle_inst([CMMotionManager class],
                         @selector(startAccelerometerUpdatesToQueue:withHandler:),
                         @selector(huntx_env_startAccelerometerUpdatesToQueue:withHandler:));
        env_swizzle_inst([CMMotionManager class],
                         @selector(startGyroUpdatesToQueue:withHandler:),
                         @selector(huntx_env_startGyroUpdatesToQueue:withHandler:));
        env_swizzle_inst([CMMotionManager class],
                         @selector(startDeviceMotionUpdatesToQueue:withHandler:),
                         @selector(huntx_env_startDeviceMotionUpdatesToQueue:withHandler:));
        env_swizzle_inst([CMMotionManager class],
                         @selector(startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:),
                         @selector(huntx_env_startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:));
        env_swizzle_inst([CMMotionManager class],
                         @selector(startMagnetometerUpdatesToQueue:withHandler:),
                         @selector(huntx_env_startMagnetometerUpdatesToQueue:withHandler:));
    });
}
