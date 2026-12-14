//
//  StreamFrameViewController.m
//  Moonlight
//
//  Created by Diego Waxemberg on 1/18/14.
//  Copyright (c) 2015 Moonlight Stream. All rights reserved.
//

#import "StreamFrameViewController.h"
#import "MainFrameViewController.h"
#import "VideoDecoderRenderer.h"
#import "StreamManager.h"
#import "ControllerSupport.h"
#import "DataManager.h"
#import "PhoneActionClient.h"
#import "KeyboardSupport.h"
#import "PhoneTouchHandler.h"

#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <Limelight.h>
#include <netdb.h>
#include <unistd.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMotion/CoreMotion.h>

#if !TARGET_OS_TV
// Sends this phone's microphone to the host, where TracePort's gateway feeds it into the remote
// phone's call as its microphone (tools/bthid/mic_rx.py). Moonlight's protocol has no microphone
// channel, so this is a separate UDP stream to port 48110 (or, for a host whose Sunshine ports were
// moved, its https port + 26: see TPMicPortForHttps): 'TPM1' + seq (u32 LE) + flags (u32 LE,
// 0 = s16le mono 16 kHz) + 20 ms of audio. Voice processing gives echo cancellation and noise
// suppression, which matters because the other party's voice is playing from this phone's speaker.
@interface TPMicUplink : NSObject
@property (nonatomic, readonly) BOOL running;
/// Called on the main queue when the phone goes to the ear or comes away from it.
@property (nonatomic, copy) void (^onEar)(BOOL atEar);
/// UDP port on the host; set before starting (default 48110).
@property (nonatomic) int micPort;
- (NSString *)startWithHost:(NSString *)host;   // nil on success, otherwise why it failed
- (void)stop;
- (void)leaveEar;       // the owner says the phone is not at the ear after all
@end

static const int kMicPort = 48110;
static const int kMicPortOffset = 26;       // from the host's https port: 48084 + 26 = 48110

static const int kDefaultHttpsPort = 47984; // a Sunshine left on its default ports

/// Where the host takes this phone's microphone. A host on Sunshine's default ports (a Mac running
/// TraceRecorder, which listens on 48110) gets 48110, as always. A host whose ports were moved — each
/// phone of a gateway that drives several has its own Sunshine — gets its https port + 26
/// (tools/tpgw/src/phone.rs): 48110 again for a gateway's first phone (48084), 49110 for the next.
static int TPMicPortForHttps(int httpsPort) {
    if (httpsPort <= 0 || httpsPort == kDefaultHttpsPort) return kMicPort;
    return httpsPort + kMicPortOffset;
}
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
}

@synthesize running = _running;     // the engine is up; the getter below answers for the owner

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
    [session setActive:YES error:nil];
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
    Log(LOG_I, @"Mic uplink started to %@:%d (%.0f Hz in)", bare, micPort, inFormat.sampleRate);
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
}
@end
#endif

#if TARGET_OS_TV
#import <AVFoundation/AVDisplayCriteria.h>
#import <AVKit/AVDisplayManager.h>
#import <AVKit/UIWindow.h>
#endif

#if !TARGET_OS_TV
/// The microphone button takes touches a little beyond its edge: a finger aimed at a round button
/// in the corner of a moving picture lands beside it as often as on it, and a touch beside it is a
/// tap on the phone at home instead.
@interface TPMicButton : UIButton
@end

@implementation TPMicButton
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -14, -14), point);
}
@end
#endif

@interface AVDisplayCriteria()
@property(readonly) int videoDynamicRange;
@property(readonly, nonatomic) float refreshRate;
- (id)initWithRefreshRate:(float)arg1 videoDynamicRange:(int)arg2;
@end

@implementation StreamFrameViewController {
    ControllerSupport *_controllerSupport;
    StreamManager *_streamMan;
    TemporarySettings *_settings;
    NSTimer *_inactivityTimer;
    NSTimer *_statsUpdateTimer;
    UITapGestureRecognizer *_menuTapGestureRecognizer;
    UITapGestureRecognizer *_menuDoubleTapGestureRecognizer;
    UITapGestureRecognizer *_playPauseTapGestureRecognizer;
    UITextView *_overlayView;
    UILabel *_stageLabel;
    UILabel *_tipLabel;
    UIActivityIndicatorView *_spinner;
    StreamView *_streamView;
    UIScrollView *_scrollView;
    BOOL _userIsInteracting;
    CGSize _keyboardSize;
    
#if !TARGET_OS_TV
    UIScreenEdgePanGestureRecognizer *_exitSwipeRecognizer;
    UIPanGestureRecognizer *_twoFingerScrollRecognizer;      // touchscreen mode: two fingers scroll the host
    CGPoint _lastTwoFingerTranslation;
    UIScreenEdgePanGestureRecognizer *_phoneHomeRecognizer;  // phone host: swipe up from the bottom edge
    TPMicUplink *_micUplink;
    UIView *_earCover;
    CGFloat _earSavedBrightness;
    UIButton *_micButton;
    BOOL _micBusy;                                       // being turned on or off right now
    CFTimeInterval _micSettledAt;                        // when that last finished
    BOOL _callActive;                                    // a call is in progress on the phone (followCall)
    BOOL _micForCall;                                    // the microphone is on for that call
    BOOL _micOffForThisCall;                             // turned off by hand during it: stays off
    int _callIdlePolls;
    CFTimeInterval _micCallTriedAt;
    BOOL _phoneHost;                                     // a phone through the TracePort gateway
    UILabel *_phoneToast;                                // phone host: what an action or touch came to
    NSUInteger _phoneToastGeneration;
    PhoneTouchHandler *_phoneTouch;                      // phone host: real touch, when it is on
    BOOL _realTouchWanted;                               // the switch, remembered per host
    BOOL _gatewayTouches;                                // the gateway says it can replay touches now
    NSArray<NSString *> *_gatewayAlertKeys;              // the gateway's active alerts, last seen
    PhoneActionClient *_phoneClient;                     // phone host: asks the gateway to do the dock's actions
    NSTimer *_phoneStatusTimer;                          // and, every few seconds, what it can do right now
    NSTimer *_phoneCallTimer;                            // every second: is the phone ringing (PhoneCallCenter)
    BOOL _callPollPending;                               // the last call poll has not come back yet
    NSString *_gatewayCallState;                         // idle / ringing / active, from the last call poll
    NSString *_captureMode;                              // "recorder" / "display", from the last status poll
    UIAlertController *_promptDialog;                    // the phone's system prompt, asked here (gatewayPrompt:)
    NSNumber *_promptDialogId;                           // the gateway's id for the prompt it shows
    NSMutableSet<NSNumber *> *_promptsDone;              // prompt ids answered or left from here: not asked again
#endif
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    
#if !TARGET_OS_TV
    [[self revealViewController] setPrimaryViewController:self];

    // The host list is landscape-only, so the rotate-before-push request in beginStreamSegue is
    // refused while that list is still on top, and the 1s fallback can push us before any rotation
    // lands — a portrait stream then shows up sideways in a landscape window. We are on top now and
    // supportedInterfaceOrientations already allows the stream's shape, so ask again: this time it
    // is granted, the window rotates, and the video (and the touch map that reads the same bounds)
    // lays out upright.
    if (@available(iOS 16.0, *)) {
        BOOL wantPortrait = self.streamConfig.height > self.streamConfig.width;
        BOOL isPortrait = self.view.bounds.size.height > self.view.bounds.size.width;
        UIWindowScene* scene = self.view.window.windowScene;
        if (scene != nil && wantPortrait != isPortrait) {
            [self setNeedsUpdateOfSupportedInterfaceOrientations];
            UIWindowSceneGeometryPreferencesIOS* prefs =
                [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:
                    (wantPortrait ? UIInterfaceOrientationMaskPortrait : UIInterfaceOrientationMaskLandscape)];
            [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError* e) {
                Log(LOG_W, @"Stream orientation request refused: %@", e);
            }];
        }
    }
#endif
}

#if TARGET_OS_TV
- (void)controllerPauseButtonPressed:(id)sender { }
- (void)controllerPauseButtonDoublePressed:(id)sender {
    Log(LOG_I, @"Menu double-pressed -- backing out of stream");
    [self returnToMainFrame];
}
- (void)controllerPlayPauseButtonPressed:(id)sender {
    Log(LOG_I, @"Play/Pause button pressed -- backing out of stream");
    [self returnToMainFrame];
}
#endif


