// Derived from cell-use / skydive-ios (Examples/CellUseDemo/SkydiveAudio.h), Apache-2.0.
// Copyright 2026 Raynan Wuyep and cell-use contributors. See Licenses/cell-use-NOTICE.txt.

#import <WebRTC/RTCAudioDevice.h>

// Custom RemoteIO-backed RTCAudioDevice replacing WebRTC's default VoiceProcessingIO VoIP unit.
// Using kAudioUnitSubType_RemoteIO with AVAudioSessionModeDefault avoids iOS marking the app
// as a VoIP call, which otherwise causes displayservice to reject video_only with CoreDeviceError 9022.
// The session owner explicitly starts and stops the physical microphone; WebRTC negotiation alone
// never turns it on.
@interface SkydiveAudio : NSObject <RTCAudioDevice>
- (BOOL)startCapture;
- (void)stopCapture;
@property(nonatomic, readonly) uint64_t waveformSnapshot;
@property(nonatomic, readonly) NSUInteger inputFrames;
@property(nonatomic, readonly) NSUInteger deliveredFrames;
@property(nonatomic, readonly) BOOL hasSignal;
@property(nonatomic, readonly) int32_t lastStatus;
@end
