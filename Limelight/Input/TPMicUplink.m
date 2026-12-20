//
//  TPMicUplink.m
//  Moonlight
//

#import "TPMicUplink.h"
#import "Logger.h"

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMotion/CoreMotion.h>
#import <QuartzCore/QuartzCore.h>

NSString *const TPMicUplinkChangedNotification = @"TPMicUplinkChanged";

static const int kMicPort = 48110;
static const int kMicPortOffset = 26;       // from the host's https port: 48084 + 26 = 48110

static const int kDefaultHttpsPort = 47984; // a Sunshine left on its default ports

static const double kMicRate = 16000;
enum { kMicFrameBytes = 640 };              // 20 ms of 16 kHz mono s16

@implementation TPMicUplink {
    AVAudioEngine *_engine;
    AVAudioSinkNode *_sink;
    dispatch_queue_t _sendQueue;
    AVAudioConverter *_converter;
    AVAudioFormat *_outFormat;
    NSMutableData *_pending;
    int _sock;
    struct sockaddr_storage _addr;
    socklen_t _addrLen;
    uint32_t _seq;
    NSString *_host;
    NSMutableArray *_observers;
    CMMotionManager *_motion;
    AVAudioFormat *_sinkFormat;
    BOOL _atEar;
    BOOL _restarting;
    double _gx, _gy, _gz;
    int _earVotes;
    int _motionTicks;
    BOOL _wanted;               // turned on and not turned off since, whatever the engine is doing
    NSTimer *_aliveTimer;
    uint32_t _aliveSeq;
    int _quietTicks;            // seconds without a packet
    int _nextTry;               // the quiet second at which the microphone is started again
    int _tries;
    BOOL _starting;             // inside startWithHost: the session is already the microphone's
}

@synthesize running = _running;     // the engine is up; the getter below answers for the owner

+ (instancetype)shared {
    static TPMicUplink *mic;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mic = [[TPMicUplink alloc] init]; });
    return mic;
}

/// Where the host takes this phone's microphone. A host on Sunshine's default ports (a Mac running
/// TraceRecorder, which listens on 48110) gets 48110, as always. A host whose ports were moved — each
/// phone of a gateway that drives several has its own Sunshine — gets its https port + 26
/// (tools/tpgw/src/phone.rs): 48110 again for a gateway's first phone (48084), 49110 for the next.
+ (int)portForHttpsPort:(int)httpsPort {
    if (httpsPort <= 0 || httpsPort == kDefaultHttpsPort) return kMicPort;
    return httpsPort + kMicPortOffset;
}

- (BOOL)holdsSession {
    return _running || _wanted || _starting;
}

- (void)comeBackIfDown:(NSString *)why {
    if (_wanted && !_restarting && !_engine.isRunning) [self comeBack:why];
}

- (void)changed {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:TPMicUplinkChangedNotification object:self];
    });
}

/// On is what the owner asked for. Between an interruption and the restart that follows it the
/// engine is down and the microphone is still "on": the button must not say otherwise.
- (BOOL)running {
    return _running || _wanted;
}

// **The microphone comes back by itself.** While it is on, the engine hands over a buffer every
// 10 ms, speech or silence, so packets leave fifty times a second. When they stop, something took
// the audio away, and nothing puts it back: iOS stops the engine for an interruption and leaves the
// restart to the app. On 2026-12-13 two calls lost the microphone that way — a ring on this device
// at 22:44:58, six seconds into the call (the far end heard nothing for the remaining 91 s), and a
// call-back noted in Recents at 22:59:37 (one whose "interruption ended" never came) — and the
// button went on showing it as on both times.
//
// So once a second: no packet for two seconds → take the audio session back and build the engine
// again; if that cannot be done yet (another call really has the audio), try again at 4, 8, 16 s
// and then every 15 s. An interruption's end tries at once.
- (void)watchPackets {
    [_aliveTimer invalidate];
    _aliveSeq = _seq;
    _quietTicks = 0; _nextTry = 2; _tries = 0;
    __weak TPMicUplink *weakSelf = self;
    _aliveTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        TPMicUplink *me = weakSelf;
        if (me == nil || !me->_wanted) { [t invalidate]; return; }
        uint32_t seq = me->_seq;
        if (me->_running && seq != me->_aliveSeq) {
            me->_aliveSeq = seq;
            me->_quietTicks = 0; me->_nextTry = 2; me->_tries = 0;
            return;
        }
        if (++me->_quietTicks >= me->_nextTry) [me comeBack:@"no packet left"];
    }];
}

