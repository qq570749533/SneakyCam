#import "SCKeyState.h"

@implementation SCEngineKeyState

- (void)cancelLong {
    if (!self.longBlock) {
        return;
    }
    dispatch_block_cancel(self.longBlock);
    self.longBlock = nil;
}

- (void)resetSequence {
    [self cancelLong];
    self.lastPress = 0;
}

@end
