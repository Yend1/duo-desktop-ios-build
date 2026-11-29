#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <UIKit/UIHingeInteraction.h>
#import <UIKit/UIViewReservedRegion.h>
#import <WebKit/WebKit.h>
#import <arpa/inet.h>
#import <sys/socket.h>
#import <unistd.h>
#ifdef DUO_CONSOLE
#import "DuoConsole.h"
#import "AppDelegate.h"
#define SDL_MAIN_HANDLED
#import <SDL.h>
#endif

static NSDictionary *keyQuery(void) {
  return @{
    (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
    (__bridge id)kSecAttrService : @"DuoDesktopPairing",
    (__bridge id)kSecAttrAccount : @"pc"
  };
}
static NSDictionary *saved(void) {
  NSMutableDictionary *q = [keyQuery() mutableCopy];
  q[(__bridge id)kSecReturnData] = @YES;
  CFTypeRef data = NULL;
  if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &data) != errSecSuccess)
    return nil;
  return [NSJSONSerialization JSONObjectWithData:CFBridgingRelease(data)
                                         options:0
                                           error:nil];
}
static BOOL save(NSDictionary *value) {
  NSData *d = [NSJSONSerialization dataWithJSONObject:value
                                              options:0
                                                error:nil];
  if (!d)
    return NO;
  NSDictionary *v = @{
    (__bridge id)kSecValueData : d,
    (__bridge id)kSecAttrAccessible :
        (__bridge id)kSecAttrAccessibleWhenUnlockedThisDeviceOnly
  };
  OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)keyQuery(),
                              (__bridge CFDictionaryRef)v);
  if (st == errSecItemNotFound) {
    NSMutableDictionary *q = [keyQuery() mutableCopy];
    [q addEntriesFromDictionary:v];
    st = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
  }
  return st == errSecSuccess;
}
static NSString *json(id obj) {
  NSData *data =
      [NSJSONSerialization dataWithJSONObject:obj
                                      options:NSJSONWritingFragmentsAllowed
                                        error:nil];
  return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
static BOOL sameOrigin(NSURL *a, NSURL *b) {
  return [a.scheme.lowercaseString isEqual:@"https"] &&
         [a.host.lowercaseString isEqual:b.host.lowercaseString] &&
         [(a.port ?: @443) isEqual:(b.port ?: @443)];
}

@interface DeskSurface : UIView
@property(nonatomic, copy) void (^updateFold)(void);
@end
@implementation DeskSurface
- (void)updateConstraints {
  if (self.updateFold) self.updateFold();
  [super updateConstraints];
}
@end

@interface DeskController
    : UIViewController <WKNavigationDelegate, WKScriptMessageHandler>
@property(nonatomic, strong) NSDictionary *pair;
@property(nonatomic, strong) WKWebView *web;
@property(nonatomic, strong) UIStackView *panel;
@property(nonatomic, strong) UILabel *heading, *detail;
@property(nonatomic, strong) UIButton *retry, *wake;
@property(nonatomic, strong) UIView *pastePanel;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) UIImpactFeedbackGenerator *keyImpact;
@property(nonatomic) BOOL away;
@property(nonatomic) BOOL tabletop;
@property(nonatomic) NSInteger hingeStatus;
#ifdef DUO_CONSOLE
@property(nonatomic, strong) UIButton *consoleButton;
@property(nonatomic) NSTimeInterval lastConsoleTry;
@property(nonatomic, weak) UINavigationController *consoleNav;
#endif
- (void)publishPosture;
- (void)updateCoverOrientation;
- (void)connect;
- (void)accept:(NSURL *)link;
@end
@interface PasteTarget : UIView
@property(nonatomic, copy) void (^receive)(NSString *);
@end
@implementation PasteTarget
- (void)pasteItemProviders:(NSArray<NSItemProvider *> *)providers {
  for (NSItemProvider *p in providers)
    if ([p canLoadObjectOfClass:NSString.class]) {
      [p loadObjectOfClass:NSString.class
          completionHandler:^(id<NSItemProviderReading> item, NSError *error) {
            if ([item isKindOfClass:NSString.class])
              dispatch_async(dispatch_get_main_queue(), ^{
                if (self.receive)
                  self.receive((NSString *)item);
              });
          }];
      break;
    }
}
@end

