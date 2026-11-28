#import "KLVideoResolver.h"
#import "KLHttp.h"
#import "KLTheme.h"
#import "KLStreamProxy.h"

static BOOL KLIsAdURL(NSString *url) {
    NSString *u = url.lowercaseString;
    NSArray *bad = @[@"googleads", @"googlesyndication", @"prestrain", @"adtrafficquality", @"doubleclick",
                     @"/ad/", @"ads.", @"adposter", @"advert", @"banner", @"preroll", @"vast.", @"/ads"];
    for (NSString *b in bad) if ([u containsString:b]) return YES;
    return NO;
}

static NSString *KLMobileUserAgent(void) {
    return @"Mozilla/5.0 (iPhone; CPU iPhone OS 9_3_6 like Mac OS X) AppleWebKit/601.1.46 (KHTML, like Gecko) Version/9.0 Mobile/13G37 Safari/601.1";
}

static NSString *KLResponseHeader(NSHTTPURLResponse *response, NSString *name) {
    id direct = response.allHeaderFields[name];
    if ([direct isKindOfClass:[NSString class]]) return direct;
    for (NSString *key in response.allHeaderFields) {
        if ([key isKindOfClass:[NSString class]] && [key caseInsensitiveCompare:name] == NSOrderedSame) {
            id value = response.allHeaderFields[key];
            return [value isKindOfClass:[NSString class]] ? value : [value description];
        }
    }
    return nil;
}

@interface KLVideoResolver () <WKScriptMessageHandler, WKNavigationDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, copy) void (^completion)(NSString *, NSDictionary *, NSError *);
@property (nonatomic, strong) NSTimer *timeoutTimer;
@property (nonatomic, copy) NSString *pageURL;
@property (nonatomic, strong) KLRule *rule;
@property (nonatomic, assign) BOOL finished;
@property (nonatomic, assign) NSInteger generation;
@end

@implementation KLVideoResolver

+ (instancetype)shared {
    static KLVideoResolver *resolver = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ resolver = [[KLVideoResolver alloc] init]; });
    return resolver;
}

#pragma mark - URL helpers

- (NSString *)remoteForURL:(NSString *)url {
    if (![url isKindOfClass:[NSString class]]) return url;
    NSString *remote = [[KLStreamProxy shared] remoteURLForProxyURL:url];
    return remote.length ? remote : url;
}

- (BOOL)isDirectMediaURL:(NSString *)url {
    if ([url hasPrefix:@"file://"]) return YES;
    NSString *remote = [self remoteForURL:url];
    if (![remote isKindOfClass:[NSString class]] || remote.length == 0) return NO;
    NSString *path = remote.lowercaseString;
    NSRange query = [path rangeOfString:@"?"];
    if (query.location != NSNotFound) path = [path substringToIndex:query.location];
    NSRange fragment = [path rangeOfString:@"#"];
    if (fragment.location != NSNotFound) path = [path substringToIndex:fragment.location];
    for (NSString *extension in @[@".m3u8", @".mp4", @".flv", @".webm"]) {
        if ([path hasSuffix:extension]) return YES;
    }
    // Common CDN layouts such as /mp4/12345/index.m3u8 are covered by the
    // suffix check above; also accept explicit media path segments.
    if ([path containsString:@"/m3u8/"] || [path containsString:@"/mp4/"]) return YES;
    return NO;
}