- (void)viewDidLoad
{
    [super viewDidLoad];
    
    [self.navigationController setNavigationBarHidden:YES animated:YES];
    
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    
    _settings = [[[DataManager alloc] init] getSettingsForHost:_streamConfig.hostUuid];
    
    _stageLabel = [[UILabel alloc] init];
    [_stageLabel setUserInteractionEnabled:NO];
    [_stageLabel setText:[NSString stringWithFormat:@"Starting %@...", self.streamConfig.appName]];
    [_stageLabel sizeToFit];
    _stageLabel.textAlignment = NSTextAlignmentCenter;
    _stageLabel.textColor = [UIColor whiteColor];
    _stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2);
    
    _spinner = [[UIActivityIndicatorView alloc] init];
    [_spinner setUserInteractionEnabled:NO];
#if TARGET_OS_TV
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhiteLarge];
#else
    [_spinner setActivityIndicatorViewStyle:UIActivityIndicatorViewStyleWhite];
#endif
    [_spinner sizeToFit];
    [_spinner startAnimating];
    _spinner.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height / 2 - _stageLabel.frame.size.height - _spinner.frame.size.height);
    
    _controllerSupport = [[ControllerSupport alloc] initWithConfig:self.streamConfig delegate:self];
    _inactivityTimer = nil;
    
    // A phone host has no buttons of its own on screen: its actions are on the key line (three
    // fingers), and with real touch the phone's own gestures do the rest. The picture gets the
    // whole screen; iOS defers its edge gestures here, so swipes from the edges reach the phone.
    CGRect streamFrame = self.view.frame;
#if !TARGET_OS_TV
    _phoneHost = [HostProfile targetTypeForHost:_streamConfig.hostUuid] == TPTargetPhone;
#endif
    _streamView = [[StreamView alloc] initWithFrame:streamFrame];
    [_streamView setupStreamView:_controllerSupport interactionDelegate:self config:self.streamConfig];
    
#if TARGET_OS_TV
    if (!_menuTapGestureRecognizer || !_menuDoubleTapGestureRecognizer || !_playPauseTapGestureRecognizer) {
        _menuTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonPressed:)];
        _menuTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];

        _playPauseTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPlayPauseButtonPressed:)];
        _playPauseTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypePlayPause)];
        
        _menuDoubleTapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(controllerPauseButtonDoublePressed:)];
        _menuDoubleTapGestureRecognizer.numberOfTapsRequired = 2;
        [_menuTapGestureRecognizer requireGestureRecognizerToFail:_menuDoubleTapGestureRecognizer];
        _menuDoubleTapGestureRecognizer.allowedPressTypes = @[@(UIPressTypeMenu)];
    }
    
    [self.view addGestureRecognizer:_menuTapGestureRecognizer];
    [self.view addGestureRecognizer:_menuDoubleTapGestureRecognizer];
    [self.view addGestureRecognizer:_playPauseTapGestureRecognizer];

#else
    _exitSwipeRecognizer = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(edgeSwiped:)];
    _exitSwipeRecognizer.edges = UIRectEdgeLeft;
    _exitSwipeRecognizer.delaysTouchesBegan = NO;
    _exitSwipeRecognizer.delaysTouchesEnded = NO;
    
    [self.view addGestureRecognizer:_exitSwipeRecognizer];
#endif
    
    _tipLabel = [[UILabel alloc] init];
    [_tipLabel setUserInteractionEnabled:NO];
    
#if TARGET_OS_TV
    [_tipLabel setText:@"Tip: Tap the Play/Pause button on the Apple TV Remote to disconnect from your PC"];
#else
    [_tipLabel setText:@"Tip: Swipe from the left edge to disconnect from your PC"];
#endif
    
    [_tipLabel sizeToFit];
    _tipLabel.textColor = [UIColor whiteColor];
    _tipLabel.textAlignment = NSTextAlignmentCenter;
    _tipLabel.center = CGPointMake(self.view.frame.size.width / 2, self.view.frame.size.height * 0.9);
    
    _streamMan = [[StreamManager alloc] initWithConfig:self.streamConfig
                                            renderView:_streamView
                                   connectionCallbacks:self];
    NSOperationQueue* opQueue = [[NSOperationQueue alloc] init];
    [opQueue addOperation:_streamMan];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationWillResignActive:)
                                                 name:UIApplicationWillResignActiveNotification
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(applicationDidBecomeActive:)
                                                 name: UIApplicationDidBecomeActiveNotification
                                               object: nil];
    
#if !TARGET_OS_TV
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(micButtonShownChanged)
                                                 name:kMicButtonShownChangedNotification
                                               object:nil];
#endif
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(pictureInPictureClosed:)
                                                 name:VideoDecoderRendererPictureInPictureClosedNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(applicationDidEnterBackground:)
                                                 name: UIApplicationDidEnterBackgroundNotification
                                               object: nil];

#if 0
    // FIXME: This doesn't work reliably on iPad for some reason. Showing and hiding the keyboard
    // several times in a row will not correctly restore the state of the UIScrollView.
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillShow:)
                                                 name: UIKeyboardWillShowNotification
                                               object: nil];
    
    [[NSNotificationCenter defaultCenter] addObserver: self
                                             selector: @selector(keyboardWillHide:)
                                                 name: UIKeyboardWillHideNotification
                                               object: nil];
#endif
    
    // Only enable scroll and zoom in absolute touch mode
    if (_settings.absoluteTouchMode) {
        _scrollView = [[UIScrollView alloc] initWithFrame:streamFrame];
        // Don't let UIKit pad the content by the safe area: the stream view is laid out against the
        // full screen, so the automatic top inset (Dynamic Island) pushed a portrait stream down and
        // cut off its bottom edge in touchscreen mode.
        _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
#if !TARGET_OS_TV
        [_scrollView.panGestureRecognizer setMinimumNumberOfTouches:2];
#endif
        [_scrollView setShowsHorizontalScrollIndicator:NO];
        [_scrollView setShowsVerticalScrollIndicator:NO];
        [_scrollView setDelegate:self];
        [_scrollView setMaximumZoomScale:10.0f];
        
        // Add StreamView inside a UIScrollView for absolute mode
        [_scrollView addSubview:_streamView];
        [self.view addSubview:_scrollView];
#if !TARGET_OS_TV
        // Two fingers scroll the host while the picture is at its normal size; once zoomed they
        // pan the picture as before. Without this, two fingers did nothing at 1x in this mode.
        _scrollView.scrollEnabled = NO;
        _twoFingerScrollRecognizer = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(twoFingerScroll:)];
        _twoFingerScrollRecognizer.minimumNumberOfTouches = 2;
        _twoFingerScrollRecognizer.maximumNumberOfTouches = 2;
        _twoFingerScrollRecognizer.cancelsTouchesInView = NO;
        _twoFingerScrollRecognizer.delegate = self;
        [_scrollView addGestureRecognizer:_twoFingerScrollRecognizer];

        if ([HostProfile targetTypeForHost:_streamConfig.hostUuid] == TPTargetPhone) {
            _phoneHomeRecognizer = [[UIScreenEdgePanGestureRecognizer alloc] initWithTarget:self action:@selector(phoneBottomEdgeSwiped:)];
            _phoneHomeRecognizer.edges = UIRectEdgeBottom;
            _phoneHomeRecognizer.delegate = self;
            [self.view addGestureRecognizer:_phoneHomeRecognizer];
        }
#endif
    }
    else {
        // Add StreamView directly in relative mode
        [self.view addSubview:_streamView];
    }
    
#if !TARGET_OS_TV
    if (_phoneHost) {
        _realTouchWanted = [self realTouchPreference];
        _phoneClient = [[PhoneActionClient alloc] initWithHost:_streamConfig.host
                                                     httpsPort:_streamConfig.httpsPort
                                                    serverCert:_streamConfig.serverCert];
        __weak StreamFrameViewController *weakSelf = self;
        _streamView.phoneActionHandler = ^(NSString *action, short fallbackKey) {
            [weakSelf performPhoneAction:action fallbackKey:fallbackKey];
        };
        [self buildPhoneToast];
        [self setUpRealTouch];
        _phoneClient.hostUuid = _streamConfig.hostUuid;
        _streamView.phoneClient = _phoneClient;   // the compose bar sends its text through it
        [self startPhoneStatus];
        // the gateway pushes "needs you" alerts to this device
        [PhoneActionClient requestPushPermission];
        [_phoneClient registerPush];
    }
