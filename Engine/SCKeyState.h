#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

@interface SCEngineKeyState : NSObject

@property (nonatomic, assign) double lastPress;
@property (nonatomic, assign) double lastDownEvent;
@property (nonatomic, assign) double lastLongFire;
@property (nonatomic, copy) dispatch_block_t longBlock;

- (void)cancelLong;
- (void)resetSequence;

@end
