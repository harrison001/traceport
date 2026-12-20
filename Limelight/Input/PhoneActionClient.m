//
//  PhoneActionClient.m
//  Moonlight
//

#import "PhoneActionClient.h"
#import <Intents/Intents.h>
#import "CaretTracker.h"
#import "Utils.h"
#include <Limelight.h>
#import <UserNotifications/UserNotifications.h>
#import <PushKit/PushKit.h>
#import <CallKit/CallKit.h>
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import "TPMicUplink.h"

/// The gateway's action port sits this far above the host's TLS port, one per Sunshine instance.
static const unsigned short actionPortOffset = 200;

static NSString *const pushTokenKey = @"TracePortPushToken";
static NSString *const pushTokenNotification = @"TracePortPushTokenArrived";
static NSString *const voipTokenKey = @"TracePortVoipToken";
static NSString *const gatewaysKey = @"TracePortGateways";
/// Posted (object: host uuid) when an answered call wants that phone's stream opened.
NSString *const TracePortOpenHostNotification = @"TracePortOpenHost";
NSString *TracePortPendingCallHost = nil;

@interface PhoneActionClient () <NSURLSessionDelegate>
@end

static NSString *CallAppName(NSDictionary *call);

@implementation PhoneActionClient {
    NSString *_base;
    NSData *_serverCert;
    NSURLSession *_session;
}

- (instancetype)initWithHost:(NSString *)host
                   httpsPort:(unsigned short)httpsPort
                  serverCert:(nullable NSData *)serverCert {
    NSString *address = [Utils addressPortStringToAddress:host];
    // An IPv6 literal has to be bracketed in a URL, and Tailscale hands these out.
    if ([address containsString:@":"] && ![address hasPrefix:@"["]) {
        address = [NSString stringWithFormat:@"[%@]", address];
    }
    return [self initWithBase:[NSString stringWithFormat:@"https://%@:%u", address, (unsigned)(httpsPort + actionPortOffset)]
                   serverCert:serverCert];
}

- (instancetype)initWithBase:(NSString *)base serverCert:(nullable NSData *)serverCert {
    self = [super init];
    if (self == nil) {
        return nil;
    }
    _base = [base copy];
    _serverCert = [serverCert copy];

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    // An action is done, checked and possibly retried on the gateway before it answers: a dropped
    // key that has to be pressed again takes three or four seconds, a swipe that falls back to
    // another way longer still.
    configuration.timeoutIntervalForRequest = 15.0;
    _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(registerPush)
                                                 name:pushTokenNotification object:nil];
    return self;
}

+ (void)requestPushPermission {
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge)
                          completionHandler:^(BOOL granted, NSError *error) {
        if (!granted) {
            Log(LOG_I, @"Push: not allowed (%@)", error.localizedDescription ?: @"declined");
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [[UIApplication sharedApplication] registerForRemoteNotifications];
        });
    }];
}

+ (NSString *)hex:(NSData *)token {
    NSMutableString *hex = [NSMutableString stringWithCapacity:token.length * 2];
    const unsigned char *bytes = token.bytes;
    for (NSUInteger i = 0; i < token.length; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return hex;
}

+ (void)setPushToken:(NSData *)token {
    [[NSUserDefaults standardUserDefaults] setObject:[self hex:token] forKey:pushTokenKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:pushTokenNotification object:nil];
}

+ (void)setVoipToken:(NSData *)token {
    NSString *hex = [self hex:token];
    if ([hex isEqualToString:[[NSUserDefaults standardUserDefaults] stringForKey:voipTokenKey]]) {
        return;
    }
    [[NSUserDefaults standardUserDefaults] setObject:hex forKey:voipTokenKey];
    [[NSNotificationCenter defaultCenter] postNotificationName:pushTokenNotification object:nil];
    // gateways from earlier streams learn it now, not at the next stream
    [[self knownGateways] enumerateKeysAndObjectsUsingBlock:^(NSString *base, NSDictionary *g, BOOL *stop) {
        PhoneActionClient *c = [[PhoneActionClient alloc] initWithBase:base serverCert:g[@"cert"]];
        [c registerPush];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [c invalidate];
        });
    }];
}

+ (NSDictionary<NSString *, NSDictionary *> *)knownGateways {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:gatewaysKey];
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

// In the defaults like Sound and the mic button, not in the Core Data settings: one flag that only
// TracePort has is not worth a model migration
static NSString *const askPromptsKey = @"askPhonePrompts";

+ (BOOL)asksPromptsHere {
    return [[NSUserDefaults standardUserDefaults] boolForKey:askPromptsKey];
}

+ (void)setAsksPromptsHere:(BOOL)on {
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:askPromptsKey];
}

/// Remember this gateway for calls between streams.
- (void)remember {
    if (_serverCert == nil) {
        return;
    }
    NSMutableDictionary *all = [[PhoneActionClient knownGateways] mutableCopy];
    NSMutableDictionary *g = [@{@"cert": _serverCert} mutableCopy];
    NSString *uuid = self.hostUuid ?: all[_base][@"uuid"];
    if (uuid != nil) {
        g[@"uuid"] = uuid;
    }
    all[_base] = g;
    [[NSUserDefaults standardUserDefaults] setObject:all forKey:gatewaysKey];
}

