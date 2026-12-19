#import "KairosXCTestBridge.h"
#import <objc/runtime.h>

// Forward declarations of private XCTest / XCUIAutomation interfaces.
// Invoked dynamically via NSClassFromString + respondsToSelector so linking never depends on private symbols.

@interface NSObject (KairosXCTPrivate)
// XCUIScreen
- (NSInteger)displayID;
- (CGRect)bounds;
- (double)scale;

// XCSynthesizedEventRecord
- (instancetype)initWithName:(NSString *)name displayID:(uint64_t)displayID interfaceOrientation:(NSInteger)orientation;
- (instancetype)initWithName:(NSString *)name interfaceOrientation:(NSInteger)orientation;
- (void)addPointerEventPath:(id)path;

// XCPointerEventPath
- (instancetype)initForTouchAtPoint:(CGPoint)point offset:(NSTimeInterval)offset;
- (instancetype)initForTextInput;
- (void)moveToPoint:(CGPoint)point atOffset:(NSTimeInterval)offset;
- (void)liftUpAtOffset:(NSTimeInterval)offset;
- (void)typeText:(NSString *)text atOffset:(NSTimeInterval)offset typingSpeed:(NSUInteger)typingSpeed shouldRedact:(BOOL)shouldRedact;
- (void)typeKey:(NSString *)key modifiers:(NSUInteger)modifiers atOffset:(NSTimeInterval)offset;
- (void)setModifiers:(NSUInteger)modifiers mergeWithCurrentModifierFlags:(BOOL)merge atOffset:(NSTimeInterval)offset;

// XCTRunnerDaemonSession
+ (nullable id)sharedSession;
- (nullable id)daemonProxy;
- (void)synthesizeEvent:(id)event completion:(void (^)(BOOL succeeded, NSError * _Nullable error))completion;
- (void)getInterfaceOrientationWithReply:(void (^)(NSInteger orientation, NSError * _Nullable error))reply;
- (void)_XCT_sendString:(NSString *)string maximumFrequency:(NSUInteger)frequency completion:(void (^)(NSError * _Nullable error))completion;
@end

@implementation KairosXCTestBridge

+ (nullable id)sharedDaemonSession {
    Class cls = NSClassFromString(@"XCTRunnerDaemonSession");
    if (!cls || ![cls respondsToSelector:@selector(sharedSession)]) {
        return nil;
    }
    return [cls sharedSession];
}

+ (BOOL)isDaemonSessionActive {
    id session = [self sharedDaemonSession];
    if (!session) {
        return NO;
    }
    if ([session respondsToSelector:@selector(daemonProxy)]) {
        return [session daemonProxy] != nil;
    }
    return YES;
}

+ (uint64_t)displayIDForScreen:(XCUIScreen *)screen {
    if ([screen respondsToSelector:@selector(displayID)]) {
        NSInteger did = [screen displayID];
        return did > 0 ? (uint64_t)did : 0;
    }
    return 0;
}

+ (CGSize)boundsSizeForScreen:(XCUIScreen *)screen {
    if ([screen respondsToSelector:@selector(bounds)]) {
        CGRect rect = [screen bounds];
        if (rect.size.width > 0 && rect.size.height > 0) {
            double scale = 1.0;
            if ([screen respondsToSelector:@selector(scale)]) {
                double s = [screen scale];
                if (s > 0.5 && s <= 6.0) {
                    scale = s;
                }
            }
            // On iOS 27 `-[XCUIScreen bounds]` returns native pixel dimensions (e.g. 2853x2007 at scale=3),
            // whereas `XCSynthesizedEventRecord` pointer coordinates are in logical points (e.g. 951x669).
            return CGSizeMake(rect.size.width / scale, rect.size.height / scale);
        }
    }
    return CGSizeZero;
}