#endif
    [self.view addSubview:_stageLabel];
    [self.view addSubview:_spinner];
    [self.view addSubview:_tipLabel];
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _streamView;
}

#if !TARGET_OS_TV
- (void)scrollViewDidZoom:(UIScrollView *)scrollView {
    // Two fingers pan the picture only while it is zoomed in; at 1x they scroll the host
    scrollView.scrollEnabled = scrollView.zoomScale > 1.01;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    // Pinch-to-zoom keeps working alongside the two-finger scroll
    return gestureRecognizer == _twoFingerScrollRecognizer || other == _twoFingerScrollRecognizer;
}

- (void)twoFingerScroll:(UIPanGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _lastTwoFingerTranslation = CGPointZero;
        // Scrolling acts on whatever is under the pointer, so put it between the two fingers
        // (a phone ignores the wheel unless the pointer is over something scrollable).
        if (_scrollView.zoomScale <= 1.01) {
            [_streamView updateCursorLocation:[gesture locationInView:_streamView] isMouse:NO];
        }
        return;
    }
    if (gesture.state != UIGestureRecognizerStateChanged || _scrollView.zoomScale > 1.01) {
        return;
    }
    // Same scale as a trackpad's continuous scroll (StreamView mouseWheelMovedContinuous):
    // a full screen height of travel is 20 notches. Fingers drag the content, as on iOS.
    CGPoint t = [gesture translationInView:self.view];
    const CGFloat notch = 120 * 20;
    short dy = (short)((t.y - _lastTwoFingerTranslation.y) / self.view.bounds.size.height * notch);
    short dx = (short)((t.x - _lastTwoFingerTranslation.x) / self.view.bounds.size.width * notch);
    if (dy != 0) {
        LiSendHighResScrollEvent(dy);
        _lastTwoFingerTranslation.y = t.y;
    }
    if (dx != 0) {
        LiSendHighResHScrollEvent(-dx);
        _lastTwoFingerTranslation.x = t.x;
    }
}

/// Swipe up from the bottom edge on a phone host: a quick flick goes home (F13), a swipe that
/// pauses before letting go opens the app switcher (F14), as on the phone itself. The gateway
/// bridge turns F13/F14 into the phone action (see ios_bridge phone_keys).
- (void)phoneBottomEdgeSwiped:(UIScreenEdgePanGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) {
        return;
    }
    CGPoint t = [gesture translationInView:self.view];
    CGPoint v = [gesture velocityInView:self.view];
    if (t.y > -40) {
        return;   // barely moved: not a swipe
    }
    BOOL switcher = fabs(v.y) < 300;
    Log(LOG_I, @"Phone bottom-edge swipe: %s", switcher ? "app switcher" : "home");
    // Through the gateway like the keys, so it is checked and confirmed; F13/F14 if it cannot be asked
    [self performPhoneAction:switcher ? @"apps" : @"home" fallbackKey:switcher ? 0x7D : 0x7C];
}
#endif

#if !TARGET_OS_TV
- (NSString *)realTouchKey {
    return [@"TracePort.realTouch." stringByAppendingString:_streamConfig.hostUuid ?: _streamConfig.host];
}

/// On unless turned off: it is the way that does not miss.
- (BOOL)realTouchPreference {
    id saved = [[NSUserDefaults standardUserDefaults] objectForKey:[self realTouchKey]];
    return saved == nil ? YES : [saved boolValue];
}

- (void)setUpRealTouch {
    _phoneTouch = [[PhoneTouchHandler alloc] initWithView:_streamView client:_phoneClient];
    __weak StreamFrameViewController *weakSelf = self;
    _phoneTouch.onResult = ^(NSDictionary *result) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (result == nil) {
            [strongSelf showPhoneToast:@"✗ Touch did not reach the gateway" ok:NO];
            return;
        }
        if ([result[@"ok"] boolValue]) {
            return;   // the phone moving is the answer
        }
        NSString *why = [result[@"error"] isKindOfClass:[NSString class]] ? result[@"error"] : @"";
        if ([result[@"fallback"] boolValue]) {
            // WebDriverAgent went away under us: the pointer still works, so use it until it is back
            [strongSelf gatewayTouchesAvailable:NO];
        }
        [strongSelf showPhoneToast:[@"✗ Touch  " stringByAppendingString:why] ok:NO];
    };
    [self applyTouchRouting];
}

/// The key line's Touch key.
- (void)toggleRealTouch {
    _realTouchWanted = !_realTouchWanted;
    [[NSUserDefaults standardUserDefaults] setBool:_realTouchWanted forKey:[self realTouchKey]];
    [self applyTouchRouting];
    NSString *what = !_realTouchWanted ? @"Pointer"
                   : _gatewayTouches ? @"Real touch"
                                     : @"Real touch — waiting for WebDriverAgent, pointer until then";
    [self showPhoneToast:what ok:YES];
}

/// One of the phone's own actions, asked of the gateway, which does it, checks it took and says
/// so. A gateway that cannot be asked gets the F13–F23 key its bridge also understands.
- (void)performPhoneAction:(NSString *)action fallbackKey:(short)fallbackKey {
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    if ([action isEqualToString:@"touchmode"]) {
        [self toggleRealTouch];
        return;
    }
    if ([action isEqualToString:@"statusbar"]) {
        [self toggleRealStatusBar];
        return;
    }
    __weak StreamFrameViewController *weakSelf = self;
    [_phoneClient perform:action completion:^(NSDictionary *result) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (result == nil) {
            if (fallbackKey != 0) {
                [KeyboardSupport sendChordWithVirtualKey:fallbackKey modifierFlags:0];
            }
            [strongSelf showPhoneToast:@"Sent (gateway did not confirm)" ok:YES];
            return;
        }
        NSString *label = [result[@"label"] isKindOfClass:[NSString class]] ? result[@"label"] : action;
        if ([result[@"ok"] boolValue]) {
            [strongSelf showPhoneToast:[@"✓ " stringByAppendingString:label] ok:YES];
        } else {
            NSString *why = [result[@"error"] isKindOfClass:[NSString class]] ? result[@"error"] : @"";
            [strongSelf showPhoneToast:[NSString stringWithFormat:@"✗ %@  %@", label, why] ok:NO];
            [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeError];
        }
    }];
}

/// The phone's real status bar, or the capture that keeps every app working (gateway capmode.rs,
/// 2026-12-03). The gateway's USB capture tells the phone it is a QuickTime recording: apps cannot
/// use it as a second screen, but the status bar shows demo values (9:41, full battery). Turning
/// that off shows the real ones, and lets apps such as YouTube Studio move onto the capture (a
/// black screen here) and stops the system video player. So it is asked first, and the gateway
/// turns it back by itself when this stream ends.
- (void)toggleRealStatusBar {
    if (_phoneClient == nil) {
        return;
    }
    if ([_captureMode isEqualToString:@"display"]) {
        [self setCaptureMode:@"recorder"];
        return;
    }
    UIAlertController *ask = [UIAlertController alertControllerWithTitle:@"Show the real status bar?"
                                                                 message:@"Time and battery become real. Meanwhile some apps (YouTube Studio) may show a black screen and system video may not play. Tap Bar again to go back; it goes back by itself when you disconnect."
                                                          preferredStyle:UIAlertControllerStyleAlert];
    __weak StreamFrameViewController *weakSelf = self;
    [ask addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [ask addAction:[UIAlertAction actionWithTitle:@"Show" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [weakSelf setCaptureMode:@"display"];
    }]];
    [self presentViewController:ask animated:YES completion:nil];
}