- (NSString *)absoluteURL:(NSString *)url base:(NSString *)base {
    if (![url isKindOfClass:[NSString class]] || url.length == 0) return nil;
    NSString *value = [url stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    value = [value stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
    value = [value stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    if ([value hasPrefix:@"//"]) return [@"https:" stringByAppendingString:value];
    if ([value hasPrefix:@"http://"] || [value hasPrefix:@"https://"]) return value;
    NSURL *baseURL = [NSURL URLWithString:base];
    NSURL *resolved = baseURL ? [NSURL URLWithString:value relativeToURL:baseURL] : nil;
    return resolved.absoluteString;
}

- (NSString *)extractMediaURLFromText:(NSString *)text baseURL:(NSString *)baseURL {
    if (text.length == 0) return nil;
    NSString *normalized = [text stringByReplacingOccurrencesOfString:@"\\/" withString:@"/"];
    normalized = [normalized stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];

    NSMutableArray *candidates = [NSMutableArray array];
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"https?:[^\"'\\s<>\\\\]+?\\.(?:m3u8|mp4|flv|webm)(?:[^\"'\\s<>\\\\]*)?"
                                                                           options:NSRegularExpressionCaseInsensitive
                                                                             error:NULL];
    NSArray *matches = [regex matchesInString:normalized options:0 range:NSMakeRange(0, normalized.length)];
    for (NSTextCheckingResult *match in matches) {
        NSString *candidate = [normalized substringWithRange:match.range];
        if (KLIsAdURL(candidate)) continue;
        [candidates addObject:candidate];
    }

    if (candidates.count == 0) {
        NSRegularExpression *relative = [NSRegularExpression regularExpressionWithPattern:@"[\"']([^\"']+?\\.(?:m3u8|mp4)(?:\\?[^\"']*)?)[\"']"
                                                                                 options:NSRegularExpressionCaseInsensitive
                                                                                   error:NULL];
        NSArray *relativeMatches = [relative matchesInString:normalized options:0 range:NSMakeRange(0, normalized.length)];
        for (NSTextCheckingResult *match in relativeMatches) {
            if (match.numberOfRanges < 2) continue;
            NSString *value = [normalized substringWithRange:[match rangeAtIndex:1]];
            NSString *absolute = [self absoluteURL:value base:baseURL];
            if (absolute.length && !KLIsAdURL(absolute)) [candidates addObject:absolute];
        }
    }

    // HLS is the most reliable format on iOS 9; prefer it over mp4 previews.
    for (NSString *candidate in candidates) {
        if ([candidate.lowercaseString containsString:@".m3u8"]) return candidate;
    }
    return candidates.firstObject;
}

#pragma mark - Resolve

- (void)resolvePage:(NSString *)pageURL rule:(KLRule *)rule completion:(void (^)(NSString *, NSDictionary *, NSError *))completion {
    [self cancel];
    self.generation += 1;
    NSInteger generation = self.generation;
    self.pageURL = pageURL;
    self.rule = rule;
    self.completion = completion;
    self.finished = NO;

    if (!pageURL.length) {
        [self finishWithURL:nil error:[NSError errorWithDomain:@"KLVideo" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"播放地址为空"}]];
        return;
    }
    if ([pageURL hasPrefix:@"file://"]) {
        [self finishWithURL:pageURL error:nil];
        return;
    }
    if ([self isDirectMediaURL:pageURL]) {
        [self finishWithURL:pageURL error:nil];
        return;
    }
    if (![pageURL hasPrefix:@"http"]) {
        [self finishWithURL:nil error:[NSError errorWithDomain:@"KLVideo" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"不支持的播放地址"}]];
        return;
    }

    KLStreamProxy *proxy = [KLStreamProxy shared];
    proxy.userAgent = rule.userAgent.length ? rule.userAgent : KLMobileUserAgent();
    proxy.defaultReferer = pageURL;

    // Load the page through the loopback proxy so WKWebView never has to
    // validate the site's (often incomplete / outdated) TLS chain.
    self.timeoutTimer = [NSTimer scheduledTimerWithTimeInterval:35 target:self selector:@selector(timeoutFired:) userInfo:nil repeats:NO];
    [self startWebViewResolve];

    // In parallel, fetch the page directly and look for a media URL. Many
    // sites embed the m3u8/mp4 in the HTML, which is much faster and more
    // reliable than waiting for the page's JavaScript player.
    [self probePageForMedia:pageURL generation:generation];
}