+ (NSInteger)currentInterfaceOrientationWithTimeout:(NSTimeInterval)timeout {
    id session = [self sharedDaemonSession];
    if (!session || ![session respondsToSelector:@selector(getInterfaceOrientationWithReply:)]) {
        return 1;
    }
    __block NSInteger result = 1;
    __block BOOL done = NO;
    [session getInterfaceOrientationWithReply:^(NSInteger orientation, NSError * _Nullable error) {
        if (!error && orientation >= 1 && orientation <= 4) {
            result = orientation;
        }
        done = YES;
    }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(0.2, timeout)];
    while (!done && [deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return result;
}

+ (nullable id)makeEventRecordWithName:(NSString *)name
                             displayID:(uint64_t)displayID
                  interfaceOrientation:(NSInteger)interfaceOrientation {
    Class cls = NSClassFromString(@"XCSynthesizedEventRecord");
    if (!cls) {
        return nil;
    }
    id allocated = [cls alloc];
    if (displayID > 0 && [allocated respondsToSelector:@selector(initWithName:displayID:interfaceOrientation:)]) {
        return [allocated initWithName:name displayID:displayID interfaceOrientation:interfaceOrientation];
    }
    if ([allocated respondsToSelector:@selector(initWithName:interfaceOrientation:)]) {
        return [allocated initWithName:name interfaceOrientation:interfaceOrientation];
    }
    return nil;
}

+ (nullable NSString *)synthesizeEventRecord:(id)record timeout:(NSTimeInterval)timeout {
    id session = [self sharedDaemonSession];
    if (!session || ![session respondsToSelector:@selector(synthesizeEvent:completion:)]) {
        return @"daemon_session_unavailable";
    }
    __block BOOL done = NO;
    __block NSString *errorMessage = nil;
    [session synthesizeEvent:record completion:^(BOOL succeeded, NSError * _Nullable error) {
        if (!succeeded || error) {
            errorMessage = error.localizedDescription ?: @"synthesize_event_failed";
        }
        done = YES;
    }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(0.5, timeout)];
    while (!done && [deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    if (!done) {
        return @"synthesize_event_timeout";
    }
    return errorMessage;
}

+ (nullable NSString *)synthesizeTapAtPoint:(CGPoint)point
                                  displayID:(uint64_t)displayID
                       interfaceOrientation:(NSInteger)interfaceOrientation
                               holdDuration:(NSTimeInterval)holdDuration
                                    timeout:(NSTimeInterval)timeout {
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    if (!pathCls) {
        return @"missing_XCPointerEventPath";
    }
    id record = [self makeEventRecordWithName:@"KairosTap" displayID:displayID interfaceOrientation:interfaceOrientation];
    if (!record) {
        return @"missing_XCSynthesizedEventRecord";
    }
    id path = [[pathCls alloc] initForTouchAtPoint:point offset:0.0];
    [path liftUpAtOffset:MAX(0.05, holdDuration)];
    [record addPointerEventPath:path];
    return [self synthesizeEventRecord:record timeout:timeout];
}

+ (nullable NSString *)synthesizeDoubleTapAtPoint:(CGPoint)point
                                        displayID:(uint64_t)displayID
                             interfaceOrientation:(NSInteger)interfaceOrientation
                                          timeout:(NSTimeInterval)timeout {
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    if (!pathCls) {
        return @"missing_XCPointerEventPath";
    }
    id record = [self makeEventRecordWithName:@"KairosDoubleTap" displayID:displayID interfaceOrientation:interfaceOrientation];
    if (!record) {
        return @"missing_XCSynthesizedEventRecord";
    }
    id first = [[pathCls alloc] initForTouchAtPoint:point offset:0.0];
    [first liftUpAtOffset:0.05];
    id second = [[pathCls alloc] initForTouchAtPoint:point offset:0.12];
    [second liftUpAtOffset:0.17];
    [record addPointerEventPath:first];
    [record addPointerEventPath:second];
    return [self synthesizeEventRecord:record timeout:timeout];
}

+ (nullable NSString *)synthesizeDragFromPoint:(CGPoint)start
                                       toPoint:(CGPoint)end
                                     displayID:(uint64_t)displayID
                          interfaceOrientation:(NSInteger)interfaceOrientation
                                  holdDuration:(NSTimeInterval)holdDuration
                                  dragDuration:(NSTimeInterval)dragDuration
                                       timeout:(NSTimeInterval)timeout {
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    if (!pathCls) {
        return @"missing_XCPointerEventPath";
    }
    id record = [self makeEventRecordWithName:@"KairosDrag" displayID:displayID interfaceOrientation:interfaceOrientation];
    if (!record) {
        return @"missing_XCSynthesizedEventRecord";
    }
    NSTimeInterval hold = MAX(0.02, holdDuration);
    NSTimeInterval drag = MAX(0.05, dragDuration);
    id path = [[pathCls alloc] initForTouchAtPoint:start offset:0.0];
    [path moveToPoint:end atOffset:hold + drag];
    [path liftUpAtOffset:hold + drag + 0.02];
    [record addPointerEventPath:path];
    return [self synthesizeEventRecord:record timeout:timeout];
}

+ (nullable NSString *)synthesizeText:(NSString *)text
                            displayID:(uint64_t)displayID
                 interfaceOrientation:(NSInteger)interfaceOrientation
                          typingSpeed:(NSUInteger)typingSpeed
                              timeout:(NSTimeInterval)timeout {
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    if (!pathCls) {
        return @"missing_XCPointerEventPath";
    }
    id record = [self makeEventRecordWithName:@"KairosType" displayID:displayID interfaceOrientation:interfaceOrientation];
    if (!record) {
        return @"missing_XCSynthesizedEventRecord";
    }
    id path = [[pathCls alloc] initForTextInput];
    if (!path || ![path respondsToSelector:@selector(typeText:atOffset:typingSpeed:shouldRedact:)]) {
        return @"missing_typeText_selector";
    }
    [path typeText:text atOffset:0.0 typingSpeed:MAX((NSUInteger)10, typingSpeed) shouldRedact:NO];
    [record addPointerEventPath:path];
    return [self synthesizeEventRecord:record timeout:timeout];
}

+ (nullable NSString *)synthesizeKey:(NSString *)key
                       modifierFlags:(NSUInteger)modifierFlags
                           displayID:(uint64_t)displayID
                interfaceOrientation:(NSInteger)interfaceOrientation
                             timeout:(NSTimeInterval)timeout {
    Class pathCls = NSClassFromString(@"XCPointerEventPath");
    if (!pathCls) {
        return @"missing_XCPointerEventPath";
    }
    id record = [self makeEventRecordWithName:@"KairosKeyCombo" displayID:displayID interfaceOrientation:interfaceOrientation];
    if (!record) {
        return @"missing_XCSynthesizedEventRecord";
    }
    id path = [[pathCls alloc] initForTextInput];
    if (!path) {
        return @"missing_initForTextInput";
    }
    if ([path respondsToSelector:@selector(typeKey:modifiers:atOffset:)]) {
        [path typeKey:key modifiers:modifierFlags atOffset:0.0];
    } else if ([path respondsToSelector:@selector(setModifiers:mergeWithCurrentModifierFlags:atOffset:)] &&
               [path respondsToSelector:@selector(typeText:atOffset:typingSpeed:shouldRedact:)]) {
        [path setModifiers:modifierFlags mergeWithCurrentModifierFlags:NO atOffset:0.0];
        [path typeText:key atOffset:0.02 typingSpeed:60 shouldRedact:NO];
        [path setModifiers:0 mergeWithCurrentModifierFlags:NO atOffset:0.08];
    } else {
        return @"missing_typeKey_selector";
    }
    [record addPointerEventPath:path];
    return [self synthesizeEventRecord:record timeout:timeout];
}

+ (nullable NSString *)synthesizePasteWithDisplayID:(uint64_t)displayID
                               interfaceOrientation:(NSInteger)interfaceOrientation
                                            timeout:(NSTimeInterval)timeout {
    // XCUIKeyModifierCommand == (1UL << 4)
    return [self synthesizeKey:@"v"
                 modifierFlags:(NSUInteger)XCUIKeyModifierCommand
                     displayID:displayID
          interfaceOrientation:interfaceOrientation
                       timeout:timeout];
}

+ (nullable NSString *)sendStringViaDaemonProxy:(NSString *)text
                                      frequency:(NSUInteger)frequency
                                        timeout:(NSTimeInterval)timeout {
    id session = [self sharedDaemonSession];
    if (!session || ![session respondsToSelector:@selector(daemonProxy)]) {
        return @"daemon_proxy_unavailable";
    }
    id proxy = [session daemonProxy];
    if (!proxy || ![proxy respondsToSelector:@selector(_XCT_sendString:maximumFrequency:completion:)]) {
        return @"sendString_selector_unavailable";
    }
    __block BOOL done = NO;
    __block NSString *errorMessage = nil;
    [proxy _XCT_sendString:text maximumFrequency:MAX((NSUInteger)10, frequency) completion:^(NSError * _Nullable error) {
        if (error) {
            errorMessage = error.localizedDescription ?: @"sendString_failed";
        }
        done = YES;
    }];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(0.5, timeout)];
    while (!done && [deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    if (!done) {
        return @"sendString_timeout";
    }
    return errorMessage;
}

@end