/// Which of Apple's push services this build's token belongs to: development-signed builds carry a
/// provisioning profile that says so; App Store builds have none and use production.
+ (NSString *)pushEnvironment {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (data == nil) {
        return @"production";
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSRange key = [text rangeOfString:@"<key>aps-environment</key>"];
    if (key.location == NSNotFound) {
        return @"development";
    }
    NSString *rest = [text substringFromIndex:NSMaxRange(key)];
    return [rest rangeOfString:@"production"].location < [rest rangeOfString:@"</string>"].location ? @"production" : @"development";
}

- (void)registerPush {
    if (_session == nil) {
        return;
    }
    [self remember];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSArray *kinds = @[@[pushTokenKey, @"alert"], @[voipTokenKey, @"voip"]];
    for (NSArray *k in kinds) {
        NSString *token = [d stringForKey:k[0]];
        if (token == nil) {
            continue;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                        [NSURL URLWithString:[_base stringByAppendingString:@"/phone/push"]]];
        request.HTTPMethod = @"POST";
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        NSDictionary *body = @{@"token": token,
                               @"kind": k[1],
                               @"env": [PhoneActionClient pushEnvironment],
                               @"name": UIDevice.currentDevice.name ?: @""};
        request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        [self send:request completion:^(NSDictionary *result) {
            if (result != nil) {
                Log(LOG_I, @"Push: %@ token registered with the gateway (ready %@)", k[1], result[@"push_ready"]);
            }
        }];
    }
}

- (void)fetchCall:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/call"]]];
    request.timeoutInterval = 6.0; // the stream polls one at a time, so a slow answer is still worth waiting for
    [self send:request completion:completion];
}

- (void)openApp:(NSString *)source completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/open"]]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 15.0;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"app": source} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)dial:(NSString *)number completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/call"]]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 10.0;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"action": @"dial", @"number": number} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)callAction:(NSString *)action callId:(NSString *)callId completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/call"]]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 8.0;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"action": action, @"id": callId} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)answerPrompt:(NSNumber *)promptId button:(NSString *)button completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/prompt"]]];
    request.HTTPMethod = @"POST";
    // the gateway presses the button through WebDriverAgent and then looks whether the prompt went
    // away, which takes a few seconds on its own
    request.timeoutInterval = 15.0;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"id": promptId, @"button": button} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)invalidate {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_session invalidateAndCancel];
    _session = nil;
}

- (void)perform:(NSString *)action completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/action"]]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"name": action} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)touch:(NSArray<NSArray<NSNumber *> *> *)points completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/touch"]]];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"points": points} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)fetchCaret:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/caret"]]];
    request.timeoutInterval = 4.0;
    [self send:request completion:completion];
}

- (void)sendText:(NSString *)text enter:(BOOL)enter delete:(NSInteger)del completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/text"]]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 15.0;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"text": text ?: @"", @"enter": @(enter), @"delete": @(del)} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)setCaptureMode:(NSString *)mode completion:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/capture"]]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 8.0;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"mode": mode} options:0 error:nil];
    [self send:request completion:completion];
}

- (void)fetchStatus:(void (^)(NSDictionary *_Nullable))completion {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                                    [NSURL URLWithString:[_base stringByAppendingString:@"/phone/status"]]];
    // A status that takes longer than this is no use for deciding what to grey out
    request.timeoutInterval = 4.0;
    [self send:request completion:completion];
}

- (void)send:(NSURLRequest *)request completion:(void (^)(NSDictionary *_Nullable))completion {
    if (_session == nil || _serverCert == nil || request.URL == nil) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    [[_session dataTaskWithRequest:request
                 completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSDictionary *result = nil;
        if (error == nil && data != nil) {
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            result = [parsed isKindOfClass:[NSDictionary class]] ? parsed : nil;
        } else if (error != nil) {
            Log(LOG_W, @"Phone action: %@ %@", request.URL.path, error.localizedDescription);
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(result); });
    }] resume];
}

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *_Nullable))completionHandler {
    [CaretTracker answerChallenge:challenge serverCert:_serverCert completionHandler:completionHandler];
}

@end

#pragma mark - Calls

@interface PhoneCallCenter () <PKPushRegistryDelegate, CXProviderDelegate>
@end

@implementation PhoneCallCenter {
    PKPushRegistry *_registry;
    CXProvider *_provider;
    /// uuid → {gateway: base or NSNull, answered: BOOL, ringing: BOOL}
    NSMutableDictionary<NSUUID *, NSMutableDictionary *> *_calls;
    NSDate *_handedOff;
    /// calls that just ended here (declined, hung up, handed to the stream) → when. The stream's
    /// polling can still see such a call on the gateway for a moment; it must not ring again.
    NSMutableDictionary<NSUUID *, NSDate *> *_ended;
    /// Calls answered here and handed to the stream, and when: such a call never rings here again
    /// (see handOffAnsweredCalls).
    NSMutableDictionary<NSUUID *, NSDate *> *_taken;
    NSMutableSet<NSString *> *_silenced;                 // calls a Focus kept from ringing (a notice is up)
    CXCallController *_callController;
    /// call-backs reported to CallKit only so they show in Recents → what to run once ended
    NSMutableDictionary<NSUUID *, NSDictionary *> *_outgoing;
    /// The microphone of a call answered here (callMicrophone…): the gateway that answered, while
    /// that microphone is the call centre's to turn on or off; nil once a stream view has it.
    NSString *_micBase;
    NSString *_micHost;                                  // … the uuid of that gateway's host, "" if not known
    NSUUID *_micCall;                                    // … the call, while the system still shows it
    CFTimeInterval _micAnswered;                         // when it was answered
    int _micTries;
    NSTimer *_micWatch;
    BOOL _micPolling;
    int _micIdle, _micDark;
    BOOL _systemHasAudio;                                // between the system call's activate and deactivate
}

+ (instancetype)shared {
    static PhoneCallCenter *center;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ center = [[PhoneCallCenter alloc] init]; });
    return center;
}