@implementation DeskController
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
  // Portrait's left edge becomes the top, with the charging port on the left.
  return self.hingeStatus == UIHingeStatusClosed ? UIInterfaceOrientationMaskLandscapeLeft : UIInterfaceOrientationMaskAll;
}
- (void)updateCoverOrientation {
  [self setNeedsUpdateOfSupportedInterfaceOrientations];
  UIWindowScene *scene = self.viewIfLoaded.window.windowScene;
  if (!scene || scene.activationState != UISceneActivationStateForegroundActive) return;
  UIWindowSceneGeometryPreferencesIOS *layout =
      [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:self.supportedInterfaceOrientations];
  [scene requestGeometryUpdateWithPreferences:layout errorHandler:^(NSError *error) {
    NSLog(@"Duo cover orientation request: %@", error.localizedDescription);
  }];
}
- (BOOL)prefersStatusBarHidden { return self.tabletop; }
- (void)setTabletop:(BOOL)tabletop {
  if (_tabletop == tabletop) return;
  _tabletop = tabletop;
  [self setNeedsStatusBarAppearanceUpdate];
}
- (void)loadView {
  DeskSurface *surface = [DeskSurface new];
  __weak DeskController *desk = self;
  surface.updateFold = ^{ [desk publishPosture]; };
  self.view = surface;
}
- (UIButton *)button:(NSString *)title action:(SEL)action {
  UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
  [b setTitle:title forState:UIControlStateNormal];
  [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
  return b;
}
- (void)viewDidLoad {
  [super viewDidLoad];
  if ([UIImpactFeedbackGenerator respondsToSelector:@selector(feedbackGeneratorWithStyle:forView:)])
    self.keyImpact = [UIImpactFeedbackGenerator feedbackGeneratorWithStyle:UIImpactFeedbackStyleHeavy forView:self.view];
  else
    self.keyImpact = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
  if ([UIHingeInteraction instancesRespondToSelector:@selector(initWithUpdateHandler:)]) {
    __weak DeskController *weakSelf = self;
    UIHingeInteraction *interaction = [[UIHingeInteraction alloc]
        initWithUpdateHandler:^(UIHingeInteraction *source, UIHingeInteractionUpdate *update) {
          DeskController *desk = weakSelf;
          BOOL wasClosed = desk.hingeStatus == UIHingeStatusClosed;
          desk.hingeStatus = update.hinge.status;
          if (wasClosed != (desk.hingeStatus == UIHingeStatusClosed)) [desk updateCoverOrientation];
          [desk publishPosture];
        }];
    [self.view addInteraction:interaction];
  }
  self.view.backgroundColor = [UIColor colorWithRed:.065
                                              green:.09
                                               blue:.10
                                              alpha:1];
  self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
  self.heading = [UILabel new];
  self.heading.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
  self.heading.textAlignment = NSTextAlignmentCenter;
  self.detail = [UILabel new];
  self.detail.numberOfLines = 0;
  self.detail.textAlignment = NSTextAlignmentCenter;
  self.retry = [self button:@"Retry connection" action:@selector(connect)];
  self.wake = [self button:@"Wake PC" action:@selector(wakePC)];
  UIButton *link = [self button:@"Enter pairing link"
                         action:@selector(enterLink)];
  self.panel = [[UIStackView alloc] initWithArrangedSubviews:@[
    self.heading, self.detail, self.retry, self.wake, link
  ]];
  self.panel.axis = UILayoutConstraintAxisVertical;
#ifdef DUO_CONSOLE
  self.consoleButton = [self button:@"Windows sign-in" action:@selector(openConsole)];
  [self.panel insertArrangedSubview:self.consoleButton atIndex:3];
#endif
  self.panel.spacing = 12;
  self.panel.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:self.panel];
  UILayoutGuide *g = self.view.safeAreaLayoutGuide;
  [NSLayoutConstraint activateConstraints:@[
    [self.panel.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
    [self.panel.centerYAnchor constraintEqualToAnchor:g.centerYAnchor],
    [self.panel.widthAnchor constraintLessThanOrEqualToConstant:380],
    [self.panel.widthAnchor constraintLessThanOrEqualToAnchor:g.widthAnchor
                                                     constant:-36]
  ]];
  self.pair = saved();
  NSString *setupURL = NSProcessInfo.processInfo.environment[@"DUO_INITIAL_PAIR_URL"];
  if (!self.pair && setupURL.length) {
    [self accept:[NSURL URLWithString:setupURL]];
    if (self.pair) return;
  }
  [self connect];
}
- (void)enterLink {
  UIAlertController *a = [UIAlertController
      alertControllerWithTitle:@"Pair with your PC"
                       message:
                           @"Paste the pairing link from the Duo Desktop host."
                preferredStyle:UIAlertControllerStyleAlert];
  [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
    f.autocapitalizationType = UITextAutocapitalizationTypeNone;
    f.keyboardType = UIKeyboardTypeURL;
  }];
  [a addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                        style:UIAlertActionStyleCancel
                                      handler:nil]];
  [a addAction:[UIAlertAction
                   actionWithTitle:@"Pair"
                             style:UIAlertActionStyleDefault
                           handler:^(UIAlertAction *x) {
                             [self accept:[NSURL URLWithString:a.textFields
                                                                   .firstObject
                                                                   .text]];
                           }]];
  [self presentViewController:a animated:YES completion:nil];
}
- (void)accept:(NSURL *)link {
  if (![link.scheme.lowercaseString isEqual:@"duodesk"] ||
      ![link.host isEqual:@"pair"])
    return;
  NSMutableDictionary *p = [NSMutableDictionary dictionary];
  for (NSURLQueryItem *i in [NSURLComponents componentsWithURL:link
                                       resolvingAgainstBaseURL:NO]
           .queryItems)
    if (i.value)
      p[i.name] = i.value;
  NSURL *url = [NSURL URLWithString:p[@"url"] ?: @""];
  NSCharacterSet *hex =
      [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
  if (![url.scheme isEqual:@"https"] || !url.host.length || url.user ||
      url.password || url.query || url.fragment || [url.path length] > 1 ||
      [p[@"pin"] length] != 64 ||
      [p[@"pin"] rangeOfCharacterFromSet:hex.invertedSet].location !=
          NSNotFound ||
      [p[@"code"] length] < 32)
    return;
  void (^apply)(void) = ^{
    self.pair = [p copy];
    [self connect];
  };
  if (self.pair[@"token"]) {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:@"Replace paired PC?"
                         message:url.host
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"Pair"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) {
                                          apply();
                                        }]];
    [self presentViewController:a animated:YES completion:nil];
  } else
    apply();
}
- (void)connect {
#ifdef DUO_CONSOLE
  if (self.consoleNav) return;
  self.consoleButton.hidden = !self.pair[@"token"];
#endif
  self.tabletop = NO;
  [self.timer invalidate];
  self.timer = nil;
  [self.web.configuration.userContentController
      removeScriptMessageHandlerForName:@"duo"];
  [self.web stopLoading];
  [self.web removeFromSuperview];
  self.web = nil;
  self.panel.hidden = NO;
  self.retry.hidden = !self.pair;
  self.wake.hidden = ![self.pair[@"mac"] length];
  self.heading.text = self.pair ? @"Connecting to your PC" : @"Pair your Duo";
  self.detail.text = self.pair
                         ? @"Opening your saved desktop…"
                         : @"On your PC, open Duo Desktop Host and choose Pair "
                           @"a Duo. Scan its QR code with Camera.";
  if (!self.pair)
    return;
  WKWebViewConfiguration *c = [WKWebViewConfiguration new];
  c.allowsInlineMediaPlayback = YES;
  c.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
  c.websiteDataStore = WKWebsiteDataStore.nonPersistentDataStore;
  NSDictionary *secret = self.pair[@"token"]
                             ? @{@"token" : self.pair[@"token"]}
                             : @{@"code" : self.pair[@"code"] ?: @""};
  double zoom = [[NSUserDefaults standardUserDefaults] doubleForKey:@"DuoZoom"];
  NSString *initial = [NSString
      stringWithFormat:@"window.duoAuth=%@;window.duoWake=%@;window.duoMuted=%@;window.duoProBook=%@;window.duoCropDesktop=%@;window.duoZoom=%f",
                       json(secret),
                       [self.pair[@"mac"] length] ? @"true" : @"false",
                       [[NSUserDefaults standardUserDefaults] boolForKey:@"DuoMuted"] ? @"true" : @"false",
                       [[NSUserDefaults standardUserDefaults] boolForKey:@"DuoProBook"] ? @"true" : @"false",
                       [[NSUserDefaults standardUserDefaults] boolForKey:@"DuoCropDesktop"] ? @"true" : @"false",
                       MAX(1, MIN(5, zoom))];
#ifdef DUO_CONSOLE
  initial = [initial stringByAppendingString:@";window.duoConsoleAvailable=true"];
#endif
  [c.userContentController
      addUserScript:
          [[WKUserScript alloc]
                initWithSource:initial
                 injectionTime:WKUserScriptInjectionTimeAtDocumentStart
              forMainFrameOnly:YES]];
  [c.userContentController addScriptMessageHandler:self name:@"duo"];
  self.web = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:c];
  self.web.autoresizingMask =
      UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
  self.web.navigationDelegate = self;
  self.web.scrollView.scrollEnabled = NO;
  self.web.scrollView.contentInsetAdjustmentBehavior =
      UIScrollViewContentInsetAdjustmentNever;
  self.web.hidden = YES;
  [self.view insertSubview:self.web atIndex:0];
  NSURL *u = [NSURL URLWithString:self.pair[@"url"]];
  [self.web
      loadRequest:[NSURLRequest
                       requestWithURL:u
                          cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                      timeoutInterval:8]];
}
- (void)webView:(WKWebView *)w
    decidePolicyForNavigationAction:(WKNavigationAction *)a
                    decisionHandler:(void (^)(WKNavigationActionPolicy))reply {
  reply(
      a.targetFrame.mainFrame &&
              sameOrigin(a.request.URL, [NSURL URLWithString:self.pair[@"url"]])
          ? WKNavigationActionPolicyAllow
          : WKNavigationActionPolicyCancel);
}
- (void)webView:(WKWebView *)w
    didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)c
                    completionHandler:
                        (void (^)(NSURLSessionAuthChallengeDisposition,
                                  NSURLCredential *))reply {
  NSURLProtectionSpace *s = c.protectionSpace;
  NSURL *u = [NSURL URLWithString:self.pair[@"url"]];
  if ([s.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust] &&
      [s.host.lowercaseString isEqual:u.host.lowercaseString] &&
      s.port == (u.port ?: @443).integerValue && s.serverTrust) {
    SecCertificateRef crt = SecTrustGetCertificateAtIndex(s.serverTrust, 0);
    if (crt) {
      NSData *d = CFBridgingRelease(SecCertificateCopyData(crt));
      unsigned char h[32];
      CC_SHA256(d.bytes, (CC_LONG)d.length, h);
      NSMutableString *fp = [NSMutableString string];
      for (int i = 0; i < 32; i++)
        [fp appendFormat:@"%02x", h[i]];
      if ([fp isEqual:self.pair[@"pin"]]) {
        reply(NSURLSessionAuthChallengeUseCredential,
              [NSURLCredential credentialForTrust:s.serverTrust]);
        return;
      }
    }
  }
  reply(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}
- (void)webView:(WKWebView *)w didFinishNavigation:(WKNavigation *)n {
  if (w != self.web)
    return;
  self.panel.hidden = YES;
  w.hidden = NO;
  [self.view setNeedsUpdateConstraints];
  [self viewDidLayoutSubviews];
}
- (void)offline:(WKWebView *)w error:(NSError *)e {
  if (w != self.web || e.code == NSURLErrorCancelled)
    return;
  self.tabletop = NO;
  self.panel.hidden = NO;
  w.hidden = YES;
  self.heading.text = @"PC unavailable";
  self.detail.text = @"Check that the PC is awake, the host is open, and the "
                     @"Duo can reach its network.";
  [self.timer invalidate];
#ifdef DUO_CONSOLE
  if ([self tryConsoleAutomatically]) return;
#endif
  if (!self.away)
    self.timer = [NSTimer scheduledTimerWithTimeInterval:6
                                                  target:self
                                                selector:@selector(timedRetry:)
                                                userInfo:nil
                                                 repeats:NO];
}
- (void)timedRetry:(NSTimer *)sender {
  [self connect];
}
#ifdef DUO_CONSOLE
- (BOOL)tryConsoleAutomatically {
  if (!self.pair[@"consoleCert"] || self.away || self.presentedViewController ||
      NSProcessInfo.processInfo.systemUptime - self.lastConsoleTry < 15) return NO;
  return [self showConsole:YES resetPairing:NO];
}
- (void)openConsole { [self showConsole:NO resetPairing:NO]; }
- (BOOL)showConsole:(BOOL)automatic resetPairing:(BOOL)reset {
  NSURL *url = [NSURL URLWithString:self.pair[@"url"]];
  if (!url.host.length || !self.pair[@"token"] || self.away || self.presentedViewController) return NO;
  DuoConsole *console = [DuoConsole new];
  console.pcAddress = url.host;
  NSString *savedCert = self.pair[@"consoleCert"];
  if (savedCert && !reset) console.serverCertificate = [[NSData alloc] initWithBase64EncodedString:savedCert options:0];
  if (automatic && !console.serverCertificate.length) return NO;
  console.returnIfOffline = automatic;
  NSString *pcIdentity = self.pair[@"pin"];
  __weak DeskController *weakDesk = self;
  console.rememberCertificate = ^BOOL(NSData *certificate) {
    DeskController *desk = weakDesk;
    if (![desk.pair[@"pin"] isEqual:pcIdentity]) return NO;
    NSMutableDictionary *pair = [desk.pair mutableCopy];
    pair[@"consoleCert"] = [certificate base64EncodedStringWithOptions:0];
    if (!save(pair)) return NO;
    desk.pair = pair;
    return YES;
  };
  console.finished = ^{
    DeskController *desk = weakDesk;
    desk.consoleNav = nil;
    desk.lastConsoleTry = NSProcessInfo.processInfo.systemUptime;
    if (!desk.away) [desk connect];
  };
  self.lastConsoleTry = NSProcessInfo.processInfo.systemUptime;
  [self.timer invalidate];
  [self.web evaluateJavaScript:@"window.duoPause?.()" completionHandler:nil];
  UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:console];
  nav.modalPresentationStyle = UIModalPresentationFullScreen;
  self.consoleNav = nav;
  [self presentViewController:nav animated:YES completion:nil];
  return YES;
}
#endif
- (void)webView:(WKWebView *)w
    didFailProvisionalNavigation:(WKNavigation *)n
                       withError:(NSError *)e {
  [self offline:w error:e];
}
- (void)webView:(WKWebView *)w
    didFailNavigation:(WKNavigation *)n
            withError:(NSError *)e {
  [self offline:w error:e];
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)w {
  if (!self.away)
    [self connect];
}
- (void)viewDidLayoutSubviews {
  [super viewDidLayoutSubviews];
  [self publishPosture];
  CGSize s = self.web.bounds.size;
  [self.web
      evaluateJavaScript:[NSString
                             stringWithFormat:@"window.duoResize?.(%d,%d)",
                                              (int)round(s.width),
                                              (int)round(s.height)]
       completionHandler:nil];
}
- (void)publishPosture {
  if (!self.web || self.web.hidden) return;
  NSString *mode = @"flat";
  NSString *axis = @"none";
  CGFloat top = .5, bottom = .5;
  CGRect bounds = self.web.bounds;
  if ([self.view respondsToSelector:@selector(reservedRegionsOfKind:options:)]) {
    if (self.hingeStatus == UIHingeStatusClosed) mode = @"closed";
    if (CGRectGetHeight(bounds) <= 0) return;
    for (UIViewReservedRegion *region in [self.view reservedRegionsOfKind:UIViewReservedRegionKind.divisionRegionKind
                                                                 options:UIViewReservedRegionQueryOptionsIncludeInactive]) {
      CGRect r = [self.web convertRect:region.frame fromView:self.view];
      if (CGRectIsNull(r) || CGRectIsInfinite(r)) continue;
      if (CGRectGetWidth(r) > CGRectGetHeight(r)) {
        CGFloat topEdge = (CGRectGetMinY(r) - CGRectGetMinY(bounds)) / CGRectGetHeight(bounds);
        CGFloat bottomEdge = (CGRectGetMaxY(r) - CGRectGetMinY(bounds)) / CGRectGetHeight(bounds);
        if (!(0 < topEdge && topEdge <= bottomEdge && bottomEdge < 1)) continue;
        axis = @"horizontal";
        top = topEdge;
        bottom = bottomEdge;
        if (self.hingeStatus == UIHingeStatusPartiallyOpen && region.isActive) mode = @"tabletop";
        break;
      } else if (CGRectGetHeight(r) > 0) {
        axis = @"vertical";
        break;
      }
    }
  }
  [self.web evaluateJavaScript:[NSString stringWithFormat:@"window.duoPosture?.('%@',%.7f,%.7f,'%@')",mode,top,bottom,axis] completionHandler:nil];
}
- (void)userContentController:(WKUserContentController *)c
      didReceiveScriptMessage:(WKScriptMessage *)m {
  if (m.webView != self.web || !m.frameInfo.mainFrame ||
      !sameOrigin(m.frameInfo.request.URL,
                  [NSURL URLWithString:self.pair[@"url"]]) ||
      ![m.body isKindOfClass:NSDictionary.class])
    return;
  NSString *op = m.body[@"op"], *v = m.body[@"v"];
  if (![v isKindOfClass:NSString.class])
    return;
#ifdef DUO_CONSOLE
  if ([op isEqual:@"console"]) { [self openConsole]; return; }
  if ([op isEqual:@"consoleAuto"]) { [self tryConsoleAutomatically]; return; }
  if ([op isEqual:@"consolePair"]) { [self showConsole:NO resetPairing:YES]; return; }
#endif
  if ([op isEqual:@"keyImpact"] && !self.away) {
    [self.keyImpact impactOccurredWithIntensity:1.0];
    [self.keyImpact prepare];
    return;
  }
  if ([op isEqual:@"paired"] && v.length >= 32 && v.length <= 128) {
    NSMutableDictionary *p = [self.pair mutableCopy];
    p[@"token"] = v;
    [p removeObjectForKey:@"code"];
    if (save(p))
      self.pair = p;
  }
  if ([op isEqual:@"unpaired"]) {
    SecItemDelete((__bridge CFDictionaryRef)keyQuery());
    self.pair = nil;
    [self connect];
  }
  if ([op isEqual:@"clipboard"] && !self.away && v.length <= 1048576)
    [UIPasteboard.generalPasteboard
        setItems:@[ @{@"public.utf8-plain-text" : v} ]
         options:@{UIPasteboardOptionLocalOnly : @YES}];
  if ([op isEqual:@"paste"])
    [self showPaste];
  if ([op isEqual:@"wake"])
    [self wakePC];
  if ([op isEqual:@"tabletop"])
    self.tabletop = [v isEqual:@"on"];
  if ([op isEqual:@"sound"])
    [[NSUserDefaults standardUserDefaults] setBool:[v isEqual:@"off"] forKey:@"DuoMuted"];
  if ([op isEqual:@"probook"])
    [[NSUserDefaults standardUserDefaults] setBool:[v isEqual:@"on"] forKey:@"DuoProBook"];
  if ([op isEqual:@"framing"])
    [[NSUserDefaults standardUserDefaults] setBool:[v isEqual:@"fill"] forKey:@"DuoCropDesktop"];
  if ([op isEqual:@"zoom"])
    [[NSUserDefaults standardUserDefaults]
        setDouble:MAX(1, MIN(5, v.doubleValue))
           forKey:@"DuoZoom"];
}
- (void)dismissPaste {
  [self.pastePanel removeFromSuperview];
  self.pastePanel = nil;
}
- (void)showPaste {
  [self dismissPaste];
  PasteTarget *target = [PasteTarget new];
  target.pasteConfiguration = [[UIPasteConfiguration alloc]
      initWithTypeIdentifiersForAcceptingClass:NSString.class];
  __weak DeskController *weakSelf = self;
  target.receive = ^(NSString *v) {
    [weakSelf.web
        evaluateJavaScript:[@"window.duoPaste("
                               stringByAppendingFormat:@"%@)", json(v)]
         completionHandler:nil];
    [weakSelf dismissPaste];
  };
  UIPasteControl *control = [[UIPasteControl alloc]
      initWithConfiguration:[UIPasteControlConfiguration new]];
  control.target = target;
  UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
    control, [self button:@"Cancel" action:@selector(dismissPaste)]
  ]];
  stack.spacing = 14;
  stack.backgroundColor = UIColor.secondarySystemBackgroundColor;
  stack.layer.cornerRadius = 12;
  stack.translatesAutoresizingMaskIntoConstraints = NO;
  [stack addSubview:target];
  [self.view addSubview:stack];
  self.pastePanel = stack;
  [NSLayoutConstraint activateConstraints:@[
    [stack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
    [stack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor]
  ]];
}
- (void)wakePC {
  NSString *mac =
      [[self.pair[@"mac"] ?: @"" stringByReplacingOccurrencesOfString:@"-"
                                                           withString:@""]
          stringByReplacingOccurrencesOfString:@":"
                                    withString:@""];
  struct sockaddr_in dest = {0};
  dest.sin_family = AF_INET;
  dest.sin_port = htons(9);
  if (mac.length != 12 ||
      inet_pton(AF_INET, [self.pair[@"broadcast"] UTF8String],
                &dest.sin_addr) != 1)
    return;
  unsigned char packet[102];
  memset(packet, 255, 6);
  for (int i = 0; i < 6; i++) {
    unsigned v = 0;
    [[NSScanner
        scannerWithString:[mac substringWithRange:NSMakeRange(i * 2, 2)]]
        scanHexInt:&v];
    for (int j = 0; j < 16; j++)
      packet[6 + j * 6 + i] = v;
  }
  int fd = socket(AF_INET, SOCK_DGRAM, 0), yes = 1;
  if (fd < 0)
    return;
  setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
  ssize_t count = sendto(fd, packet, sizeof(packet), 0,
                         (struct sockaddr *)&dest, sizeof(dest));
  close(fd);
  NSString *msg = count == sizeof(packet)
                      ? @"Wake request sent. Waiting for the PC…"
                      : @"Wake is unavailable on this network.";
  self.detail.text = msg;
  [self.web
      evaluateJavaScript:
          [NSString
              stringWithFormat:@"typeof note==='function'&&note(%@)", json(msg)]
       completionHandler:nil];
}
@end