- (void)setCaptureMode:(NSString *)mode {
    __weak StreamFrameViewController *weakSelf = self;
    [_phoneClient setCaptureMode:mode completion:^(NSDictionary *result) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        NSString *now = [result[@"mode"] isKindOfClass:[NSString class]] ? result[@"mode"] : nil;
        if (now == nil) {
            NSString *why = [result[@"error"] isKindOfClass:[NSString class]] ? result[@"error"] : @"the gateway did not answer";
            [strongSelf showPhoneToast:[@"✗ Status bar  " stringByAppendingString:why] ok:NO];
            return;
        }
        strongSelf->_captureMode = now;
        [strongSelf showPhoneToast:[now isEqualToString:@"display"] ? @"✓ Real status bar" : @"✓ Every app works (status bar shows 9:41)" ok:YES];
    }];
}

- (void)buildPhoneToast {
    _phoneToast = [[UILabel alloc] init];
    _phoneToast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _phoneToast.textColor = UIColor.whiteColor;
    _phoneToast.textAlignment = NSTextAlignmentCenter;
    _phoneToast.numberOfLines = 2;
    _phoneToast.layer.cornerRadius = 14;
    _phoneToast.layer.masksToBounds = YES;
    _phoneToast.alpha = 0;
    _phoneToast.userInteractionEnabled = NO;
    _phoneToast.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:_phoneToast];
    // Near the top, under the island: the key line and the keyboard take the bottom
    [NSLayoutConstraint activateConstraints:@[
        [_phoneToast.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_phoneToast.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [_phoneToast.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor constant:-32],
        [_phoneToast.heightAnchor constraintGreaterThanOrEqualToConstant:28],
    ]];
}

- (void)showPhoneToast:(NSString *)text ok:(BOOL)ok {
    if (_phoneToast == nil) {
        return;
    }
    [self.view bringSubviewToFront:_phoneToast];
    _phoneToast.text = [NSString stringWithFormat:@"  %@  ", text];
    _phoneToast.backgroundColor = ok ? [UIColor colorWithWhite:0.15 alpha:0.9]
                                     : [UIColor colorWithRed:0.55 green:0.1 blue:0.1 alpha:0.92];
    _phoneToast.alpha = 1;
    NSUInteger generation = ++_phoneToastGeneration;
    // A failure stays long enough to read the reason
    __weak StreamFrameViewController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((ok ? 1.2 : 3.5) * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil || generation != strongSelf->_phoneToastGeneration) {
            return;
        }
        [UIView animateWithDuration:0.3 animations:^{ strongSelf->_phoneToast.alpha = 0; }];
    });
}

/// What the gateway says needs a person (alerts.rs). Shown when the set changes: a new one in red
/// with its text, and a short note once all have cleared.
- (void)gatewayAlerts:(id)alerts {
    if (![alerts isKindOfClass:[NSArray class]]) {
        return;
    }
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    NSDictionary *newest = nil;
    for (id a in (NSArray *)alerts) {
        if (![a isKindOfClass:[NSDictionary class]] || ![a[@"key"] isKindOfClass:[NSString class]]) {
            continue;
        }
        [keys addObject:a[@"key"]];
        if (![_gatewayAlertKeys containsObject:a[@"key"]]) {
            newest = a;
        }
    }
    NSArray<NSString *> *before = _gatewayAlertKeys ?: @[];
    _gatewayAlertKeys = keys;
    if (newest != nil) {
        NSString *title = [newest[@"title"] isKindOfClass:[NSString class]] ? newest[@"title"] : @"";
        NSString *body = [newest[@"body"] isKindOfClass:[NSString class]] ? newest[@"body"] : @"";
        [self showPhoneToast:[NSString stringWithFormat:@"⚠︎ %@\n%@", title, body] ok:NO];
    } else if (keys.count == 0 && before.count > 0) {
        [self showPhoneToast:@"✓ Gateway back to normal" ok:YES];
    }
}

/// A system prompt on the phone — {id, title, message, buttons} from the call poll, or nil — asked
/// here as a native dialog.
///
/// iOS keeps privacy prompts out of the USB picture: on 2026-11-30 the iPhone 17 put up "Allow
/// “Weather” to use your location?" and the stream showed only the Weather app, dimmed, with no
/// dialog on it. Every tap landed on the invisible prompt's backdrop, Home did nothing, and the
/// phone looked frozen for seven minutes. The gateway now finds such prompts through WebDriverAgent,
/// shows a screenshot of them in the picture, and reports them here, so they can be answered
/// either way. A prompt answered on the picture (or that the phone dropped) closes this dialog.
///
/// Off unless turned on in Settings (Phone Prompts; the user, 2026-11-30): the picture already
/// shows the prompt and a tap there answers it, so the dialog is the second way, and a dialog
/// popping over the stream is in the way when the picture would have done.
- (void)gatewayPrompt:(id)prompt {
    if (![PhoneActionClient asksPromptsHere]) {
        return;
    }
    NSDictionary *p = [prompt isKindOfClass:[NSDictionary class]] ? prompt : nil;
    NSNumber *promptId = [p[@"id"] isKindOfClass:[NSNumber class]] ? p[@"id"] : nil;
    NSMutableArray<NSString *> *buttons = [NSMutableArray array];
    for (id b in [p[@"buttons"] isKindOfClass:[NSArray class]] ? p[@"buttons"] : @[]) {
        if ([b isKindOfClass:[NSString class]] && [(NSString *)b length] > 0) {
            [buttons addObject:b];
        }
    }
    if (promptId == nil || buttons.count == 0) {
        p = nil;
    }
    // Ours is up for a prompt that has gone or been replaced: answered on the picture, or on the phone
    if (_promptDialog != nil && (p == nil || ![_promptDialogId isEqualToNumber:promptId])) {
        UIAlertController *dialog = _promptDialog;
        _promptDialog = nil;
        _promptDialogId = nil;
        if (self.presentedViewController == dialog) {
            [dialog dismissViewControllerAnimated:YES completion:nil];
        }
    }
    if (p == nil || _promptDialog != nil || [_promptsDone containsObject:promptId]) {
        return;
    }
    // Something else is up (the stream's menu, a connection alert): ask at a later poll instead of
    // stacking on top of it
    if (self.presentedViewController != nil || self.view.window == nil) {
        return;
    }
    if (_promptsDone == nil) {
        _promptsDone = [NSMutableSet set];
    }
    NSString *title = [p[@"title"] isKindOfClass:[NSString class]] ? p[@"title"] : @"The phone is asking";
    NSString *message = [p[@"message"] isKindOfClass:[NSString class]] ? p[@"message"] : nil;
    UIAlertController *dialog = [UIAlertController alertControllerWithTitle:title
                                                                    message:message
                                                             preferredStyle:UIAlertControllerStyleAlert];
    __weak StreamFrameViewController *weakSelf = self;
    // The phone's buttons, in its order
    for (NSString *label in buttons) {
        [dialog addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf pressPromptButton:label promptId:promptId];
        }]];
    }
    // Closes only this dialog: the prompt stays on the phone, and in the picture
    [dialog addAction:[UIAlertAction actionWithTitle:@"Leave it" style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        strongSelf->_promptDialog = nil;
        strongSelf->_promptDialogId = nil;
        [strongSelf->_promptsDone addObject:promptId];
    }]];
    _promptDialog = dialog;
    _promptDialogId = promptId;
    [self presentViewController:dialog animated:YES completion:nil];
}

- (void)pressPromptButton:(NSString *)label promptId:(NSNumber *)promptId {
    _promptDialog = nil;
    _promptDialogId = nil;
    // Not asked again while the press is on its way (the next polls still see the prompt)
    [_promptsDone addObject:promptId];
    __weak StreamFrameViewController *weakSelf = self;
    [_phoneClient answerPrompt:promptId button:label completion:^(NSDictionary *result) {
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        if (result != nil && [result[@"ok"] boolValue]) {
            [strongSelf showPhoneToast:[@"✓ " stringByAppendingString:label] ok:YES];
            return;
        }
        NSString *why = [result[@"error"] isKindOfClass:[NSString class]] ? result[@"error"]
                      : (result == nil ? @"The answer did not reach the gateway" : @"The gateway could not press it");
        [strongSelf showPhoneToast:[@"✗ " stringByAppendingString:why] ok:NO];
        // still there: ask again at the next poll
        [strongSelf->_promptsDone removeObject:promptId];
    }];
}