- (void)probePageForMedia:(NSString *)url generation:(NSInteger)generation {
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    headers[@"Referer"] = self.pageURL ?: url;
    headers[@"User-Agent"] = self.rule.userAgent.length ? self.rule.userAgent : KLMobileUserAgent();
    // Guard against accidentally buffering a multi-hundred-MB media file if a
    // play page returns video directly. 1 MB is enough to find an embedded URL.
    headers[@"Range"] = @"bytes=0-1048575";
    [KLHttp GET:url headers:headers completion:^(id json, NSData *data, NSHTTPURLResponse *response, NSError *error) {
        if (self.finished || generation != self.generation) return;

        NSString *finalURL = response.URL.absoluteString;
        if ([self isDirectMediaURL:finalURL]) {
            [self finishWithURL:finalURL error:nil];
            return;
        }
        NSString *contentType = [KLResponseHeader(response, @"Content-Type") lowercaseString];
        if ([contentType hasPrefix:@"video/"] || [contentType containsString:@"mpegurl"]) {
            if (finalURL.length) {
                [self finishWithURL:finalURL error:nil];
                return;
            }
        }

        NSString *html = nil;
        if ([json isKindOfClass:[NSString class]]) {
            html = json;
        } else if (data.length) {
            html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (!html) html = [[NSString alloc] initWithData:data encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
        }
        NSString *media = [self extractMediaURLFromText:html baseURL:finalURL.length ? finalURL : url];
        if (media.length) {
            [self finishWithURL:media error:nil];
        }
    }];
}

- (void)startWebViewResolve {
    WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
    config.allowsInlineMediaPlayback = YES;
    config.mediaPlaybackRequiresUserAction = NO;
    WKUserContentController *controller = [[WKUserContentController alloc] init];
    [controller addScriptMessageHandler:self name:@"klvideo"];
    [controller addScriptMessageHandler:self name:@"kllog"];
    config.userContentController = controller;

    WKUserScript *script = [[WKUserScript alloc] initWithSource:[self hookScript]
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                               forMainFrameOnly:NO];
    [controller addUserScript:script];
    WKUserScript *domHook = [[WKUserScript alloc] initWithSource:[self domScript]
                                                    injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                 forMainFrameOnly:NO];
    [controller addUserScript:domHook];

    self.webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 320, 480) configuration:config];
    self.webView.navigationDelegate = self;
    self.webView.alpha = 0.02;
    self.webView.userInteractionEnabled = NO;
    UIWindow *window = [UIApplication sharedApplication].keyWindow;
    if (!window) window = [[UIApplication sharedApplication].windows firstObject];
    [window addSubview:self.webView];

    NSString *loadURL = [[KLStreamProxy shared] proxyPageURLForRemoteURL:self.pageURL referer:self.pageURL];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:loadURL]
                                                          cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                      timeoutInterval:30];
    if (self.rule.userAgent.length) [request setValue:self.rule.userAgent forHTTPHeaderField:@"User-Agent"];
    [self.webView loadRequest:request];
}

- (NSString *)hookScript {
    return @"(function(){"
        "function send(u){try{if(!u)return;u=String(u);if(u.indexOf('blob:')===0)return;"
        "if(u.indexOf('http')!==0&&u.indexOf('//')!==0)return;"
        "window.webkit.messageHandlers.klvideo.postMessage(u);}catch(e){}}"
        "function scanDoc(d){try{var vs=d.querySelectorAll('video');for(var i=0;i<vs.length;i++){var v=vs[i];var s=v.getAttribute('src')||v.currentSrc;if(s)send(s);var ss=v.querySelectorAll('source');for(var j=0;j<ss.length;j++){send(ss[j].getAttribute('src'));}}}catch(e){}}"
        "function scan(){scanDoc(document);try{var fs=document.querySelectorAll('iframe');for(var k=0;k<fs.length;k++){try{var d=fs[k].contentDocument;if(d)scanDoc(d);}catch(e){}}}catch(e){}}"
        "window.__klScan=scan;"
        "var _open=XMLHttpRequest.prototype.open;XMLHttpRequest.prototype.open=function(m,u){this.__klurl=u;return _open.apply(this,arguments);};"
        "var _send=XMLHttpRequest.prototype.send;XMLHttpRequest.prototype.send=function(){var x=this;x.addEventListener('load',function(){"
        "try{var t=x.responseText||'';t=t.split('\\\\/').join('/');if(t.indexOf('#EXTM3U')>=0){send(x.__klurl);}"
        "if(t.length>0&&t.length<400000){var m=t.match(/https?:\\/\\/[^\"'\\s<>\\\\]+?\\.(?:m3u8|mp4)[^\"'\\s<>\\\\]*/g);if(m){for(var i=0;i<m.length;i++)send(m[i]);}}}catch(e){}});return _send.apply(this,arguments);};"
        "if(window.fetch){var _f=window.fetch;window.fetch=function(){var a=arguments;return _f.apply(this,a).then(function(r){try{r.clone().text().then(function(t){t=t.split('\\\\/').join('/');if(t.indexOf('#EXTM3U')>=0)send(r.url);var m=t.match(/https?:\\/\\/[^\"'\\s<>\\\\]+?\\.(?:m3u8|mp4)[^\"'\\s<>\\\\]*/g);if(m)for(var i=0;i<m.length;i++)send(m[i]);});}catch(e){}return r;});};}"
        "document.addEventListener('DOMContentLoaded',function(){scan();setTimeout(scan,1200);setTimeout(scan,3000);});"
        "setInterval(scan,2500);"
        "})();";
}

