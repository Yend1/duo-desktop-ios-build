#import "DuoConsole.h"
#import "CryptoManager.h"
#import "PairManager.h"
#import "AppListResponse.h"
#import "ServerInfoResponse.h"
#import "StreamFrameViewController.h"
#import "TemporaryApp.h"
#import <Limelight.h>

@interface DuoConsole () <PairCallback>
@property(nonatomic, strong) UILabel *message;
@property(nonatomic, strong) UIButton *action;
@property(nonatomic, strong) NSOperationQueue *work;
@property(nonatomic) BOOL closed, streamed;
@end

@implementation DuoConsole
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Windows sign-in";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Back to Duo" style:UIBarButtonItemStylePlain target:self action:@selector(leave)];
    self.message = [UILabel new];
    self.message.numberOfLines = 0;
    self.message.textAlignment = NSTextAlignmentCenter;
    self.action = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.action addTarget:self action:@selector(start) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.message, self.action]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    [self.view addSubview:stack];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:g.centerYAnchor],
        [stack.widthAnchor constraintLessThanOrEqualToAnchor:g.widthAnchor constant:-32],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:380]
    ]];
    self.work = [NSOperationQueue new];
    self.work.maxConcurrentOperationCount = 1;
    if (self.serverCertificate.length) [self start];
    else {
        self.message.text = @"Pair this Duo once with Sunshine on your PC. After pairing, you can enter your usual PIN on the Windows sign-in screen.";
        [self.action setTitle:@"Pair with PC" forState:UIControlStateNormal];
    }
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (self.streamed) [self leave];
}
- (void)leave {
    if (self.closed) return;
    self.closed = YES;
    [self.work cancelAllOperations];
    [self.navigationController dismissViewControllerAnimated:YES completion:self.finished];
}
- (void)start {
    self.action.hidden = YES;
    self.message.text = @"Connecting to your PC…";
    NSData *certificate = self.serverCertificate;
    [self.work addOperationWithBlock:^{
        [CryptoManager generateKeyPairUsingSSL];
        HttpManager *http = [[HttpManager alloc] initWithAddress:self.pcAddress httpsPort:47984 serverCert:certificate];
        if (!certificate.length) {
            PairManager *pair = [[PairManager alloc] initWithManager:http clientCert:[CryptoManager readCertFromFile] callback:self];
            [self.work addOperation:pair];
            return;
        }
        ServerInfoResponse *info = [ServerInfoResponse new];
        [http executeRequestSynchronously:[HttpRequest requestForResponse:info withUrlRequest:[http newServerInfoRequest:true]]];
        if (![info isStatusOk]) {
            if (self.returnIfOffline) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self leave]; });
                return;
            }
            [self pairFailed:@"Couldn’t reach the paired Sunshine host. Check that the PC is on and on the same network."];
            return;
        }
        TemporaryHost *host = [TemporaryHost new];
        host.activeAddress = self.pcAddress;
        [info populateHost:host];
        if (host.pairState != PairStatePaired) {
            [self pairFailed:@"Sunshine no longer recognizes this Duo. Pair it again from Duo Desktop’s Tools menu."];
            return;
        }
        AppListResponse *apps = [AppListResponse new];
        [http executeRequestSynchronously:[HttpRequest requestForResponse:apps withUrlRequest:[http newAppListRequest]]];
        for (TemporaryApp *app in [apps isStatusOk] ? [apps getAppList] : [NSSet set]) {
            if (![app.name isEqualToString:@"Desktop"]) continue;
            if (host.currentGame.integerValue && ![host.currentGame isEqual:app.id]) {
                [self pairFailed:@"Another Sunshine application is running on the PC. End that session before opening Desktop."];
                return;
            }
            StreamConfiguration *config = [StreamConfiguration new];
            config.host = self.pcAddress;
            config.httpsPort = 47984;
            config.serverCert = certificate;
            config.appID = app.id;
            config.appName = app.name;
            config.width = 1280;
            config.height = 720;
            config.frameRate = 30;
            config.bitRate = 3000;
            config.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
            config.supportedVideoFormats = VIDEO_FORMAT_H264;
            config.serverCodecModeSupport = host.serverCodecModeSupport;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.closed || !self.view.window) return;
                StreamFrameViewController *stream = [StreamFrameViewController new];
                stream.streamConfig = config;
                self.streamed = YES;
                [self.navigationController pushViewController:stream animated:YES];
            });
            return;
        }
        [self pairFailed:@"Sunshine’s Desktop stream is unavailable. Check its Applications list on the PC."];
    }];
}
- (void)startPairing:(NSString *)code {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.closed) self.message.text = [NSString stringWithFormat:@"Enter %@ on the PIN page in Sunshine on the PC to pair this Duo.", code];
    });
}
- (void)pairSuccessful:(NSData *)certificate {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.closed) return;
        if (!certificate.length || !self.rememberCertificate(certificate)) {
            [self pairFailed:@"Couldn’t save this pairing on the Duo."];
            return;
        }
        self.serverCertificate = certificate;
        [self start];
    });
}
- (void)alreadyPaired {
    [self pairFailed:@"Remove this Duo from Sunshine’s paired devices, then pair again here."];
}
- (void)pairFailed:(NSString *)reason {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.closed) return;
        self.message.text = reason;
        [self.action setTitle:@"Try again" forState:UIControlStateNormal];
        self.action.hidden = NO;
    });
}
@end