- (void)start {
    if (_provider != nil) {
        return;
    }
    _calls = [NSMutableDictionary dictionary];
    _ended = [NSMutableDictionary dictionary];
    _taken = [NSMutableDictionary dictionary];
    _silenced = [NSMutableSet set];
    _callController = [[CXCallController alloc] init];
    _outgoing = [NSMutableDictionary dictionary];
    CXProviderConfiguration *config = [[CXProviderConfiguration alloc] init];
    config.supportsVideo = NO;
    config.maximumCallGroups = 1;
    config.maximumCallsPerCallGroup = 1;
    config.supportedHandleTypes = [NSSet setWithObjects:@(CXHandleTypePhoneNumber), @(CXHandleTypeGeneric), nil];
    // The phone at home's calls go into this device's Recents too (2026-11-05): missed ones are
    // seen there, and a tap calls back through the phone at home (callBackFromActivity:)
    config.includesCallsInRecents = YES;
    _provider = [[CXProvider alloc] initWithConfiguration:config];
    [_provider setDelegate:self queue:dispatch_get_main_queue()];

    // an answered call waiting in the background is handed to the stream when TracePort comes to the front
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(handOffAnsweredCalls)
                                                 name:UIApplicationDidBecomeActiveNotification object:nil];

    _registry = [[PKPushRegistry alloc] initWithQueue:dispatch_get_main_queue()];
    _registry.delegate = self;
    _registry.desiredPushTypes = [NSSet setWithObject:PKPushTypeVoIP];
#if DEBUG
    [self debugAnsweredCall];
#endif
}

#if DEBUG
/// What follows an answer the gateway has confirmed, without a call or the system's call screen
/// (the simulator has neither): the microphone as for an answered call, the hand-off, the phone's
/// stream opening. Launch with
///   -TPDebugAnsweredCall <host uuid> -TPDebugAnsweredBase https://<gateway>:<action port>
- (void)debugAnsweredCall {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *host = [d stringForKey:@"TPDebugAnsweredCall"], *base = [d stringForKey:@"TPDebugAnsweredBase"];
    if (host.length == 0 || base.length == 0) {
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        Log(LOG_I, @"Calls: (debug) as if a call on %@ had just been answered through %@", host, base);
        [self callMicrophoneFor:[NSUUID UUID] gateway:base host:host];
        self->_handedOff = [NSDate date];                // as handOffAnsweredCalls, with no system call to end
        self->_micCall = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self startCallMicrophone:@"the call was handed to the stream"];
        });
        TracePortPendingCallHost = host;
        [[NSNotificationCenter defaultCenter] postNotificationName:TracePortOpenHostNotification object:host];
    });
}
#endif

#pragma mark PushKit

- (void)pushRegistry:(PKPushRegistry *)registry didUpdatePushCredentials:(PKPushCredentials *)credentials forType:(PKPushType)type {
    Log(LOG_I, @"Calls: VoIP token ready");
    [PhoneActionClient setVoipToken:credentials.token];
}

- (void)pushRegistry:(PKPushRegistry *)registry didReceiveIncomingPushWithPayload:(PKPushPayload *)payload
             forType:(PKPushType)type withCompletionHandler:(void (^)(void))completion {
    id call = payload.dictionaryPayload[@"call"];
    Log(LOG_I, @"Calls: push %@", call);
    [self event:[call isKindOfClass:[NSDictionary class]] ? call : @{} gateway:nil fromPush:YES completion:completion];
}

#pragma mark Events

- (CXHandle *)handleFor:(NSDictionary *)call {
    NSString *number = [call[@"number"] isKindOfClass:[NSString class]] ? call[@"number"] : @"";
    if (number.length > 0) {
        return [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:number];
    }
    // What Recents shows for an app's call: "wolf2079 (WeChat)" rather than a row of "Unknown"
    NSString *name = [call[@"name"] isKindOfClass:[NSString class]] ? call[@"name"] : @"";
    NSString *app = CallAppName(call);
    NSString *value = name.length > 0 ? (app != nil && ![app isEqualToString:@"app call"] ? [NSString stringWithFormat:@"%@ (%@)", name, app] : name)
                                      : @"Unknown";
    return [[CXHandle alloc] initWithType:CXHandleTypeGeneric value:value];
}

#pragma mark Call-back from Recents