- (NSString *)domScript {
    return @"(function(){try{"
        "var html=document.documentElement.outerHTML||'';"
        "var m=html.match(/https?:\\/\\/[^\"'\\s<>\\\\]+?\\.(?:m3u8|mp4)[^\"'\\s<>\\\\]*/g);"
        "if(m){for(var i=0;i<m.length;i++)window.webkit.messageHandlers.klvideo.postMessage(m[i]);}"
        "var vs=document.querySelectorAll('video,source');"
        "for(var k=0;k<vs.length;k++){var s=vs[k].getAttribute('src')||vs[k].currentSrc;if(s)window.webkit.messageHandlers.klvideo.postMessage(s);}"
        "var ifs=document.querySelectorAll('iframe');"
        "for(var j=0;j<ifs.length;j++){var s=ifs[j].getAttribute('src')||ifs[j].getAttribute('data-src');if(s)window.webkit.messageHandlers.kllog.postMessage(s);}"
        "}catch(e){}})();";
}

#pragma mark - Script messages

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    id body = message.body;
    if (![body isKindOfClass:[NSString class]]) return;
    NSString *url = body;
    if (self.finished) return;

    if ([message.name isEqualToString:@"kllog"]) {
        NSString *absolute = [self absoluteURL:url base:self.pageURL];
        if (!absolute.length || KLIsAdURL(absolute)) return;
        if ([self isDirectMediaURL:absolute]) {
            [self finishWithURL:absolute error:nil];
            return;
        }
        if (self.rule.useLegacyParser) {
            // Load the parser iframe through the proxy to sniff deeper.
            NSString *proxied = [[KLStreamProxy shared] proxyPageURLForRemoteURL:absolute referer:self.pageURL];
            [self.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:proxied]]];
        }
        return;
    }

    if ([url hasPrefix:@"//"]) url = [@"https:" stringByAppendingString:url];
    if (![url hasPrefix:@"http"]) return;
    if (KLIsAdURL([self remoteForURL:url])) return;
    if ([self isDirectMediaURL:url]) {
        [self finishWithURL:url error:nil];
    }
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    if (webView != self.webView) return;
    if (!self.finished) [self finishWithURL:nil error:error];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    if (webView != self.webView) return;
    [webView evaluateJavaScript:@"document.documentElement.outerHTML" completionHandler:^(id result, NSError *error) {
        if (self.finished || webView != self.webView) return;
        if (![result isKindOfClass:[NSString class]]) return;
        NSString *media = [self extractMediaURLFromText:result baseURL:self.pageURL];
        if (media.length) [self finishWithURL:media error:nil];
    }];
}

- (void)timeoutFired:(NSTimer *)timer {
    if (!self.finished) {
        [self finishWithURL:nil error:[NSError errorWithDomain:@"KLVideo" code:-3 userInfo:@{NSLocalizedDescriptionKey: @"解析超时，已切换到网页播放"}]];
    }
}

#pragma mark - Finish

- (void)finishWithURL:(NSString *)url error:(NSError *)error {
    if (self.finished) return;
    self.finished = YES;
    [self.timeoutTimer invalidate];
    self.timeoutTimer = nil;

    NSString *finalURL = url;
    if (url.length && ![url hasPrefix:@"file://"]) {
        if ([url hasPrefix:@"//"]) url = [@"https:" stringByAppendingString:url];
        KLStreamProxy *proxy = [KLStreamProxy shared];
        if ([proxy isProxyURL:url]) {
            // Re-wrap so the proxy URL carries a media filename hint
            // (playlist.m3u8 / video.mp4), which AVPlayer uses to pick the
            // right demuxer.
            NSString *remote = [proxy remoteURLForProxyURL:url];
            if (remote.length) finalURL = [proxy proxyURLForRemoteURL:remote referer:self.pageURL];
        } else if ([url hasPrefix:@"http"]) {
            finalURL = [proxy proxyURLForRemoteURL:url referer:self.pageURL];
        }
    }

    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    if (self.pageURL.length) headers[@"Referer"] = self.pageURL;
    if (self.rule.userAgent.length) headers[@"User-Agent"] = self.rule.userAgent;
    else headers[@"User-Agent"] = [KLHttp shared].userAgent;

    void (^done)(NSString *, NSDictionary *, NSError *) = self.completion;
    self.completion = nil;
    if (self.webView) {
        [self.webView stopLoading];
        [self.webView removeFromSuperview];
        self.webView = nil;
    }
    if (done) done(finalURL, headers, error);
}

- (void)cancel {
    self.generation += 1;
    if (self.webView) {
        [self.webView stopLoading];
        [self.webView removeFromSuperview];
        self.webView = nil;
    }
    [self.timeoutTimer invalidate];
    self.timeoutTimer = nil;
    self.completion = nil;
    self.finished = YES;
}

@end
