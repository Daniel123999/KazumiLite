#import <Foundation/Foundation.h>

/// A tiny loopback HTTP proxy used on iOS 9.
///
/// iOS 9's trust store is missing several roots (for example ISRG Root X1),
/// and WKWebView / AVPlayer always perform their own TLS validation.  Many
/// video sites use Let's Encrypt or an incomplete certificate chain, so the
/// system refuses to load them even though KLHttp (which accepts any server
/// trust) can fetch them fine.
///
/// KLStreamProxy fetches remote resources through a trust-bypassing
/// NSURLSession and re-serves them from http://127.0.0.1:<port>/, rewriting
/// HLS playlists, HTML and JavaScript URLs so that WKWebView / AVPlayer only
/// ever talk to the local loopback address.
@interface KLStreamProxy : NSObject

+ (instancetype)shared;

/// Starts the loopback server on an ephemeral port. Safe to call repeatedly.
- (BOOL)start;
- (BOOL)isRunning;

@property (nonatomic, readonly) NSUInteger port;

/// User-Agent used when fetching remote resources.
@property (nonatomic, copy) NSString *userAgent;
/// Referer used when a proxy URL does not carry its own referer.
@property (nonatomic, copy) NSString *defaultReferer;

/// http://127.0.0.1:<port>/p/<base64url>  (media / generic resource)
- (NSString *)proxyURLForRemoteURL:(NSString *)remoteURL referer:(NSString *)referer;

/// Same as above but preserves the remote query string in the proxy URL so
/// that JavaScript reading `location.search` still sees it.  Use this for
/// HTML pages (play pages, parser iframes).
- (NSString *)proxyPageURLForRemoteURL:(NSString *)remoteURL referer:(NSString *)referer;

/// Returns the remote URL encoded inside a proxy URL, or nil.
- (NSString *)remoteURLForProxyURL:(NSString *)url;

/// YES if the URL points at the local proxy.
- (BOOL)isProxyURL:(NSString *)url;

@end