- (BOOL)callBackFromActivity:(NSUserActivity *)activity {
    INPersonHandle *handle = nil;
    if (@available(iOS 13.0, *)) {
        if ([activity.interaction.intent isKindOfClass:[INStartCallIntent class]]) {
            handle = ((INStartCallIntent *)activity.interaction.intent).contacts.firstObject.personHandle;
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if (handle == nil && [activity.interaction.intent isKindOfClass:[INStartAudioCallIntent class]]) {
        handle = ((INStartAudioCallIntent *)activity.interaction.intent).contacts.firstObject.personHandle;
    }
#pragma clang diagnostic pop
    if (handle == nil) {
        return NO;
    }
    NSDictionary<NSString *, NSDictionary *> *gateways = [PhoneActionClient knownGateways];
    NSString *host = nil;
    for (NSDictionary *g in gateways.allValues) {
        if ([g[@"uuid"] isKindOfClass:[NSString class]]) {
            host = g[@"uuid"];
            break;
        }
    }
    void (^open)(NSString *) = ^(NSString *uuid) {
        if (uuid == nil) return;
        TracePortPendingCallHost = uuid;
        [[NSNotificationCenter defaultCenter] postNotificationName:TracePortOpenHostNotification object:uuid];
    };
    NSString *number = handle.type == INPersonHandleTypePhoneNumber ? handle.value : nil;
    if (number.length == 0) {
        // A WeChat/WhatsApp entry: nothing to dial from here. Open the phone, with that app
        // already in front (its name is in the handle: "wolf2079 (WeChat)"), to call back there.
        NSString *source = nil;
        NSRange l = [handle.value rangeOfString:@"(" options:NSBackwardsSearch];
        if (l.location != NSNotFound && [handle.value hasSuffix:@")"]) {
            NSString *app = [handle.value substringWithRange:NSMakeRange(l.location + 1, handle.value.length - l.location - 2)];
            NSDictionary<NSString *, NSString *> *sources = @{
                @"WeChat": @"wechat", @"WhatsApp": @"whatsapp", @"Messenger": @"messenger", @"Telegram": @"telegram",
                @"LINE": @"line", @"Signal": @"signal", @"Skype": @"skype", @"Viber": @"viber",
                @"FaceTime": @"facetime", @"Teams": @"teams", @"Zoom": @"zoom", @"Google Meet": @"meet",
            };
            source = sources[app];
        }
        Log(LOG_I, @"Calls: Recents tap on an app's call (%@); opening the phone", source ?: @"app unknown");
        if (source != nil) {
            for (NSString *base in gateways) {
                PhoneActionClient *c = [[PhoneActionClient alloc] initWithBase:base serverCert:gateways[base][@"cert"]];
                [c openApp:source completion:^(NSDictionary *result) {
                    [c invalidate];
                    if ([result[@"ok"] boolValue]) {
                        Log(LOG_I, @"Calls: opened %@ on the phone (%@)", result[@"done"], base);
                    }
                }];
            }
        }
        open(host);
        return YES;
    }
    Log(LOG_I, @"Calls: calling back %@ from the phone at home", number);
    __block BOOL done = NO;
    __block NSUInteger pending = gateways.count;
    for (NSString *base in gateways) {
        NSDictionary *g = gateways[base];
        PhoneActionClient *c = [[PhoneActionClient alloc] initWithBase:base serverCert:g[@"cert"]];
        [c dial:number completion:^(NSDictionary *result) {
            [c invalidate];
            pending--;
            if (done) return;
            if ([result[@"ok"] boolValue]) {
                done = YES;
                Log(LOG_I, @"Calls: dial → %@ (%@)", result[@"done"], base);
                NSString *uuid = [g[@"uuid"] isKindOfClass:[NSString class]] ? g[@"uuid"] : host;
                // into this device's Recents as an outgoing call, then the stream to talk
                [self recordOutgoing:number then:^{ open(uuid); }];
            } else if (pending == 0) {
                done = YES;
                Log(LOG_W, @"Calls: dial failed: %@", result[@"error"] ?: @"gateway unreachable");
                open(host);   // still show the phone: the number can be dialled there by hand
            }
        }];
    }
    if (gateways.count == 0) {
        open(host);
    }
    return YES;
}

/// One ring or end, from a push or from the stream's polling. A push must end in a reported call
/// (iOS stops delivering VoIP pushes to an app that does not), so a push that changes nothing still
/// reports one — the same UUID again is refused harmlessly, a new one is ended at once.
- (void)event:(NSDictionary *)call gateway:(nullable NSString *)base fromPush:(BOOL)fromPush completion:(void (^)(void))completion {
    NSString *type = [call[@"type"] isKindOfClass:[NSString class]] ? call[@"type"] : @"";
    NSUUID *uuid = [call[@"id"] isKindOfClass:[NSString class]] ? [[NSUUID alloc] initWithUUIDString:call[@"id"]] : nil;
    NSMutableDictionary *known = uuid ? _calls[uuid] : nil;

    if ([type isEqualToString:@"ring"] && uuid != nil && known == nil) {
        NSString *name = [call[@"name"] isKindOfClass:[NSString class]] ? call[@"name"] : @"";
        NSString *number = [call[@"number"] isKindOfClass:[NSString class]] ? call[@"number"] : @"";
        CXCallUpdate *update = [[CXCallUpdate alloc] init];
        update.remoteHandle = [self handleFor:call];
        // who and through what: "Alice · WhatsApp" for an app's call, "+1 555… · home phone" for a call
        NSString *app = CallAppName(call);
        BOOL video = [call[@"kind"] isEqual:@"video"];
        NSString *via = app != nil ? (video ? [app stringByAppendingString:@" video"] : app) : @"home phone";
        update.localizedCallerName = [NSString stringWithFormat:@"%@ · %@",
                                      name.length > 0 ? name : (number.length > 0 ? number : @"Unknown"), via];
        update.hasVideo = NO;
        update.supportsHolding = NO;
        update.supportsGrouping = NO;
        update.supportsUngrouping = NO;
        update.supportsDTMF = NO;
        _calls[uuid] = [@{@"gateway": base ?: (id)[NSNull null], @"answered": @NO, @"ringing": @YES} mutableCopy];
        [_provider reportNewIncomingCallWithUUID:uuid update:update completion:^(NSError *error) {
            if (error != nil) {
                Log(LOG_W, @"Calls: could not ring (%@)", error.localizedDescription);
                [self->_calls removeObjectForKey:uuid];
                // A Focus on this device keeps CallKit from ringing (2026-10-30: error 3, the call
                // went unnoticed). Leave a time-sensitive notice instead; the user decides in the
                // Focus settings whether it may break through.
                if ([error.domain isEqualToString:CXErrorDomainIncomingCall] &&
                    error.code == CXErrorCodeIncomingCallErrorFilteredByDoNotDisturb) {
                    [self postSilencedNotice:call gateway:base missed:NO];
                }
            }
            completion();
        }];
        return;
    }

    BOOL silenced = NO;
    if ([type isEqualToString:@"end"] && uuid != nil) {
        @synchronized (_silenced) {
            silenced = [_silenced containsObject:uuid.UUIDString];
            [_silenced removeObject:uuid.UUIDString];
        }
    }
    if (silenced) {
        // the notice for a call a Focus silenced: unanswered, it turns into a missed call (11-01: deleting
        // it 30 s later left nothing to see); answered or hung up elsewhere, it goes
        if ([call[@"why"] isEqual:@"missed"]) {
            [self postSilencedNotice:call gateway:base missed:YES];
        } else {
            [[UNUserNotificationCenter currentNotificationCenter] removeDeliveredNotificationsWithIdentifiers:@[uuid.UUIDString]];
        }
    }

    if ([type isEqualToString:@"end"] && known != nil) {
        NSString *why = [call[@"why"] isKindOfClass:[NSString class]] ? call[@"why"] : @"ended";
        // finish with the push while the call still exists (that satisfies PushKit), then end it
        completion();
        if ([why isEqualToString:@"answered"] && ([known[@"answered"] boolValue] || [known[@"answering"] boolValue])) {
            // the phone picked up because we asked: the call goes on
            known[@"ringing"] = @NO;
            return;
        }
        CXCallEndedReason reason = [why isEqualToString:@"missed"] ? CXCallEndedReasonUnanswered
                                 : [why isEqualToString:@"answered"] ? CXCallEndedReasonAnsweredElsewhere
                                 : CXCallEndedReasonRemoteEnded;
        [_provider reportCallWithUUID:uuid endedAtDate:nil reason:reason];
        [_calls removeObjectForKey:uuid];
        _ended[uuid] = [NSDate date];
        if ([uuid isEqual:_micCall]) {
            [self stopCallMicrophone:@"the call ended"];
        }
        return;
    }
    if (known != nil) {
        // a repeated ring for a call already showing
        completion();
        return;
    }

    if (!fromPush) {
        completion();
        return;
    }
    NSUUID *placeholder = uuid ?: [NSUUID UUID];
    CXCallUpdate *update = [[CXCallUpdate alloc] init];
    update.remoteHandle = [self handleFor:call];
    [_provider reportNewIncomingCallWithUUID:placeholder update:update completion:^(NSError *error) {
        if (error == nil) {
            [self->_provider reportCallWithUUID:placeholder endedAtDate:nil reason:CXCallEndedReasonRemoteEnded];
        }
        completion();
    }];
}

/// Which app the call comes through, for "Alice · WhatsApp": nil for an ordinary phone call.
static NSString *CallAppName(NSDictionary *call) {
    NSString *source = [call[@"source"] isKindOfClass:[NSString class]] ? call[@"source"] : @"";
    NSDictionary<NSString *, NSString *> *names = @{
        @"wechat": @"WeChat", @"whatsapp": @"WhatsApp", @"messenger": @"Messenger",
        @"telegram": @"Telegram", @"line": @"LINE", @"signal": @"Signal", @"skype": @"Skype",
        @"viber": @"Viber", @"facetime": @"FaceTime", @"teams": @"Teams", @"zoom": @"Zoom",
        @"meet": @"Google Meet", @"app": @"app call",
    };
    return names[source];
}

/// The notice shown instead of the ring when a Focus silenced the call. Tapping it opens the
/// phone's stream, where the call is still ringing (and rings here too once TracePort is in front).
- (void)postSilencedNotice:(NSDictionary *)call gateway:(nullable NSString *)base missed:(BOOL)missed {
    NSString *name = [call[@"name"] isKindOfClass:[NSString class]] ? call[@"name"] : @"";
    NSString *number = [call[@"number"] isKindOfClass:[NSString class]] ? call[@"number"] : @"";
    NSString *who = name.length > 0 ? name : (number.length > 0 ? number : @"Someone");
    NSString *app = CallAppName(call);

    NSDictionary<NSString *, NSDictionary *> *gateways = [PhoneActionClient knownGateways];
    NSString *host = base != nil ? gateways[base][@"uuid"] : nil;
    for (NSDictionary *g in gateways.allValues) {
        if (host == nil && [g[@"uuid"] isKindOfClass:[NSString class]]) {
            host = g[@"uuid"];
        }
    }

    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    BOOL video = [call[@"kind"] isEqual:@"video"];
    if (missed) {
        content.title = app != nil && ![app isEqualToString:@"app call"]
            ? [NSString stringWithFormat:@"Missed %@ %@call · home phone", app, video ? @"video " : @""] : @"Missed call · home phone";
        content.body = [NSString stringWithFormat:@"%@ called while a Focus was on.", who];
    } else {
        content.title = app != nil && ![app isEqualToString:@"app call"]
            ? [NSString stringWithFormat:@"%@ %@call · home phone", app, video ? @"video " : @""] : @"Incoming call · home phone";
        content.body = [NSString stringWithFormat:@"%@ is calling. Focus silenced the ring — tap to open the phone and answer.", who];
        content.sound = [UNNotificationSound defaultSound];
    }
    content.threadIdentifier = @"traceport-calls";
    if (host != nil) {
        content.userInfo = @{@"openHost": host};
    }
    if (@available(iOS 15.0, *)) {
        content.interruptionLevel = UNNotificationInterruptionLevelTimeSensitive;
    }
    NSString *ident = [call[@"id"] isKindOfClass:[NSString class]] ? call[@"id"] : [NSUUID UUID].UUIDString;
    if (!missed) {
        @synchronized (_silenced) {
            [_silenced addObject:ident];
        }
    }
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:ident content:content trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:request withCompletionHandler:^(NSError *error) {
        Log(error ? LOG_W : LOG_I, @"Calls: Focus silenced the ring; %@ notice %@", missed ? @"missed-call" : @"incoming", error ? error.localizedDescription : @"posted");
    }];
}

- (void)streamSawCalls:(NSDictionary *)state gateway:(NSString *)base {
    NSArray *calls = [state[@"calls"] isKindOfClass:[NSArray class]] ? state[@"calls"] : @[];
    NSMutableSet<NSUUID *> *present = [NSMutableSet set];
    for (id c in calls) {
        if (![c isKindOfClass:[NSDictionary class]] || ![c[@"id"] isKindOfClass:[NSString class]]) {
            continue;
        }
        NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:c[@"id"]];
        if (uuid == nil) {
            continue;
        }
        [present addObject:uuid];
        NSString *st = [c[@"state"] isKindOfClass:[NSString class]] ? c[@"state"] : @"";
        BOOL ringing = [st isEqualToString:@"incoming"] || [st isEqualToString:@"waiting"];
        NSMutableDictionary *known = _calls[uuid];
        if (ringing && known == nil && ([self endedRecently:uuid] || [self taken:uuid])) {
            continue; // finished here a moment ago, or answered here: the gateway has not caught up yet
        }
        if (ringing && known == nil) {
            NSMutableDictionary *ev = [c mutableCopy];
            ev[@"type"] = @"ring";
            [self event:ev gateway:base fromPush:NO completion:^{}];
        } else if (!ringing && known != nil && [known[@"ringing"] boolValue]) {
            [self event:@{@"type": @"end", @"id": c[@"id"], @"why": @"answered"} gateway:base fromPush:NO completion:^{}];
        }
    }
    for (NSUUID *uuid in _calls.allKeys) {
        if (![present containsObject:uuid]) {
            NSString *why = [_calls[uuid][@"ringing"] boolValue] ? @"missed" : @"ended";
            [self event:@{@"type": @"end", @"id": uuid.UUIDString, @"why": why} gateway:base fromPush:NO completion:^{}];
        }
    }
}

