#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`, and returns the Objective-C exception it raised, or nil.
/// An exception that unwinds through Swift leaves the Swift runtime in a bad
/// state, so calls into AVAudioEngine, which raises them for bad formats and
/// devices, go through this.
NSException *_Nullable HBLCatchException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