- (void)comeBack:(NSString *)why {
    if (!_wanted || _restarting) return;
    _nextTry = MAX(_quietTicks, 1) + MIN(MAX(_quietTicks, 2), 15);
    BOOL first = _tries++ == 0;
    NSError *err = nil;
    if (![[AVAudioSession sharedInstance] setActive:YES error:&err]) {
        if (first) Log(LOG_W, @"Mic uplink: quiet for %d s (%@) and the audio session cannot be taken back yet (%@); trying again", _quietTicks, why, err.localizedDescription);
        return;
    }
    NSString *host = _host;
    uint32_t seq = _seq;
    _restarting = YES;
    [self stop];
    NSString *failed = [self startWithHost:host];
    _restarting = NO;
    _seq = seq;                              // the receiver follows sequence numbers; do not rewind
    _aliveSeq = seq;
    if (failed == nil) {
        Log(LOG_I, @"Mic uplink: quiet for %d s (%@); started again", _quietTicks, why);
    } else if (first) {
        Log(LOG_W, @"Mic uplink: quiet for %d s (%@) and starting it again failed (%@); trying again", _quietTicks, why, failed);
    }
}

// **Speaker on the table, earpiece at the ear.** While the microphone is on, lifting the phone to
// the ear moves the sound to the earpiece and blanks the screen (the owner covers it and swallows
// touches, so a cheek presses nothing); taking it away brings the speaker and the picture back.
// On the speaker the far end hears itself faintly through this phone's microphone whatever the
// echo canceller does; at the ear there is nothing for the microphone to pick up.
//
// **Not the proximity sensor.** iOS only runs it while the interface is in portrait, and a
// desktop stream is landscape: with monitoring enabled the state never changed once (tried
// 2026-11-25). What does change is how the phone is held: watching a landscape stream its long
// edge is level, at the ear it stands on end, top up. Gravity along the phone's long axis says
// which, in any interface orientation. A portrait stream (the remote phone) is also held on end,
// and there the sensor does work, so for that shape it decides instead.
//
// Headphones and Bluetooth are left alone — the override only ever chooses between the phone's
// own two outputs.
- (void)applyRoute {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionPortDescription *out = session.currentRoute.outputs.firstObject;
    BOOL builtIn = out == nil || [out.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker]
                              || [out.portType isEqualToString:AVAudioSessionPortBuiltInReceiver];
    if (!builtIn) return;
    NSString *want = _atEar ? AVAudioSessionPortBuiltInReceiver : AVAudioSessionPortBuiltInSpeaker;
    if (out != nil && [out.portType isEqualToString:want]) return;
    NSError *err = nil;
    [session overrideOutputAudioPort:_atEar ? AVAudioSessionPortOverrideNone : AVAudioSessionPortOverrideSpeaker error:&err];
    Log(LOG_I, @"Mic uplink: sound to the %@%@", _atEar ? @"earpiece" : @"speaker",
        err ? [NSString stringWithFormat:@" failed: %@", err.localizedDescription] : @"");
}

- (void)setAtEar:(BOOL)atEar why:(NSString *)why {
    if (atEar == _atEar) return;
    _atEar = atEar;
    Log(LOG_I, @"Mic uplink: %@ (%@; gravity %.2f %.2f %.2f)", atEar ? @"at the ear" : @"away from the ear", why, _gx, _gy, _gz);
    [self applyRoute];
    if (self.onEar) self.onEar(atEar);
}