/// Ask the call's gateway to answer or hang up. A call that came by push does not say which
/// address the gateway has here (2026-10-30: the same gateway is remembered by its Tailscale and
/// its LAN address); asking them one after the other let a hang-up wait 15 s for a reply lost on
/// the Tailscale path. So every address is asked at once and the first to succeed wins; the others'
/// answers ("no such call", once it is done) are ignored.
- (void)control:(NSString *)action uuid:(NSUUID *)uuid done:(void (^)(BOOL ok, NSString *_Nullable hostUuid, NSString *_Nullable base))done {
    NSDictionary<NSString *, NSDictionary *> *all = [PhoneActionClient knownGateways];
    id gw = _calls[uuid][@"gateway"];
    NSArray<NSString *> *bases = [gw isKindOfClass:[NSString class]] ? @[gw] : all.allKeys;
    if (bases.count == 0) {
        done(NO, nil, nil);
        return;
    }
    __block BOOL finished = NO;
    __block NSUInteger pending = bases.count;
    for (NSString *base in bases) {
        NSDictionary *g = all[base];
        PhoneActionClient *c = [[PhoneActionClient alloc] initWithBase:base serverCert:g[@"cert"]];
        [c callAction:action callId:uuid.UUIDString completion:^(NSDictionary *result) {
            [c invalidate];
            pending--;
            if (finished) {
                return;
            }
            if ([result[@"ok"] boolValue]) {
                finished = YES;
                Log(LOG_I, @"Calls: %@ → %@ (%@)", action, result[@"done"], base);
                done(YES, g[@"uuid"], base);
            } else {
                Log(LOG_W, @"Calls: %@ at %@ failed: %@", action, base, result[@"error"] ?: @"unreachable");
                if (pending == 0) {
                    finished = YES;
                    done(NO, nil, nil);
                }
            }
        }];
    }
}

