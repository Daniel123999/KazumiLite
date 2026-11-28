#import <UIKit/UIKit.h>

@interface KLWebViewController : UIViewController

- (instancetype)initWithURL:(NSString *)url title:(NSString *)title;
- (instancetype)initWithURL:(NSString *)url title:(NSString *)title headers:(NSDictionary *)headers;

@property (nonatomic, copy) void (^onClose)(void);
/// When YES (default), the page is loaded through KLStreamProxy so that iOS 9
/// can display sites whose TLS chain it does not trust. Turn this off for
/// pages that depend on cookies/login state (e.g. Bangumi token page).
@property (nonatomic, assign) BOOL useProxy;

@end