@interface DeskScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) DeskController *desk;
@end
@implementation DeskScene
- (UIInterfaceOrientationMask)supportedInterfaceOrientationsForWindowScene:(UIWindowScene *)scene {
  return self.desk ? self.desk.supportedInterfaceOrientations : UIInterfaceOrientationMaskAll;
}
- (void)scene:(UIScene *)scene
    willConnectToSession:(UISceneSession *)session
                 options:(UISceneConnectionOptions *)options {
  self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
  self.desk = [DeskController new];
  self.window.rootViewController = self.desk;
#ifdef DUO_CONSOLE
  ((AppDelegate *)UIApplication.sharedApplication.delegate).window = self.window;
#endif
  [self.window makeKeyAndVisible];
  if (options.URLContexts.anyObject)
    [self.desk accept:options.URLContexts.anyObject.URL];
}
- (void)scene:(UIScene *)scene
    openURLContexts:(NSSet<UIOpenURLContext *> *)contexts {
  [self.desk accept:contexts.anyObject.URL];
}
- (void)sceneWillResignActive:(UIScene *)scene {
  self.desk.away = YES;
  [self.desk.timer invalidate];
  [self.desk.web evaluateJavaScript:@"window.duoPause?.()"
                  completionHandler:nil];
}
- (void)sceneDidBecomeActive:(UIScene *)scene {
  self.desk.away = NO;
#ifdef DUO_CONSOLE
  if (self.desk.consoleNav) return;
#endif
  [self.desk.keyImpact prepare];
  [self.desk updateCoverOrientation];
  if (self.desk.web.hidden && self.desk.pair)
    [self.desk connect];
  else
    [self.desk.web evaluateJavaScript:@"window.duoResume?.()"
                    completionHandler:nil];
}
@end
#ifdef DUO_CONSOLE
@interface DuoApp : AppDelegate
#else
@interface DuoApp : UIResponder <UIApplicationDelegate>
#endif
@end
@implementation DuoApp
@end
int main(int argc, char **argv) {
  @autoreleasepool {
#ifdef DUO_CONSOLE
    SDL_SetMainReady();
#endif
    return UIApplicationMain(argc, argv, nil, NSStringFromClass(DuoApp.class));
  }
}