- (BOOL)handOffAnsweredCalls {
    BOOL any = NO;
    for (NSUUID *uuid in _calls.allKeys) {
        if ([_calls[uuid][@"answered"] boolValue]) {
            Log(LOG_I, @"Calls: handing %@ to the stream", uuid.UUIDString);
            [_provider reportCallWithUUID:uuid endedAtDate:nil reason:CXCallEndedReasonAnsweredElsewhere];
            // tell the gateway, so the call's end does not come back as a push (which PushKit
            // would make us show as one more ring)
            [self control:@"release" uuid:uuid done:^(BOOL ok, NSString *hostUuid, NSString *base) {}];
            [_calls removeObjectForKey:uuid];
            _ended[uuid] = [NSDate date];
            _taken[uuid] = [NSDate date];
            any = YES;
        }
    }
    if (any) {
        _handedOff = [NSDate date];
        _micCall = nil;                                  // no longer a call the system shows
        // its microphone starts when the system has let go of the audio session
        // (didDeactivateAudioSession); should that not come, soon anyway
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self startCallMicrophone:@"the call was handed to the stream"];
        });
    }
    return any;
}

#pragma mark The microphone of a call answered here

/// How long after the answer TracePort is given to come to the front before the microphone is
/// started inside the system call (2026-12-20: iOS brought it forward in 0.7 s).
static const double kMicInCallAfter = 1.0;

