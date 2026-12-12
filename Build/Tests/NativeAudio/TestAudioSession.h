#import <Foundation/Foundation.h>

// Supply the route and latency reported by AVAudioSession on the host.
@interface TestAudioSession : NSObject
@property double outputLatency;
@property(copy) NSString *portType;
+ (instancetype)sharedInstance;
- (instancetype)currentRoute;
- (NSArray<TestAudioSession *> *)outputs;
@end
@implementation TestAudioSession
+ (instancetype)sharedInstance {
    static TestAudioSession *session;
    if (!session)
        session = [TestAudioSession new];
    return session;
}
- (instancetype)currentRoute {
    return self;
}
- (NSArray<TestAudioSession *> *)outputs {
    return self.portType ? @[ self ] : @[];
}
@end
#define AVAudioSession TestAudioSession
#define AVAudioSessionPortDescription TestAudioSession
#define AVAudioSessionPortHDMI @"HDMIOutput"
#define AVAudioSessionRouteChangeNotification @"TestAudioSessionRouteChange"