- (void)leaveEar {
    _earVotes = -60;                         // and do not go straight back: three seconds' grace
    [self setAtEar:NO why:@"double tap"];
}

- (void)watchRoute {
    _observers = [NSMutableArray array];
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    __weak TPMicUplink *weakSelf = self;
    BOOL portraitUI = UIScreen.mainScreen.bounds.size.height > UIScreen.mainScreen.bounds.size.width;
    if (portraitUI) {
        [UIDevice currentDevice].proximityMonitoringEnabled = YES;
        [_observers addObject:[nc addObserverForName:UIDeviceProximityStateDidChangeNotification object:nil
                                               queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            [weakSelf setAtEar:[UIDevice currentDevice].proximityState why:@"proximity sensor"];
        }]];
    } else {
        _motion = [[CMMotionManager alloc] init];
        _motion.accelerometerUpdateInterval = 0.05;
        _gx = _gy = _gz = 0; _earVotes = 0;
        [_motion startAccelerometerUpdatesToQueue:[NSOperationQueue mainQueue] withHandler:^(CMAccelerometerData *d, NSError *e) {
            TPMicUplink *me = weakSelf;
            if (me == nil || d == nil) return;
            // Smooth over ~0.3 s: a hand is never still, and walking adds more.
            me->_gx += 0.15 * (d.acceleration.x - me->_gx);
            me->_gy += 0.15 * (d.acceleration.y - me->_gy);
            me->_gz += 0.15 * (d.acceleration.z - me->_gz);
            // y is the long axis (-1 with the top straight up), x the short one (±1 held level for a
            // landscape picture), z through the screen (-1 lying face-up).
            //
            // "On end" alone was not enough (2026-11-25): tipping a landscape phone up a little, or
            // holding it upright to look at, both read as the ear. What the ear has that those do
            // not is all three at once: top up, **leaning** — the bottom swings toward the mouth,
            // so some of gravity lies along x, where an upright phone held to read has none — and
            // the screen turned sideways toward the head rather than tilted back toward the eyes.
            // And not close to level, which is the way a landscape picture is held.
            //   seen at the ear:   (-0.43 -0.68 -0.36) (-0.61 -0.68 -0.28) (-0.49 -0.72 0.42) (-0.38 -0.74 -0.41)
            //   seen while looking: (0.10 -0.60 -0.77) (0.03 -0.83 -0.33)
            const double ax = fabs(me->_gx);
            BOOL up = me->_atEar
                ? (me->_gy < -0.35 && me->_gz > -0.80)                       // stay until clearly level or laid down
                : (me->_gy < -0.62 && ax > 0.25 && ax < 0.65 && me->_gz > -0.55);
            if (++me->_motionTicks % 40 == 0) {                              // every 2 s, for tuning from the log
                Log(LOG_I, @"Mic uplink: held %.2f %.2f %.2f%@", me->_gx, me->_gy, me->_gz, me->_atEar ? @" (ear)" : @"");
            }
            if (up == me->_atEar) { me->_earVotes = 0; return; }
            if (++me->_earVotes >= (up ? 10 : 6)) {      // 0.5 s to go to the ear, 0.3 s to come back
                me->_earVotes = 0;
                [me setAtEar:up why:@"how it is held"];
            }
        }];
    }
    // An interruption stops the engine; its end is the moment to start again (watchPackets has why).
    [_observers addObject:[nc addObserverForName:AVAudioSessionInterruptionNotification object:nil
                                           queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        TPMicUplink *me = weakSelf;
        if (me == nil || [n.userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue] != AVAudioSessionInterruptionTypeEnded) return;
        // after the stream's own handler has started its engine again on this same notification
        dispatch_async(dispatch_get_main_queue(), ^{
            TPMicUplink *again = weakSelf;
            if (again != nil && !again->_engine.isRunning) [again comeBack:@"an interruption ended"];
        });
    }]];
    // iOS drops the override when the route changes under it (headphones pulled out, a call ending).
    [_observers addObject:[nc addObserverForName:AVAudioSessionRouteChangeNotification object:nil
                                           queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        NSUInteger reason = [n.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
        if (reason != AVAudioSessionRouteChangeReasonOverride) [weakSelf applyRoute];
    }]];
    // Moving between speaker and earpiece can change the hardware format, and the engine stops
    // when it does. Build it again on the new format.
    AVAudioEngine *engine = _engine;
    [_observers addObject:[nc addObserverForName:AVAudioEngineConfigurationChangeNotification object:engine
                                           queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        TPMicUplink *me = weakSelf;
        if (me == nil || me->_engine != engine || !me->_running || engine.isRunning) return;
        // Same hardware format: the graph is still good, it only needs starting again.
        AVAudioFormat *now = [engine.inputNode outputFormatForBus:0];
        if (me->_sinkFormat != nil && [now isEqual:me->_sinkFormat] && [engine startAndReturnError:nil]) {
            Log(LOG_I, @"Mic uplink: audio configuration changed, engine started again");
            return;
        }
        Log(LOG_I, @"Mic uplink: audio configuration changed (%.0f Hz, %u ch), rebuilding", now.sampleRate, (unsigned)now.channelCount);
        NSString *host = me->_host;
        uint32_t seq = me->_seq;
        me->_restarting = YES;
        [me stop];
        NSString *err = [me startWithHost:host];
        me->_restarting = NO;
        me->_seq = seq;                      // the receiver follows sequence numbers; do not rewind
        if (err != nil) Log(LOG_W, @"Mic uplink: restart failed: %@", err);
    }]];
}