// **The reply starts with the answer, not with the stream.** The call's sound comes through the
// phone's stream, and the microphone used to come with it: the stream view turned it on once the
// stream was open and its poll had seen the call. On 2026-12-20 (a FaceTime call to the phone at home) that was
// 5.3 s after the answer — 0.7 s for TracePort to come to the front, 2.2 s for the system's call
// screen to go away after the hand-off, 1.0 s to the stream view's first poll, 1.3 s to turn the
// microphone on — and the caller, who had heard nothing, left at 5.1 s.
//
// So the call centre turns the microphone on itself, towards the gateway that answered:
// - TracePort in front (now, or within a second of the answer): the system call is ended at once
//   (handOffAnsweredCalls), and the microphone starts the moment the system lets go of the audio
//   session — while its call screen is still going away.
// - TracePort not in front a second after the answer (answered on the lock screen): it starts
//   inside the system call, whose audio session lets it run there. When TracePort comes to the
//   front the hand-off stops it for a moment, and it comes back as above.
// The stream view, when it opens, finds it on and takes it over (takeCallMicrophone); until then
// the call centre asks the gateway every two seconds whether the call is still there, and turns
// the microphone off when it is not.
//
// Failing — the microphone not allowed yet, the session not free — it is left to the stream view,
// which turns it on as before.
- (void)callMicrophoneFor:(NSUUID *)uuid gateway:(nullable NSString *)base host:(nullable NSString *)hostUuid {
    if (base == nil) {
        return;
    }
    if ([AVAudioSession sharedInstance].recordPermission != AVAudioSessionRecordPermissionGranted) {
        Log(LOG_I, @"Calls: microphone not allowed yet; the stream will ask");
        return;
    }
    _micBase = base;
    _micHost = hostUuid ?: @"";
    _micCall = uuid;
    _micAnswered = CACurrentMediaTime();
    _micTries = 0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kMicInCallAfter * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        // still the system's call: TracePort did not come to the front
        if (self->_micCall != nil && [self->_micCall isEqual:uuid] && self->_systemHasAudio) {
            [self startCallMicrophone:@"inside the system call"];
        }
    });
}

- (void)startCallMicrophone:(NSString *)why {
    NSString *base = _micBase;
    if (base == nil) {
        return;
    }
    TPMicUplink *mic = [TPMicUplink shared];
    if (mic.running) {
        if (mic.waitingForHost != nil) {
            [mic comeBackIfDown:why];                    // ours, and the hand-off stopped it
        } else {
            _micBase = nil;                              // a stream view has it on already: its own
        }
        return;
    }
    NSURL *url = [NSURL URLWithString:base];
    if (url.host == nil) {
        _micBase = nil;
        return;
    }
    mic.micPort = [TPMicUplink portForHttpsPort:url.port.intValue - actionPortOffset];
    NSString *failed = [mic startWithHost:url.host];
    if (failed == nil) {
        mic.waitingForHost = _micHost;
        Log(LOG_I, @"Calls: microphone on %.1f s after the answer (%@)", CACurrentMediaTime() - _micAnswered, why);
        [self watchCallMicrophone];
        return;
    }
    if (++_micTries < 5) {
        if (_micTries == 1) {
            Log(LOG_W, @"Calls: microphone not on yet (%@; %@); trying again", why, failed);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self startCallMicrophone:why];
        });
    } else {
        Log(LOG_W, @"Calls: microphone could not be turned on (%@); left to the stream", failed);
        _micBase = nil;
    }
}

- (void)stopCallMicrophone:(NSString *)why {
    [_micWatch invalidate];
    _micWatch = nil;
    BOOL had = _micBase != nil;
    _micBase = nil;
    _micCall = nil;
    TPMicUplink *mic = [TPMicUplink shared];
    if (mic.waitingForHost != nil) {                     // nobody took it over
        Log(LOG_I, @"Calls: microphone off (%@)", why);
        [mic stop];
    } else if (had) {
        Log(LOG_I, @"Calls: the call's microphone is no longer needed here (%@)", why);
    }
}

- (void)watchCallMicrophone {
    [_micWatch invalidate];
    _micIdle = _micDark = 0;
    _micPolling = NO;
    NSString *base = _micBase;
    _micWatch = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
        if (self->_micBase == nil || ![self->_micBase isEqualToString:base] || [TPMicUplink shared].waitingForHost == nil) {
            // a stream view took the microphone (it follows the call from here), or it was turned off
            [timer invalidate];
            if (self->_micWatch == timer) {
                self->_micWatch = nil;
                self->_micBase = nil;
            }
            return;
        }
        if (self->_micPolling) {
            return;
        }
        self->_micPolling = YES;
        PhoneActionClient *c = [[PhoneActionClient alloc] initWithBase:base serverCert:[PhoneActionClient knownGateways][base][@"cert"]];
        [c fetchCall:^(NSDictionary *call) {
            [c invalidate];
            self->_micPolling = NO;
            if (self->_micWatch != timer) {
                return;
            }
            NSString *state = [call[@"state"] isKindOfClass:[NSString class]] ? call[@"state"] : nil;
            if (state == nil) {
                if (++self->_micDark >= 10) {
                    [self stopCallMicrophone:@"the gateway has not answered for 20 s"];
                }
                return;
            }
            self->_micDark = 0;
            if (![state isEqualToString:@"idle"]) {
                self->_micIdle = 0;
            } else if (++self->_micIdle >= 2) {
                [self stopCallMicrophone:@"the call is over"];
            }
        }];
    }];
}

/// Was this call answered here and handed to the stream? Then it must not ring here again,
/// however long the gateway goes on listing it as ringing. "Ended recently" covers a minute, the
/// time a gateway needs to catch up; on 2026-12-13 its notification service was stuck, the call
/// answered at 22:43:56 was still listed as ringing at 22:44:58, and it rang here a second time —
/// in the middle of the call it was, which took the audio away from the stream and the microphone.
/// A call's id is its own, so nothing else is kept from ringing by this.
- (BOOL)taken:(NSUUID *)uuid {
    for (NSUUID *u in _taken.allKeys) {
        if (-[_taken[u] timeIntervalSinceNow] > 6 * 3600) {
            [_taken removeObjectForKey:u];
        }
    }
    return _taken[uuid] != nil;
}

- (BOOL)endedRecently:(NSUUID *)uuid {
    NSDate *at = _ended[uuid];
    for (NSUUID *u in _ended.allKeys) {
        if (-[_ended[u] timeIntervalSinceNow] > 60) {
            [_ended removeObjectForKey:u];
        }
    }
    return at != nil && -[at timeIntervalSinceNow] <= 60;
}

