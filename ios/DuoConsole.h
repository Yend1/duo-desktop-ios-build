#import <UIKit/UIKit.h>

// Presents Moonlight's authenticated Desktop viewer inside the existing Duo scene.
@interface DuoConsole : UIViewController
@property(nonatomic, copy) NSString *pcAddress;
@property(nonatomic, copy) NSData *serverCertificate;
@property(nonatomic) BOOL returnIfOffline;
@property(nonatomic, copy) BOOL (^rememberCertificate)(NSData *);
@property(nonatomic, copy) void (^finished)(void);
@end