- (void)unwatchRoute {
    for (id o in _observers) [[NSNotificationCenter defaultCenter] removeObserver:o];
    _observers = nil;
    [_motion stopAccelerometerUpdates];
    _motion = nil;
    [UIDevice currentDevice].proximityMonitoringEnabled = NO;
}

// The stream's host string may carry a port ("host:port", "[v6]:port") or be a bare IPv6 address.
+ (NSString *)bareHost:(NSString *)host {
    if ([host hasPrefix:@"["]) {
        NSRange close = [host rangeOfString:@"]"];
        return close.location != NSNotFound ? [host substringWithRange:NSMakeRange(1, close.location - 1)] : host;
    }
    NSArray<NSString *> *parts = [host componentsSeparatedByString:@":"];
    return parts.count == 2 ? parts[0] : host;
}

- (NSString *)startWithHost:(NSString *)host {
    if (_running) return nil;
    _starting = YES;
    NSString *failed = [self startOn:host];
    _starting = NO;
    return failed;
}

- (NSString *)startOn:(NSString *)host {
    CFTimeInterval t0 = CACurrentMediaTime();
    NSString *bare = [TPMicUplink bareHost:host];
    struct addrinfo hints = {0}, *res = NULL;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_family = AF_UNSPEC;
    char port[8];
    int micPort = _micPort > 0 ? _micPort : kMicPort;
    snprintf(port, sizeof(port), "%d", micPort);
    if (getaddrinfo(bare.UTF8String, port, &hints, &res) != 0 || res == NULL) {
        return [NSString stringWithFormat:@"Can't resolve %@", bare];
    }
    _sock = socket(res->ai_family, SOCK_DGRAM, 0);
    memcpy(&_addr, res->ai_addr, res->ai_addrlen);
    _addrLen = res->ai_addrlen;
    freeaddrinfo(res);
    if (_sock < 0) return @"Can't open a UDP socket";
    // Mark the mic as interactive voice: Wi-Fi sends it from the voice queue (WMM AC_VO, DSCP 46)
    // instead of queueing it with the stream's traffic. A one-hour call on 2026-10-28 had the
    // packets arrive 100–817 ms late in bursts (none lost) and the gateway's buffer ran dry each time.
    int svc = NET_SERVICE_TYPE_VO;
    setsockopt(_sock, SOL_SOCKET, SO_NET_SERVICE_TYPE, &svc, sizeof(svc));

    NSError *err = nil;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    // Play-and-record in voice-chat mode turns on the system's echo cancellation; the stream's
    // audio stays mixed rather than ducked. No DefaultToSpeaker: with it the earpiece cannot be
    // reached at all. The speaker is chosen by applyRoute instead, whenever the phone is not at the ear.
    if (![session setCategory:AVAudioSessionCategoryPlayAndRecord
                         mode:AVAudioSessionModeVoiceChat
                      options:AVAudioSessionCategoryOptionAllowBluetooth | AVAudioSessionCategoryOptionMixWithOthers
                        error:&err]) {
        [self stop];
        return [NSString stringWithFormat:@"Audio session: %@", err.localizedDescription];
    }
    // Ask for 10 ms I/O buffers so audio comes out of the hardware in small, evenly spaced pieces.
    [session setPreferredIOBufferDuration:0.01 error:nil];
    NSError *activeErr = nil;
    if (![session setActive:YES error:&activeErr]) {
        Log(LOG_W, @"Mic uplink: audio session not activated (%@); trying the microphone anyway", activeErr.localizedDescription);
    }
    CFTimeInterval t1 = CACurrentMediaTime();
    [self applyRoute];        // before the engine exists, so the choice does not stop it

    _engine = [[AVAudioEngine alloc] init];
    AVAudioInputNode *input = _engine.inputNode;
    if (![input setVoiceProcessingEnabled:YES error:&err]) {
        Log(LOG_W, @"Mic uplink: voice processing unavailable: %@", err.localizedDescription);
    }
    if (@available(iOS 17.0, *)) {
        AVAudioVoiceProcessingOtherAudioDuckingConfiguration duck = {
            .enableAdvancedDucking = NO,
            .duckingLevel = AVAudioVoiceProcessingOtherAudioDuckingLevelMin,
        };
        input.voiceProcessingOtherAudioDuckingConfiguration = duck;
    }
    AVAudioFormat *inFormat = [input outputFormatForBus:0];
    _outFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16
                                                  sampleRate:kMicRate channels:1 interleaved:YES];
    _converter = [[AVAudioConverter alloc] initFromFormat:inFormat toFormat:_outFormat];
    _pending = [NSMutableData data];
    _seq = 0;

    // A sink node is called on every hardware render cycle (~10 ms here). A tap was simpler but iOS
    // hands taps ~100 ms at a time whatever bufferSize asks for, so packets left in bursts of five
    // or six and the gateway saw 0 ms / 114 ms gaps (median / 95th percentile) and had to buffer
    // ~140 ms to avoid dropouts. The render thread only copies; conversion and sending happen on a
    // serial queue.
    _sendQueue = dispatch_queue_create("io.traceone.mic-uplink", DISPATCH_QUEUE_SERIAL);
    __weak TPMicUplink *weakSelf = self;
    AVAudioFormat *sinkFormat = inFormat;
    _sinkFormat = inFormat;
    _sink = [[AVAudioSinkNode alloc] initWithReceiverBlock:^OSStatus(const AudioTimeStamp *timestamp,
                                                                    AVAudioFrameCount frameCount,
                                                                    const AudioBufferList *inputData) {
        TPMicUplink *strongSelf = weakSelf;
        if (strongSelf == nil || frameCount == 0) return noErr;
        AVAudioPCMBuffer *copy = [[AVAudioPCMBuffer alloc] initWithPCMFormat:sinkFormat frameCapacity:frameCount];
        copy.frameLength = frameCount;
        const AudioBufferList *dst = copy.audioBufferList;
        UInt32 n = MIN(inputData->mNumberBuffers, dst->mNumberBuffers);
        for (UInt32 i = 0; i < n; i++) {
            memcpy(dst->mBuffers[i].mData, inputData->mBuffers[i].mData,
                   MIN(inputData->mBuffers[i].mDataByteSize, dst->mBuffers[i].mDataByteSize));
        }
        dispatch_async(strongSelf->_sendQueue, ^{
            [weakSelf handleBuffer:copy];
        });
        return noErr;
    }];
    [_engine attachNode:_sink];
    [_engine connect:input to:_sink format:inFormat];
    [_engine prepare];
    if (![_engine startAndReturnError:&err]) {
        [self stop];
        return [NSString stringWithFormat:@"Microphone: %@", err.localizedDescription];
    }
    _running = YES;
    _host = host;
    [self watchRoute];
    [self applyRoute];
    if (!_restarting) {
        _wanted = YES;
        [self watchPackets];
    }
    // where the time goes (2026-12-20: 0.83 s for the session and 0.49 s for the engine, with the
    // stream's sound already playing)
    Log(LOG_I, @"Mic uplink started to %@:%d (%.0f Hz in; audio session %.0f ms, engine %.0f ms)", bare, micPort,
        inFormat.sampleRate, (t1 - t0) * 1000, (CACurrentMediaTime() - t1) * 1000);
    if (!_restarting) [self changed];
    return nil;
}