- (NSTimeInterval)secondsSinceHandOff {
    return _handedOff ? -[_handedOff timeIntervalSinceNow] : 1e9;
}

#pragma mark CXProviderDelegate

- (void)providerDidReset:(CXProvider *)provider {
    [_calls removeAllObjects];
    _systemHasAudio = NO;
    [self stopCallMicrophone:@"the system's calls were reset"];
}

- (void)provider:(CXProvider *)provider performAnswerCallAction:(CXAnswerCallAction *)action {
    // "answering" until the gateway says the phone picked up: only then is the call handed to the
    // stream (11-01: the app came to the front before a late answer failed and handed off a call
    // that had already ended at home)
    NSMutableDictionary *call = _calls[action.callUUID];
    call[@"answering"] = @YES;
    [self control:@"answer" uuid:action.callUUID done:^(BOOL ok, NSString *hostUuid, NSString *base) {
        if (!ok) {
            Log(LOG_W, @"Calls: answer did not reach the phone; nothing to hand to the stream");
            [action fail];
            [self->_calls removeObjectForKey:action.callUUID];
            return;
        }
        NSMutableDictionary *now = self->_calls[action.callUUID];
        [now removeObjectForKey:@"answering"];
        now[@"answered"] = @YES;
        [action fulfill];
        [self callMicrophoneFor:action.callUUID gateway:base host:hostUuid];
        // the call's sound comes through the phone's stream: open it. In front, the system call
        // steps aside right away; in the background or locked it stays (the green call indicator
        // leads back to TracePort) until TracePort comes to the front.
        if (hostUuid != nil) {
            TracePortPendingCallHost = hostUuid;
        }
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) {
            [self handOffAnsweredCalls];
        }
        if (hostUuid != nil) {
            [[NSNotificationCenter defaultCenter] postNotificationName:TracePortOpenHostNotification object:hostUuid];
        }
    }];
}

- (void)provider:(CXProvider *)provider performEndCallAction:(CXEndCallAction *)action {
    BOOL tracked = _calls[action.callUUID] != nil;
    _ended[action.callUUID] = [NSDate date];
    [action fulfill];
    if (!tracked) {
        return;
    }
    [self control:@"hangup" uuid:action.callUUID done:^(BOOL ok, NSString *hostUuid, NSString *base) {}];
    [_calls removeObjectForKey:action.callUUID];
    if ([action.callUUID isEqual:_micCall]) {
        [self stopCallMicrophone:@"hung up here"];
    }
}

/// Puts a call-back into this device's Recents: CallKit only records calls it was told about, so
/// the call the phone at home is making is reported here as an outgoing call and ended at once —
/// its sound goes through the stream, which cannot start its audio while a CallKit call holds the
/// session. `then` runs after that (the stream opens).
- (void)recordOutgoing:(NSString *)number then:(void (^)(void))then {
    NSUUID *uuid = [NSUUID UUID];
    _outgoing[uuid] = @{@"number": number, @"then": [then copy]};
    CXHandle *handle = [[CXHandle alloc] initWithType:CXHandleTypePhoneNumber value:number];
    CXStartCallAction *start = [[CXStartCallAction alloc] initWithCallUUID:uuid handle:handle];
    [_callController requestTransaction:[[CXTransaction alloc] initWithAction:start] completion:^(NSError *error) {
        if (error != nil) {
            Log(LOG_W, @"Calls: could not record the call-back in Recents (%@)", error.localizedDescription);
            NSDictionary *o = self->_outgoing[uuid];
            [self->_outgoing removeObjectForKey:uuid];
            void (^next)(void) = o[@"then"];
            if (next) next();
        }
    }];
}

- (void)provider:(CXProvider *)provider performStartCallAction:(CXStartCallAction *)action {
    NSDictionary *o = _outgoing[action.callUUID];
    if (o == nil) {
        [action fail];   // nothing starts calls here except a call-back
        return;
    }
    CXCallUpdate *update = [[CXCallUpdate alloc] init];
    update.remoteHandle = action.handle;
    update.localizedCallerName = [NSString stringWithFormat:@"%@ · home phone", o[@"number"]];
    [provider reportCallWithUUID:action.callUUID updated:update];
    [action fulfill];
    [provider reportOutgoingCallWithUUID:action.callUUID startedConnectingAtDate:nil];
    [provider reportOutgoingCallWithUUID:action.callUUID connectedAtDate:nil];
    NSUUID *uuid = action.callUUID;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [provider reportCallWithUUID:uuid endedAtDate:nil reason:CXCallEndedReasonRemoteEnded];
        self->_handedOff = [NSDate date];   // the stream waits for the audio session to be let go
        [self->_outgoing removeObjectForKey:uuid];
        void (^next)(void) = o[@"then"];
        if (next) next();
    });
}

- (void)provider:(CXProvider *)provider didDeactivateAudioSession:(AVAudioSession *)audioSession {
    Log(LOG_I, @"Calls: audio session released");
    _systemHasAudio = NO;
    // the answered call's microphone: now, not when the stream is open (callMicrophoneFor:)
    if (_micCall == nil) {
        [self startCallMicrophone:@"the system call let go of the audio"];
    }
}

- (void)provider:(CXProvider *)provider didActivateAudioSession:(AVAudioSession *)audioSession {
    // the stream plays the call's sound and TPMicUplink records the reply in this same session
    _systemHasAudio = YES;
    // the session came later than the wait for TracePort to come to the front (callMicrophoneFor:)
    if (_micCall != nil && _micBase != nil && CACurrentMediaTime() - _micAnswered >= kMicInCallAfter) {
        [self startCallMicrophone:@"inside the system call"];
    }
}

@end