/// The phone's prompt dialog gives way to anything else this view presents: a dropped connection's
/// alert must not be lost behind it, since its OK is what leaves the stream.
- (void)presentViewController:(UIViewController *)viewControllerToPresent animated:(BOOL)flag completion:(void (^)(void))completion {
    UIAlertController *dialog = _promptDialog;
    if (dialog != nil && viewControllerToPresent != dialog && self.presentedViewController == dialog) {
        _promptDialog = nil;
        _promptDialogId = nil;
        [dialog dismissViewControllerAnimated:NO completion:^{
            [super presentViewController:viewControllerToPresent animated:flag completion:completion];
        }];
        return;
    }
    [super presentViewController:viewControllerToPresent animated:flag completion:completion];
}

- (void)gatewayTouchesAvailable:(BOOL)available {
    if (available == _gatewayTouches) {
        return;
    }
    _gatewayTouches = available;
    [self applyTouchRouting];
    if (_realTouchWanted) {
        [self showPhoneToast:available ? @"Real touch ready" : @"Real touch paused — WebDriverAgent is down, using the pointer"
                           ok:available];
    }
}

- (void)applyTouchRouting {
    _streamView.realTouchHandler = (_realTouchWanted && _gatewayTouches) ? _phoneTouch : nil;
}

/// Asks the gateway every few seconds whether it can replay touches right now (WebDriverAgent
/// running), so real touch steps aside for the pointer while it cannot. A gateway that does not
/// answer changes nothing: it may simply predate the action port.
- (void)startPhoneStatus {
    __weak StreamFrameViewController *weakSelf = self;
    void (^refresh)(void) = ^{
        StreamFrameViewController *strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        [strongSelf->_phoneClient fetchStatus:^(NSDictionary *status) {
            StreamFrameViewController *again = weakSelf;
            if (again == nil || status == nil) {
                return;
            }
            NSDictionary *capture = [status[@"capture"] isKindOfClass:[NSDictionary class]] ? status[@"capture"] : nil;
            if ([capture[@"mode"] isKindOfClass:[NSString class]]) {
                again->_captureMode = capture[@"mode"];
            }
            BOOL wda = [status[@"wda"] boolValue];
            [again gatewayTouchesAvailable:wda && [status[@"touch"] boolValue]];
            [again gatewayAlerts:status[@"alerts"]];
        }];
    };
    refresh();
    _phoneStatusTimer = [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *timer) {
        refresh();
    }];
    // Calls ring here within a second while streaming, push or no push (PhoneCallCenter)
    _phoneCallTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
        StreamFrameViewController *strongSelf = weakSelf;
        PhoneActionClient *client = strongSelf != nil ? strongSelf->_phoneClient : nil;
        // On a slow link a poll can take seconds (each one is a new TLS handshake); stacking more
        // on top only makes every one of them time out (11-01: 150 in 45 min over cellular)
        if (client == nil || strongSelf->_callPollPending) {
            return;
        }
        strongSelf->_callPollPending = YES;
        [client fetchCall:^(NSDictionary *call) {
            StreamFrameViewController *again = weakSelf;
            if (again != nil) {
                again->_callPollPending = NO;
                if (call != nil && [call[@"state"] isKindOfClass:[NSString class]]) {
                    again->_gatewayCallState = call[@"state"];
                    [again followCall];
                }
                if (call != nil) {
                    [again gatewayPrompt:call[@"prompt"]];
                }
            }
            if (call != nil) {
                [[PhoneCallCenter shared] streamSawCalls:call gateway:client.base];
            }
        }];
    }];
}
#endif

- (void)willMoveToParentViewController:(UIViewController *)parent {
    // Only cleanup when we're being destroyed
    if (parent == nil) {
#if !TARGET_OS_TV
        [_phoneStatusTimer invalidate];
        _phoneStatusTimer = nil;
        [_phoneCallTimer invalidate];
        _phoneCallTimer = nil;
        [_phoneClient invalidate];
        _phoneClient = nil;
        [_micUplink stop];
#endif
        [_controllerSupport cleanup];
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        [_streamMan stopStream];
        if (_inactivityTimer != nil) {
            [_inactivityTimer invalidate];
            _inactivityTimer = nil;
        }
        [[NSNotificationCenter defaultCenter] removeObserver:self];
    }
}

#if 0
- (void)keyboardWillShow:(NSNotification *)notification {
    _keyboardSize = [[[notification userInfo] objectForKey:UIKeyboardFrameBeginUserInfoKey] CGRectValue].size;

    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height -= self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}

-(void)keyboardWillHide:(NSNotification *)notification {
    // NOTE: UIKeyboardFrameEndUserInfoKey returns a different keyboard size
    // than UIKeyboardFrameBeginUserInfoKey, so it's unsuitable for use here
    // to undo the changes made by keyboardWillShow.
    
    [UIView animateWithDuration:0.3 animations:^{
        CGRect frame = self->_scrollView.frame;
        frame.size.height += self->_keyboardSize.height;
        self->_scrollView.frame = frame;
    }];
}
#endif

- (void)updateStatsOverlay {
    NSString* overlayText = [self->_streamMan getStatsOverlayText];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateOverlayText:overlayText];
    });
}

- (void)updateOverlayText:(NSString*)text {
    if (_overlayView == nil) {
        _overlayView = [[UITextView alloc] init];
#if !TARGET_OS_TV
        [_overlayView setEditable:NO];
#endif
        [_overlayView setUserInteractionEnabled:NO];
        [_overlayView setSelectable:NO];
        [_overlayView setScrollEnabled:NO];
        
        // HACK: If not using stats overlay, center the text
        if (_statsUpdateTimer == nil) {
            [_overlayView setTextAlignment:NSTextAlignmentCenter];
        }
        
        [_overlayView setTextColor:[UIColor lightGrayColor]];
        [_overlayView setBackgroundColor:[UIColor blackColor]];
#if TARGET_OS_TV
        [_overlayView setFont:[UIFont systemFontOfSize:24]];
#else
        [_overlayView setFont:[UIFont systemFontOfSize:12]];
#endif
        [_overlayView setAlpha:0.5];
        [self.view addSubview:_overlayView];
    }
    
    if (text != nil) {
        // We set our bounds to the maximum width in order to work around a bug where
        // sizeToFit interacts badly with the UITextView's line breaks, causing the
        // width to get smaller and smaller each time as more line breaks are inserted.
        [_overlayView setBounds:CGRectMake(self.view.frame.origin.x,
                                           _overlayView.frame.origin.y,
                                           self.view.frame.size.width,
                                           _overlayView.frame.size.height)];
        [_overlayView setText:text];
        [_overlayView sizeToFit];
        [_overlayView setCenter:CGPointMake(self.view.frame.size.width / 2, _overlayView.frame.size.height / 2)];
        [_overlayView setHidden:NO];
    }
    else {
        [_overlayView setHidden:YES];
    }
}

- (void) returnToMainFrame {
    // Reset display mode back to default
    [self updatePreferredDisplayMode:NO];
    
    [_statsUpdateTimer invalidate];
    _statsUpdateTimer = nil;
    
    [self.navigationController popToRootViewControllerAnimated:YES];
}

// This will fire if the user opens control center or gets a low battery message
- (void)applicationWillResignActive:(NSNotification *)notification {
    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
    }
    if ([VideoDecoderRenderer pictureInPicturePossible] || [VideoDecoderRenderer pictureInPictureActive]) {
        // Leaving for another app shrinks the stream into Picture in Picture; nothing to end
        _inactivityTimer = nil;
        return;
    }
    
#if !TARGET_OS_TV
    // Terminate the stream if the app is inactive for 60 seconds
    Log(LOG_I, @"Starting inactivity termination timer");
    _inactivityTimer = [NSTimer scheduledTimerWithTimeInterval:60
                                                      target:self
                                                    selector:@selector(inactiveTimerExpired:)
                                                    userInfo:nil
                                                     repeats:NO];
#endif
}

- (void)backgroundCheck:(NSTimer *)timer {
#if !TARGET_OS_TV
    BOOL inCall = (_gatewayCallState != nil && ![_gatewayCallState isEqualToString:@"idle"]) || _micUplink.running;
#else
    BOOL inCall = NO;
#endif
    if ([VideoDecoderRenderer pictureInPictureActive] || inCall) {
        return;
    }
    Log(LOG_I, @"In the background with no Picture in Picture and no call; ending the stream");
    [timer invalidate];
    _inactivityTimer = nil;
    [self returnToMainFrame];
}