- (void)handleBuffer:(AVAudioPCMBuffer *)buffer {
    AVAudioFrameCount cap = (AVAudioFrameCount)ceil(buffer.frameLength * kMicRate / buffer.format.sampleRate) + 32;
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_outFormat frameCapacity:cap];
    __block BOOL fed = NO;
    NSError *err = nil;
    [_converter convertToBuffer:out error:&err withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount count, AVAudioConverterInputStatus *status) {
        if (fed) {
            *status = AVAudioConverterInputStatus_NoDataNow;
            return nil;
        }
        fed = YES;
        *status = AVAudioConverterInputStatus_HaveData;
        return buffer;
    }];
    if (out.frameLength == 0) return;
    [_pending appendBytes:out.int16ChannelData[0] length:out.frameLength * sizeof(int16_t)];

    uint8_t packet[12 + kMicFrameBytes];
    memcpy(packet, "TPM1", 4);
    uint32_t flags = 0;
    while (_pending.length >= kMicFrameBytes) {
        uint32_t seq = CFSwapInt32HostToLittle(_seq++);
        memcpy(packet + 4, &seq, 4);
        memcpy(packet + 8, &flags, 4);
        memcpy(packet + 12, _pending.bytes, kMicFrameBytes);
        sendto(_sock, packet, sizeof(packet), 0, (struct sockaddr *)&_addr, _addrLen);
        [_pending replaceBytesInRange:NSMakeRange(0, kMicFrameBytes) withBytes:NULL length:0];
    }
}

- (void)stop {
    [self unwatchRoute];
    // turned off while the engine was down after an interruption: the session is still to put back
    BOOL turnedOff = _running || (_wanted && !_restarting);
    if (!_restarting) {
        _wanted = NO;
        [_aliveTimer invalidate];
        _aliveTimer = nil;
    }
    if (_atEar && !_restarting) { _atEar = NO; if (self.onEar) self.onEar(NO); }
    if (_engine != nil) {
        [_engine stop];
        if (_sink != nil) {
            [_engine detachNode:_sink];
            _sink = nil;
        }
        [_engine.inputNode setVoiceProcessingEnabled:NO error:nil];
        _engine = nil;
    }
    if (_sock > 0) {
        close(_sock);
    }
    _sock = -1;
    if (turnedOff) {
        // Back to what Connection.m set up for stream audio.
        [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback
                                         withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
        Log(LOG_I, @"Mic uplink stopped after %u packets", _seq);
    }
    _running = NO;
    if (!_restarting) {
        _waitingForHost = nil;
        [self changed];
    }
}
@end
