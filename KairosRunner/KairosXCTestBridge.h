#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <XCTest/XCTest.h>

NS_ASSUME_NONNULL_BEGIN

@interface KairosXCTestBridge : NSObject

/// Returns the active displayID of the given XCUIScreen (e.g. 1 = outer LCD, 2 = unfolded LCD-1).
+ (uint64_t)displayIDForScreen:(XCUIScreen *)screen;

/// Returns `[screen bounds].size` without taking a screenshot, or `CGSizeZero` if unavailable.
+ (CGSize)boundsSizeForScreen:(XCUIScreen *)screen;

/// Queries the current UIInterfaceOrientation rawValue from XCTRunnerDaemonSession (falls back to 1).
+ (NSInteger)currentInterfaceOrientationWithTimeout:(NSTimeInterval)timeout;

/// Synthesizes a tap at `point` (in the active display's current interface orientation point space).
+ (nullable NSString *)synthesizeTapAtPoint:(CGPoint)point
                                  displayID:(uint64_t)displayID
                       interfaceOrientation:(NSInteger)interfaceOrientation
                               holdDuration:(NSTimeInterval)holdDuration
                                    timeout:(NSTimeInterval)timeout;

/// Synthesizes a double-tap at `point`.
+ (nullable NSString *)synthesizeDoubleTapAtPoint:(CGPoint)point
                                        displayID:(uint64_t)displayID
                             interfaceOrientation:(NSInteger)interfaceOrientation
                                          timeout:(NSTimeInterval)timeout;

/// Synthesizes a drag from `start` to `end` over `dragDuration` seconds.
+ (nullable NSString *)synthesizeDragFromPoint:(CGPoint)start
                                       toPoint:(CGPoint)end
                                     displayID:(uint64_t)displayID
                          interfaceOrientation:(NSInteger)interfaceOrientation
                                  holdDuration:(NSTimeInterval)holdDuration
                                  dragDuration:(NSTimeInterval)dragDuration
                                       timeout:(NSTimeInterval)timeout;

/// Synthesizes ASCII text input via XCPointerEventPath + XCTRunnerDaemonSession.
+ (nullable NSString *)synthesizeText:(NSString *)text
                            displayID:(uint64_t)displayID
                 interfaceOrientation:(NSInteger)interfaceOrientation
                          typingSpeed:(NSUInteger)typingSpeed
                              timeout:(NSTimeInterval)timeout;

/// Synthesizes a single key event with hardware modifier flags (e.g. `Cmd+V` for Unicode/Chinese paste).
+ (nullable NSString *)synthesizeKey:(NSString *)key
                       modifierFlags:(NSUInteger)modifierFlags
                           displayID:(uint64_t)displayID
                interfaceOrientation:(NSInteger)interfaceOrientation
                             timeout:(NSTimeInterval)timeout;

/// Convenience wrapper sending hardware `Cmd+V` (`XCUIKeyModifierCommand`) into the focused responder.
+ (nullable NSString *)synthesizePasteWithDisplayID:(uint64_t)displayID
                               interfaceOrientation:(NSInteger)interfaceOrientation
                                            timeout:(NSTimeInterval)timeout;

/// Fallback text injection via `XCTRunnerDaemonSession.daemonProxy._XCT_sendString:maximumFrequency:completion:`.
+ (nullable NSString *)sendStringViaDaemonProxy:(NSString *)text
                                      frequency:(NSUInteger)frequency
                                        timeout:(NSTimeInterval)timeout;

/// Checks whether `XCTRunnerDaemonSession.sharedSession` is alive and connected to `testmanagerd`.
+ (BOOL)isDaemonSessionActive;

@end

NS_ASSUME_NONNULL_END
