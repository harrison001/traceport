//
//  TPMicUplink.h
//  Moonlight
//
//  Sends this phone's microphone to the host, where TracePort's gateway feeds it into the remote
//  phone's call as its microphone (tools/tpgw/src/hfp/micrx.rs). Moonlight's protocol has no
//  microphone channel, so this is a separate UDP stream to port 48110 (or, for a host whose
//  Sunshine ports were moved, its https port + 26: see portForHttpsPort:): 'TPM1' + seq (u32 LE) +
//  flags (u32 LE, 0 = s16le mono 16 kHz) + 20 ms of audio. Voice processing gives echo
//  cancellation and noise suppression, which matters because the other party's voice is playing
//  from this phone's speaker.
//
//  One for the whole app (2026-12-20). It used to belong to the stream view, so a call answered
//  here had no microphone until its stream was open and had seen the call: on 2026-12-20 that was
//  5.3 s after the answer, and the caller, who had heard nothing, had left by then. Now the call
//  centre turns it on with the answer (PhoneCallCenter) and the stream view finds it on.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Posted on the main queue whenever the microphone goes on or off, whoever did it.
extern NSString *const TPMicUplinkChangedNotification;

@interface TPMicUplink : NSObject

+ (instancetype)shared;

/// Where a host takes this phone's microphone, from its https port.
+ (int)portForHttpsPort:(int)httpsPort;

/// On is what was asked for: between an interruption and the restart that follows it the engine
/// is down and the microphone is still "on".
@property (nonatomic, readonly) BOOL running;
/// Called on the main queue when the phone goes to the ear or comes away from it.
@property (nonatomic, copy, nullable) void (^onEar)(BOOL atEar);
/// UDP port on the host; set before starting (default 48110).
@property (nonatomic) int micPort;
/// Turned on by the call centre for a call answered here and not yet taken by a stream view: the
/// uuid of the host whose stream is to take it ("" when that is not known). nil otherwise.
@property (nonatomic, copy, nullable) NSString *waitingForHost;
/// The audio session is the microphone's (on, coming back, or being turned on this moment): the
/// stream's sound must not set its own category over it.
@property (atomic, readonly) BOOL holdsSession;

- (nullable NSString *)startWithHost:(NSString *)host;   // nil on success, otherwise why it failed
- (void)stop;
- (void)leaveEar;       // the owner says the phone is not at the ear after all
/// The audio session was taken away and is free again (a system call let go of it): if that
/// stopped the engine, start again now instead of when the missing packets are noticed.
- (void)comeBackIfDown:(NSString *)why;

@end

NS_ASSUME_NONNULL_END