- (void)inactiveTimerExpired:(NSTimer*)timer {
    Log(LOG_I, @"Terminating stream after inactivity");

    [self returnToMainFrame];
    
    _inactivityTimer = nil;
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    // Back in the app: the stream goes full screen again
    [VideoDecoderRenderer stopPictureInPicture];

    // Stop the background timer, since we're foregrounded again
    if (_inactivityTimer != nil) {
        Log(LOG_I, @"Stopping inactivity timer after becoming active again");
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }
}

// This fires when the home button is pressed
- (void)applicationDidEnterBackground:(UIApplication *)application {
    if ([VideoDecoderRenderer pictureInPicturePossible] || [VideoDecoderRenderer pictureInPictureActive]) {
        // Picture in Picture keeps the stream (and the connection) going while the app is away.
        // Locking the screen lands here too, with no Picture in Picture: check every minute and
        // end the stream unless it is on screen or a call is going on (11-01: a locked phone
        // kept streaming for 6 hours, asking for a keyframe every few seconds).
        Log(LOG_I, @"Backgrounded with Picture in Picture possible; keeping the stream while it is in use (iOS audio buffer %.1f ms)",
            [AVAudioSession sharedInstance].IOBufferDuration * 1000);
        if (_inactivityTimer != nil) {
            [_inactivityTimer invalidate];
        }
        _inactivityTimer = [NSTimer scheduledTimerWithTimeInterval:60
                                                            target:self
                                                          selector:@selector(backgroundCheck:)
                                                          userInfo:nil
                                                           repeats:YES];
        return;
    }
    Log(LOG_I, @"Terminating stream immediately for backgrounding");

    if (_inactivityTimer != nil) {
        [_inactivityTimer invalidate];
        _inactivityTimer = nil;
    }
    
    [self returnToMainFrame];
}

- (void)pictureInPictureClosed:(NSNotification *)notification {
#if !TARGET_OS_TV
    // Not during a call: the stream is the call's sound and its microphone. On 2026-12-13 the small
    // picture went away twice within two seconds of appearing (22:46:33, 23:00:49), the second time
    // in the middle of a call, which went on at home with nobody able to hear or speak. The check
    // that runs every minute in the background (backgroundCheck:) ends the stream once the call is
    // over.
    if ((_gatewayCallState != nil && ![_gatewayCallState isEqualToString:@"idle"]) || _micUplink.running) {
        Log(LOG_I, @"Picture in Picture closed while away, during a call; keeping the stream for its sound and microphone");
        return;
    }
#endif
    Log(LOG_I, @"Picture in Picture closed while away; ending the stream");
    [self returnToMainFrame];
}

/// A continuous gesture calls its action on every state change (began, each move, ended), so
/// acting on all of them ended the stream three to six times per swipe. Once, when it begins —
/// the same moment the first of those calls used to land, so it feels the same.
- (void)edgeSwiped:(UIScreenEdgePanGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) {
        return;
    }
    Log(LOG_I, @"User swiped to end stream");
    
    [self returnToMainFrame];
}

#if !TARGET_OS_TV
- (void)showMicButton {
    if (_micButton != nil) return;
    _micButton = [TPMicButton buttonWithType:UIButtonTypeCustom];
    CGFloat size = 52;
    _micButton.bounds = CGRectMake(0, 0, size, size);
    _micButton.layer.cornerRadius = size / 2;
    _micButton.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.35].CGColor;
    _micButton.layer.borderWidth = 1;
    _micButton.accessibilityLabel = @"Microphone";
    [_micButton addTarget:self action:@selector(micButtonTapped) forControlEvents:UIControlEventTouchUpInside];
    // Dragged to where the thumb is; it stays there (per orientation of the picture it would be
    // one more thing to get wrong: one place, as a fraction of the view).
    [_micButton addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(micButtonDragged:)]];
    [self updateMicButton];
    _micButton.hidden = ![Connection isMicButtonShown];
    [self.view addSubview:_micButton];
    [self placeMicButton];
}

/// Where the button sits: where it was last dragged to, else the top right corner. Kept inside
/// the safe area whatever the view's size has become.
- (void)placeMicButton {
    if (_micButton == nil) return;
    CGRect area = UIEdgeInsetsInsetRect(self.view.bounds, self.view.safeAreaInsets);
    CGFloat half = _micButton.bounds.size.width / 2 + 8;
    area = CGRectInset(area, half, half);
    if (area.size.width <= 0 || area.size.height <= 0) return;
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:@"micButtonPlace"];
    CGPoint c = CGPointMake(CGRectGetMaxX(area) - 4, CGRectGetMinY(area));
    if (saved.count == 2) {
        c = CGPointMake(self.view.bounds.size.width * [saved[0] doubleValue], self.view.bounds.size.height * [saved[1] doubleValue]);
    }
    c.x = MIN(MAX(c.x, CGRectGetMinX(area)), CGRectGetMaxX(area));
    c.y = MIN(MAX(c.y, CGRectGetMinY(area)), CGRectGetMaxY(area));
    _micButton.center = c;
}

- (void)micButtonDragged:(UIPanGestureRecognizer *)pan {
    CGPoint by = [pan translationInView:self.view];
    [pan setTranslation:CGPointZero inView:self.view];
    CGSize view = self.view.bounds.size;
    if (view.width <= 0 || view.height <= 0) return;
    CGPoint c = CGPointMake(_micButton.center.x + by.x, _micButton.center.y + by.y);
    [[NSUserDefaults standardUserDefaults] setObject:@[@(c.x / view.width), @(c.y / view.height)] forKey:@"micButtonPlace"];
    [self placeMicButton];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self placeMicButton];
}

/// Shown or hidden from the key bar's menu. Only the button: the microphone keeps doing whatever
/// it was doing, so hiding it mid-call does not cut your voice off.
- (void)micButtonShownChanged {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self micButtonShownChanged]; });
        return;
    }
    _micButton.hidden = ![Connection isMicButtonShown];
}

/// On: a white microphone on red, which reads as "live" at a glance over any picture. Off: struck
/// through on a dark disc. Being turned on: red already, paler — the touch has been taken.
- (void)updateMicButton {
    BOOL on = _micUplink.running;
    BOOL comingOn = _micBusy && !on;
    UIImageSymbolConfiguration *shape = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];
    [_micButton setImage:[UIImage systemImageNamed:(on || comingOn) ? @"mic.fill" : @"mic.slash.fill" withConfiguration:shape]
                forState:UIControlStateNormal];
    _micButton.tintColor = [UIColor whiteColor];
    _micButton.backgroundColor = on ? [UIColor systemRedColor]
                               : comingOn ? [[UIColor systemRedColor] colorWithAlphaComponent:0.55]
                               : [UIColor colorWithWhite:0 alpha:0.55];
    _micButton.accessibilityValue = on ? @"On" : @"Off";
}

/// One touch, one change. Turning the microphone on takes about half a second (the audio session
/// changes category and the engine starts), on the main thread, and the button used to change
/// only when that was done: a second tap made meanwhile was delivered afterwards and turned it off
/// again. On 2026-12-13 that undid two of four tries (on 22:44:27.0, off 22:44:27.6; on 23:00:30.5,
/// off 23:00:31.0). Now the button changes at the touch, and touches while it is busy or in the
/// 0.7 s after are dropped.
- (void)micButtonTapped {
    if (_micBusy || CACurrentMediaTime() - _micSettledAt < 0.7) return;
    BOOL on = !_micUplink.running;
    // off by hand during a call stays off for that call; on by hand during one is for that call
    _micOffForThisCall = !on && _callActive;
    _micForCall = on && _callActive;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    [self setMic:on quietly:NO];
}

/// `quietly`: not asked for by a touch (followCall), so a failure is logged, not put in a dialog.
- (void)setMic:(BOOL)on quietly:(BOOL)quietly {
    if (_micBusy || on == _micUplink.running) return;
    _micBusy = YES;
    [self updateMicButton];
    if (!on) {
        [_micUplink stop];
        [self micSettled];
        return;
    }
    [[AVAudioSession sharedInstance] requestRecordPermission:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *err = nil;
            if (!granted) {
                err = @"Microphone access is off. Turn it on in Settings > TracePort.";
            } else {
                if (self->_micUplink == nil) {
                    self->_micUplink = [[TPMicUplink alloc] init];
                    __weak typeof(self) weakSelf = self;
                    self->_micUplink.onEar = ^(BOOL atEar) { [weakSelf coverForEar:atEar]; };
                }
                self->_micUplink.micPort = TPMicPortForHttps(self.streamConfig.httpsPort);
                err = [self->_micUplink startWithHost:self.streamConfig.host];
            }
            if (err != nil && quietly) {
                Log(LOG_W, @"Mic uplink: not turned on for the call: %@", err);
            } else if (err != nil) {
                [self showMicError:err];
            }
            [self micSettled];
        });
    }];
}

- (void)micSettled {
    _micBusy = NO;
    _micSettledAt = CACurrentMediaTime();
    [self updateMicButton];
}

/// **The microphone follows the call.** A call in progress on the phone at home (answered from
/// TracePort, answered or dialled on the phone's own screen through the stream, or already under
/// way when the stream opens) turns the microphone on, and its end turns it off. It used to wait
/// for the button every time: on 2026-12-13 that took 30 s after answering, 27 s after coming back
/// to the call, and had to be done again each time the stream was opened anew.
///
/// Turned off by hand during a call, it stays off until that call is over. A microphone turned on
/// with no call (to dictate, say) stays on until it is turned off or a call has come and gone.
///
/// Called with every call poll (once a second). "ringing" changes nothing either way: a second
/// call ringing during the first must not hang the microphone up.
- (void)followCall {
    if ([_gatewayCallState isEqualToString:@"active"]) {
        _callIdlePolls = 0;
        if (!_callActive) {
            _callActive = YES;
            _micOffForThisCall = NO;
            _micForCall = _micUplink.running;
            Log(LOG_I, @"Calls: a call is in progress on the phone%@", _micUplink.running ? @" (microphone already on)" : @"");
        }
        // In the background the microphone cannot be started; not every second while it fails.
        if (!_micUplink.running && !_micBusy && !_micOffForThisCall && CACurrentMediaTime() - _micCallTriedAt >= 5
            && [UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            _micCallTriedAt = CACurrentMediaTime();
            _micForCall = YES;
            Log(LOG_I, @"Mic uplink: on for the call");
            [self setMic:YES quietly:YES];
        }
        return;
    }
    if (!_callActive || ![_gatewayCallState isEqualToString:@"idle"] || ++_callIdlePolls < 3) {
        return;
    }
    _callActive = NO;
    _micOffForThisCall = NO;
    Log(LOG_I, @"Calls: the call on the phone is over%@", _micForCall && _micUplink.running ? @"; microphone off" : @"");
    if (_micForCall && _micUplink.running) {
        [self setMic:NO quietly:YES];
    }
    _micForCall = NO;
}

/// At the ear: a black sheet over everything that takes every touch, and the backlight down, the
/// way the screen goes dark in a phone call. Away: as it was.
- (void)coverForEar:(BOOL)atEar {
    if (atEar) {
        if (_earCover != nil) return;
        UIView *host = self.view.window ?: self.view;
        _earCover = [[UIView alloc] initWithFrame:host.bounds];
        _earCover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _earCover.backgroundColor = [UIColor blackColor];
        _earCover.userInteractionEnabled = YES;
        _earCover.exclusiveTouch = YES;
        // If it ever goes dark when it should not: two taps bring the picture back.
        UITapGestureRecognizer *out = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(earCoverDoubleTapped)];
        out.numberOfTapsRequired = 2;
        [_earCover addGestureRecognizer:out];
        [host addSubview:_earCover];
        _earSavedBrightness = UIScreen.mainScreen.brightness;
        UIScreen.mainScreen.brightness = 0;
    } else {
        if (_earCover == nil) return;
        [_earCover removeFromSuperview];
        _earCover = nil;
        UIScreen.mainScreen.brightness = _earSavedBrightness;
    }
}

- (void)earCoverDoubleTapped {
    [_micUplink leaveEar];
}

- (void)showMicError:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Microphone"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
#endif

- (void) connectionStarted {
    Log(LOG_I, @"Connection started");
    dispatch_async(dispatch_get_main_queue(), ^{
        // Leave the spinner spinning until it's obscured by
        // the first frame of video.
        self->_stageLabel.hidden = YES;
        self->_tipLabel.hidden = YES;
        
        [self->_streamView showOnScreenControls];
#if !TARGET_OS_TV
        [self showMicButton];
#endif
        
        [self->_controllerSupport connectionEstablished];
        
        if (self->_settings.statsOverlay) {
            self->_statsUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:1.0f
                                                                       target:self
                                                                     selector:@selector(updateStatsOverlay)
                                                                     userInfo:nil
                                                                      repeats:YES];
        }
    });
}

- (void)connectionTerminated:(int)errorCode {
    Log(LOG_I, @"Connection terminated: %d", errorCode);
    
    unsigned int portFlags = LiGetPortFlagsFromTerminationErrorCode(errorCode);
    unsigned int portTestResults = LiTestClientConnectivity(CONN_TEST_SERVER, 443, portFlags);
    
    dispatch_async(dispatch_get_main_queue(), ^{
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        
        NSString* title;
        NSString* message;
        
        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
            title = @"Connection Error";
            message = @"Your device's network connection is blocking TracePort. Streaming may not work while connected to this network.";
        }
        else {
            switch (errorCode) {
                case ML_ERROR_GRACEFUL_TERMINATION:
                    [self returnToMainFrame];
                    return;
                    
                case ML_ERROR_NO_VIDEO_TRAFFIC:
                    title = @"Connection Error";
                    message = @"No video received from host.";
                    if (portFlags != 0) {
                        char failingPorts[256];
                        LiStringifyPortFlags(portFlags, "\n", failingPorts, sizeof(failingPorts));
                        message = [message stringByAppendingString:[NSString stringWithFormat:@"\n\nCheck your firewall and port forwarding rules for port(s):\n%s", failingPorts]];
                    }
                    break;
                    
                case ML_ERROR_NO_VIDEO_FRAME:
                    title = @"Connection Error";
                    message = @"Your network connection isn't performing well. Reduce your video bitrate setting or try a faster connection.";
                    break;
                    
                case ML_ERROR_UNEXPECTED_EARLY_TERMINATION:
                case ML_ERROR_PROTECTED_CONTENT:
                    title = @"Connection Error";
                    message = @"Something went wrong on your host PC when starting the stream.\n\nMake sure you don't have any DRM-protected content open on your host PC. You can also try restarting your host PC.\n\nIf the issue persists, try reinstalling your GPU drivers and GeForce Experience.";
                    break;
                    
                case ML_ERROR_FRAME_CONVERSION:
                    title = @"Connection Error";
                    message = @"The host PC reported a fatal video encoding error.\n\nTry disabling HDR mode, changing the streaming resolution, or changing your host PC's display resolution.";
                    break;
                    
                default:
                {
                    NSString* errorString;
                    if (abs(errorCode) > 1000) {
                        // We'll assume large errors are hex values
                        errorString = [NSString stringWithFormat:@"%08X", (uint32_t)errorCode];
                    }
                    else {
                        // Smaller values will just be printed as decimal (probably errno.h values)
                        errorString = [NSString stringWithFormat:@"%d", errorCode];
                    }
                    
                    title = @"Connection Terminated";
                    message = [NSString stringWithFormat: @"The connection was terminated\n\nError code: %@", errorString];
                    break;
                }
            }
        }
        
        UIAlertController* conTermAlert = [UIAlertController alertControllerWithTitle:title
                                                                              message:message
                                                                       preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:conTermAlert];
        [conTermAlert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [self returnToMainFrame];
        }]];
        [self presentViewController:conTermAlert animated:YES completion:nil];
    });

    [_streamMan stopStream];
}

- (void) stageStarting:(const char*)stageName {
    Log(LOG_I, @"Starting %s", stageName);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString* lowerCase = [NSString stringWithFormat:@"%s in progress...", stageName];
        NSString* titleCase = [[[lowerCase substringToIndex:1] uppercaseString] stringByAppendingString:[lowerCase substringFromIndex:1]];
        [self->_stageLabel setText:titleCase];
        [self->_stageLabel sizeToFit];
        self->_stageLabel.center = CGPointMake(self.view.frame.size.width / 2, self->_stageLabel.center.y);
    });
}

- (void) stageComplete:(const char*)stageName {
}

- (void) stageFailed:(const char*)stageName withError:(int)errorCode portTestFlags:(int)portTestFlags {
    Log(LOG_I, @"Stage %s failed: %d", stageName, errorCode);
    
    unsigned int portTestResults = LiTestClientConnectivity(CONN_TEST_SERVER, 443, portTestFlags);

    dispatch_async(dispatch_get_main_queue(), ^{
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        
        NSString* message = [NSString stringWithFormat:@"%s failed with error %d", stageName, errorCode];
        if (portTestFlags != 0) {
            char failingPorts[256];
            LiStringifyPortFlags(portTestFlags, "\n", failingPorts, sizeof(failingPorts));
            message = [message stringByAppendingString:[NSString stringWithFormat:@"\n\nCheck your firewall and port forwarding rules for port(s):\n%s", failingPorts]];
        }
        if (portTestResults != ML_TEST_RESULT_INCONCLUSIVE && portTestResults != 0) {
            message = [message stringByAppendingString:@"\n\nYour device's network connection is blocking TracePort. Streaming may not work while connected to this network."];
        }
        
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Connection Failed"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:alert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [self returnToMainFrame];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    });
    
    [_streamMan stopStream];
}

- (void) launchFailed:(NSString*)message {
    Log(LOG_I, @"Launch failed: %@", message);
    
    dispatch_async(dispatch_get_main_queue(), ^{
        // Allow the display to go to sleep now
        [UIApplication sharedApplication].idleTimerDisabled = NO;
        
        UIAlertController* alert = [UIAlertController alertControllerWithTitle:@"Connection Error"
                                                                       message:message
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [Utils addHelpOptionToDialog:alert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:^(UIAlertAction* action){
            [self returnToMainFrame];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor {
    Log(LOG_I, @"Rumble on gamepad %d: %04x %04x", controllerNumber, lowFreqMotor, highFreqMotor);
    
    [_controllerSupport rumble:controllerNumber lowFreqMotor:lowFreqMotor highFreqMotor:highFreqMotor];
}

- (void) rumbleTriggers:(uint16_t)controllerNumber leftTrigger:(uint16_t)leftTrigger rightTrigger:(uint16_t)rightTrigger {
    Log(LOG_I, @"Trigger rumble on gamepad %d: %04x %04x", controllerNumber, leftTrigger, rightTrigger);
    
    [_controllerSupport rumbleTriggers:controllerNumber leftTrigger:leftTrigger rightTrigger:rightTrigger];
}

- (void) setMotionEventState:(uint16_t)controllerNumber motionType:(uint8_t)motionType reportRateHz:(uint16_t)reportRateHz {
    Log(LOG_I, @"Set motion state on gamepad %d: %02x %u Hz", controllerNumber, motionType, reportRateHz);
    
    [_controllerSupport setMotionEventState:controllerNumber motionType:motionType reportRateHz:reportRateHz];
}

- (void) setControllerLed:(uint16_t)controllerNumber r:(uint8_t)r g:(uint8_t)g b:(uint8_t)b {
    Log(LOG_I, @"Set controller LED on gamepad %d: l%02x%02x%02x", controllerNumber, r, g, b);
    
    [_controllerSupport setControllerLed:controllerNumber r:r g:g b:b];
}

- (void)connectionStatusUpdate:(int)status {
    Log(LOG_W, @"Connection status update: %d", status);

    // The stats overlay takes precedence over these warnings
    if (_statsUpdateTimer != nil) {
        return;
    }
    
    dispatch_async(dispatch_get_main_queue(), ^{
        switch (status) {
            case CONN_STATUS_OKAY:
                [self updateOverlayText:nil];
                break;
                
            case CONN_STATUS_POOR:
                if (self->_streamConfig.bitRate > 5000) {
                    [self updateOverlayText:@"Slow connection to PC\nReduce your bitrate"];
                }
                else {
                    [self updateOverlayText:@"Poor connection to PC"];
                }
                break;
        }
    });
}

- (void) updatePreferredDisplayMode:(BOOL)streamActive {
#if TARGET_OS_TV
    if (@available(tvOS 11.2, *)) {
        UIWindow* window = [[[UIApplication sharedApplication] delegate] window];
        AVDisplayManager* displayManager = [window avDisplayManager];
        
        // This logic comes from Kodi and MrMC
        if (streamActive) {
            int dynamicRange;
            
            if (LiGetCurrentHostDisplayHdrMode()) {
                dynamicRange = 2; // HDR10
            }
            else {
                dynamicRange = 0; // SDR
            }
            
            AVDisplayCriteria* displayCriteria = [[AVDisplayCriteria alloc] initWithRefreshRate:[_settings.framerate floatValue]
                                                                              videoDynamicRange:dynamicRange];
            displayManager.preferredDisplayCriteria = displayCriteria;
        }
        else {
            // Switch back to the default display mode
            displayManager.preferredDisplayCriteria = nil;
        }
    }
#endif
}

- (void) setHdrMode:(bool)enabled {
    Log(LOG_I, @"HDR is now: %s", enabled ? "active" : "inactive");
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updatePreferredDisplayMode:YES];
    });
}

- (void) videoContentShown {
    [_spinner stopAnimating];
    [self.view setBackgroundColor:[UIColor blackColor]];
}

- (void)didReceiveMemoryWarning
{
    [super didReceiveMemoryWarning];
    // Dispose of any resources that can be recreated.
}

- (void)gamepadPresenceChanged {
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)mousePresenceChanged {
#if !TARGET_OS_TV
    if (@available(iOS 14.0, *)) {
        [self setNeedsUpdateOfPrefersPointerLocked];
    }
#endif
}

- (void) streamExitRequested {
    Log(LOG_I, @"Gamepad combo requested stream exit");
    
    [self returnToMainFrame];
}

- (void)userInteractionBegan {
    // Disable hiding home bar when user is interacting.
    // iOS will force it to be shown anyway, but it will
    // also discard our edges deferring system gestures unless
    // we willingly give up home bar hiding preference.
    _userIsInteracting = YES;
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

- (void)userInteractionEnded {
    // Enable home bar hiding again if conditions allow
    _userIsInteracting = NO;
#if !TARGET_OS_TV
    if (@available(iOS 11.0, *)) {
        [self setNeedsUpdateOfHomeIndicatorAutoHidden];
    }
#endif
}

#if !TARGET_OS_TV
// Require a confirmation when streaming to activate a system gesture
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures {
    return UIRectEdgeAll;
}

- (BOOL)prefersHomeIndicatorAutoHidden {
    if ([_controllerSupport getConnectedGamepadCount] > 0 &&
        [_streamView getCurrentOscState] == OnScreenControlsLevelOff &&
        _userIsInteracting == NO) {
        // Autohide the home bar when a gamepad is connected
        // and the on-screen controls are disabled. We can't
        // do this all the time because any touch on the display
        // will cause the home indicator to reappear, and our
        // preferredScreenEdgesDeferringSystemGestures will also
        // be suppressed (leading to possible errant exits of the
        // stream).
        return YES;
    }
    
    return NO;
}

- (BOOL)shouldAutorotate {
    return YES;
}

// Hold the phone the way the picture is shaped. The host list turns the
// device before pushing us (see beginStreamSegue), so the stream view is
// laid out once in the right shape and never rotates underneath the video.
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    if (self.streamConfig.height > self.streamConfig.width) {
        return UIInterfaceOrientationMaskPortrait;
    }
    return UIInterfaceOrientationMaskLandscape;
}

- (BOOL)prefersPointerLocked {
    // Pointer lock breaks the UIKit mouse APIs, which is a problem because
    // GCMouse is horribly broken on iOS 14.0 for certain mice. Only lock
    // the cursor if there is a GCMouse present.
    return [GCMouse mice].count > 0;
}
#endif

@end
