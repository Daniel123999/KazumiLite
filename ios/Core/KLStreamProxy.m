#import "KLStreamProxy.h"
#import "KLHttp.h"

#import <sys/socket.h>
#import <sys/time.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>
#import <signal.h>
#import <string.h>

#pragma mark - Base64URL

static NSString *KLBase64URLEncode(NSString *string) {
    if (![string isKindOfClass:[NSString class]]) return @"";
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    NSString *base64 = [data base64EncodedStringWithOptions:0];
    base64 = [base64 stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    base64 = [base64 stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    base64 = [base64 stringByReplacingOccurrencesOfString:@"=" withString:@""];
    return base64 ?: @"";
}

static NSString *KLBase64URLDecode(NSString *string) {
    if (![string isKindOfClass:[NSString class]] || string.length == 0) return nil;
    NSMutableString *base64 = [string mutableCopy];
    [base64 replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, base64.length)];
    [base64 replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, base64.length)];
    while (base64.length % 4 != 0) [base64 appendString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
    if (!data) return nil;
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *KLHeaderValue(NSHTTPURLResponse *response, NSString *name) {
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

static NSString *KLHTTPReason(NSInteger status) {
    switch (status) {
        case 200: return @"OK";
        case 206: return @"Partial Content";
        case 301: return @"Moved Permanently";
        case 302: return @"Found";
        case 304: return @"Not Modified";
        case 400: return @"Bad Request";
        case 403: return @"Forbidden";
        case 404: return @"Not Found";
        case 416: return @"Range Not Satisfiable";
        case 500: return @"Internal Server Error";
        case 502: return @"Bad Gateway";
        default: return @"OK";
    }
}

static NSString *KLJSEscape(NSString *value) {
    NSString *s = [value isKindOfClass:[NSString class]] ? value : @"";
    s = [s stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
    return s;
}

static NSString *KLHTMLEscape(NSString *value) {
    NSString *s = [value isKindOfClass:[NSString class]] ? value : @"";
    s = [s stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    s = [s stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    s = [s stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return s;
}

static BOOL KLShouldForwardHeader(NSString *key) {
    static NSSet *skip = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        skip = [NSSet setWithObjects:@"host", @"connection", @"content-length", @"content-type",
                @"accept-encoding", @"range", @"referer", @"user-agent", @"origin",
                @"cookie", @"accept", @"accept-language", @"upgrade-insecure-requests", nil];
    });
    return ![skip containsObject:key.lowercaseString];
}

#pragma mark - Connection

typedef NS_ENUM(NSInteger, KLProxyBodyKind) {
    KLProxyBodyKindBinary = 0,
    KLProxyBodyKindPlaylist,
    KLProxyBodyKindHTML,
    KLProxyBodyKindCSS
};

@class KLProxyConnection;

@interface KLStreamProxy () <NSURLSessionDataDelegate>
@property (nonatomic, assign) int listenFD;
@property (nonatomic, readwrite) NSUInteger port;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSOperationQueue *delegateQueue;
@property (nonatomic, strong) dispatch_queue_t stateQueue;
@property (nonatomic, strong) NSMutableDictionary *connectionsByTask;

- (void)startTaskForConnection:(KLProxyConnection *)connection range:(NSString *)range;
- (void)acceptLoop:(id)object;
- (void)registerConnection:(KLProxyConnection *)connection forTask:(NSURLSessionDataTask *)task;
- (KLProxyConnection *)connectionForTask:(NSURLSessionTask *)task;
- (void)unregisterTask:(NSURLSessionDataTask *)task;
- (NSString *)proxiedURL:(NSString *)value remote:(NSString *)remote referer:(NSString *)referer;
- (NSString *)rewritePlaylist:(NSString *)text remote:(NSString *)remote referer:(NSString *)referer;
- (NSString *)rewriteHTML:(NSString *)html remote:(NSString *)remote referer:(NSString *)referer;
- (NSString *)rewriteCSS:(NSString *)css remote:(NSString *)remote referer:(NSString *)referer;
- (void)rewriteCSSURLsInMutableString:(NSMutableString *)text remote:(NSString *)remote referer:(NSString *)referer;
- (NSString *)injectionScriptForRemote:(NSString *)remote referer:(NSString *)referer;
@end

@interface KLProxyConnection : NSObject
@property (nonatomic, assign) int fd;
@property (nonatomic, weak) KLStreamProxy *proxy;
@property (nonatomic, strong) NSMutableData *input;
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, strong) NSHTTPURLResponse *response;
@property (nonatomic, copy) NSString *remoteURL;
@property (nonatomic, copy) NSString *finalURL;
@property (nonatomic, copy) NSString *referer;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic, strong) NSDictionary *requestHeaders;
@property (nonatomic, strong) NSData *body;
@property (nonatomic, assign) BOOL headOnly;
@property (nonatomic, assign) BOOL streaming;
@property (nonatomic, assign) BOOL closed;
@property (nonatomic, assign) KLProxyBodyKind kind;

- (instancetype)initWithSocket:(int)fd proxy:(KLStreamProxy *)proxy;
- (void)start;
- (void)handleRequest:(NSString *)headerText body:(NSData *)body;
- (NSInteger)contentLengthFromHeaderText:(NSString *)headerText;
- (KLProxyBodyKind)bodyKindForResponse:(NSHTTPURLResponse *)response;
- (void)beginStreamingWithResponse:(NSHTTPURLResponse *)response;
- (NSString *)inferredContentType;
- (NSString *)effectiveURL;
- (long long)remoteContentLengthForResponse:(NSHTTPURLResponse *)response;
- (NSStringEncoding)declaredEncodingForResponse:(NSHTTPURLResponse *)response;
- (void)writeResponseHead:(NSHTTPURLResponse *)response length:(long long)length;
- (void)writeData:(NSData *)data;
- (void)writeString:(NSString *)string;
- (void)finish;
- (void)failWithError:(NSError *)error;
- (void)close;
@end

#pragma mark - Proxy

@implementation KLStreamProxy

+ (instancetype)shared {
    static KLStreamProxy *proxy = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        proxy = [[KLStreamProxy alloc] init];
    });
    return proxy;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _listenFD = -1;
        _port = 0;
        _stateQueue = dispatch_queue_create("com.kazumilite.streamproxy.state", DISPATCH_QUEUE_SERIAL);
        _connectionsByTask = [NSMutableDictionary dictionary];
        _delegateQueue = [[NSOperationQueue alloc] init];
        _delegateQueue.maxConcurrentOperationCount = 1;
        _delegateQueue.name = @"com.kazumilite.streamproxy.session";
        _userAgent = @"Mozilla/5.0 (iPhone; CPU iPhone OS 9_3_6 like Mac OS X) AppleWebKit/601.1.46 (KHTML, like Gecko) Version/9.0 Mobile/13G37 Safari/601.1";

        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 30;
        config.timeoutIntervalForResource = 3600;
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        config.HTTPMaximumConnectionsPerHost = 8;
        config.HTTPShouldUsePipelining = YES;
        _session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:_delegateQueue];
    }
    return self;
}

- (BOOL)isRunning {
    return self.listenFD >= 0;
}

- (BOOL)start {
    @synchronized (self) {
        if (self.listenFD >= 0) return YES;
        signal(SIGPIPE, SIG_IGN);

        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return NO;

        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_len = sizeof(addr);
        addr.sin_family = AF_INET;
        addr.sin_port = 0;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            close(fd);
            return NO;
        }
        if (listen(fd, 32) != 0) {
            close(fd);
            return NO;
        }
        socklen_t len = sizeof(addr);
        if (getsockname(fd, (struct sockaddr *)&addr, &len) != 0) {
            close(fd);
            return NO;
        }

        self.port = ntohs(addr.sin_port);
        self.listenFD = fd;
        [NSThread detachNewThreadSelector:@selector(acceptLoop:) toTarget:self withObject:nil];
        return YES;
    }
}

- (void)acceptLoop:(id)object {
    while (YES) {
        int listenFD = self.listenFD;
        if (listenFD < 0) break;

        struct sockaddr_in peer;
        socklen_t peerLen = sizeof(peer);
        int clientFD = accept(listenFD, (struct sockaddr *)&peer, &peerLen);
        if (clientFD < 0) {
            if (errno == EINTR) continue;
            if (errno == EBADF || errno == EINVAL) break;
            usleep(20000);
            continue;
        }

        int yes = 1;
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
        setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
        struct timeval sendTimeout;
        sendTimeout.tv_sec = 10;
        sendTimeout.tv_usec = 0;
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, sizeof(sendTimeout));
        struct timeval recvTimeout;
        recvTimeout.tv_sec = 30;
        recvTimeout.tv_usec = 0;
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, sizeof(recvTimeout));

        KLProxyConnection *connection = [[KLProxyConnection alloc] initWithSocket:clientFD proxy:self];
        [connection start];
    }
}

#pragma mark - URL mapping

- (BOOL)isProxyURL:(NSString *)url {
    if (![url isKindOfClass:[NSString class]]) return NO;
    NSString *lower = url.lowercaseString;
    return [lower hasPrefix:@"http://127.0.0.1:"] || [lower hasPrefix:@"http://localhost:"];
}

- (NSString *)proxyURLForRemoteURL:(NSString *)remoteURL referer:(NSString *)referer {
    if (![remoteURL isKindOfClass:[NSString class]] || remoteURL.length == 0) return remoteURL;
    if ([self isProxyURL:remoteURL]) return remoteURL;
    if (![self start]) return remoteURL;

    NSString *payload = [NSString stringWithFormat:@"%@\n%@", referer ?: @"", remoteURL];
    NSString *encoded = KLBase64URLEncode(payload);

    // AVPlayer (and some web players) use the path extension as a hint, so
    // keep a small filename suffix after the opaque payload.
    NSString *hint = @"res";
    NSString *path = remoteURL.lowercaseString;
    NSRange query = [path rangeOfString:@"?"];
    if (query.location != NSNotFound) path = [path substringToIndex:query.location];
    NSRange fragment = [path rangeOfString:@"#"];
    if (fragment.location != NSNotFound) path = [path substringToIndex:fragment.location];
    if ([path hasSuffix:@".m3u8"]) hint = @"playlist.m3u8";
    else if ([path hasSuffix:@".mp4"]) hint = @"video.mp4";
    else if ([path hasSuffix:@".flv"]) hint = @"video.flv";
    else if ([path hasSuffix:@".webm"]) hint = @"video.webm";
    else if ([path hasSuffix:@".ts"]) hint = @"segment.ts";
    else if ([path hasSuffix:@".m4s"]) hint = @"segment.m4s";
    else if ([path hasSuffix:@".aac"]) hint = @"audio.aac";

    return [NSString stringWithFormat:@"http://127.0.0.1:%lu/p/%@/%@", (unsigned long)self.port, encoded, hint];
}

- (NSString *)proxyPageURLForRemoteURL:(NSString *)remoteURL referer:(NSString *)referer {
    NSString *base = [self proxyURLForRemoteURL:remoteURL referer:referer];
    if (!base.length || [base isEqualToString:remoteURL]) return base;

    NSRange queryRange = [remoteURL rangeOfString:@"?"];
    if (queryRange.location == NSNotFound) return base;
    NSString *query = [remoteURL substringFromIndex:queryRange.location + 1];
    NSRange hashRange = [query rangeOfString:@"#"];
    if (hashRange.location != NSNotFound) query = [query substringToIndex:hashRange.location];
    if (query.length == 0) return base;
    return [base stringByAppendingFormat:@"?%@", query];
}

- (NSString *)remoteURLForProxyURL:(NSString *)url {
    if (![url isKindOfClass:[NSString class]]) return nil;
    if (![self isProxyURL:url]) return nil;
    NSRange marker = [url rangeOfString:@"/p/"];
    if (marker.location == NSNotFound) return nil;
    NSString *rest = [url substringFromIndex:marker.location + 3];

    NSRange slash = [rest rangeOfString:@"/"];
    if (slash.location != NSNotFound) rest = [rest substringToIndex:slash.location];
    NSRange query = [rest rangeOfString:@"?"];
    if (query.location != NSNotFound) rest = [rest substringToIndex:query.location];
    NSRange hash = [rest rangeOfString:@"#"];
    if (hash.location != NSNotFound) rest = [rest substringToIndex:hash.location];

    NSString *payload = KLBase64URLDecode(rest);
    if (!payload.length) return nil;
    NSRange newline = [payload rangeOfString:@"\n"];
    if (newline.location == NSNotFound) return payload;
    return [payload substringFromIndex:newline.location + 1];
}

#pragma mark - URL rewriting

- (NSString *)proxiedURL:(NSString *)value remote:(NSString *)remote referer:(NSString *)referer {
    if (![value isKindOfClass:[NSString class]] || value.length == 0) return value;
    NSString *trimmed = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return value;
    // HTML attribute values escape ampersands; decode them before fetching.
    trimmed = [trimmed stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    trimmed = [trimmed stringByReplacingOccurrencesOfString:@"&#38;" withString:@"&"];

    NSString *lower = trimmed.lowercaseString;
    if ([lower hasPrefix:@"#"] || [lower hasPrefix:@"data:"] || [lower hasPrefix:@"blob:"] ||
        [lower hasPrefix:@"javascript:"] || [lower hasPrefix:@"about:"] || [lower hasPrefix:@"mailto:"] ||
        [lower hasPrefix:@"tel:"]) {
        return value;
    }
    if ([self isProxyURL:trimmed]) return trimmed;

    NSString *absolute = trimmed;
    if ([absolute hasPrefix:@"//"]) {
        absolute = [@"https:" stringByAppendingString:absolute];
    } else if (![absolute hasPrefix:@"http://"] && ![absolute hasPrefix:@"https://"]) {
        NSURL *base = [NSURL URLWithString:remote];
        NSURL *resolved = base ? [NSURL URLWithString:absolute relativeToURL:base] : nil;
        if (!resolved) return value;
        absolute = resolved.absoluteString;
    }
    if (![absolute hasPrefix:@"http"]) return value;
    return [self proxyPageURLForRemoteURL:absolute referer:referer];
}

- (NSString *)rewritePlaylist:(NSString *)text remote:(NSString *)remote referer:(NSString *)referer {
    NSMutableString *output = [NSMutableString stringWithCapacity:text.length + 256];
    NSArray *lines = [text componentsSeparatedByString:@"\n"];
    NSRegularExpression *uriRegex = [NSRegularExpression regularExpressionWithPattern:@"URI=\"([^\"]*)\"" options:0 error:NULL];

    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0) {
            [output appendString:@"\n"];
            continue;
        }
        if ([line hasPrefix:@"#"]) {
            NSMutableString *rewritten = [line mutableCopy];
            NSArray *matches = [uriRegex matchesInString:rewritten options:0 range:NSMakeRange(0, rewritten.length)];
            for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
                if (match.numberOfRanges < 2) continue;
                NSRange valueRange = [match rangeAtIndex:1];
                if (valueRange.location == NSNotFound) continue;
                NSString *value = [rewritten substringWithRange:valueRange];
                NSString *proxied = [self proxiedURL:value remote:remote referer:referer];
                if (proxied.length && ![proxied isEqualToString:value]) {
                    [rewritten replaceCharactersInRange:valueRange withString:proxied];
                }
            }
            [output appendString:rewritten];
            [output appendString:@"\n"];
        } else {
            NSString *proxied = [self proxiedURL:line remote:remote referer:referer];
            [output appendString:proxied ?: line];
            [output appendString:@"\n"];
        }
    }
    return output;
}

- (void)rewriteCSSURLsInMutableString:(NSMutableString *)text remote:(NSString *)remote referer:(NSString *)referer {
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"url\\(\\s*(['\"]?)([^'\")]+)\\1\\s*\\)"
                                                                           options:NSRegularExpressionCaseInsensitive
                                                                             error:NULL];
    NSArray *matches = [regex matchesInString:text options:0 range:NSMakeRange(0, text.length)];
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if (match.numberOfRanges < 3) continue;
        NSRange valueRange = [match rangeAtIndex:2];
        if (valueRange.location == NSNotFound) continue;
        NSString *value = [text substringWithRange:valueRange];
        NSString *proxied = [self proxiedURL:value remote:remote referer:referer];
        if (proxied.length && ![proxied isEqualToString:value]) {
            [text replaceCharactersInRange:valueRange withString:proxied];
        }
    }
}

- (NSString *)rewriteCSS:(NSString *)css remote:(NSString *)remote referer:(NSString *)referer {
    NSMutableString *output = [css mutableCopy];
    [self rewriteCSSURLsInMutableString:output remote:remote referer:referer];
    return output;
}

- (NSString *)injectionScriptForRemote:(NSString *)remote referer:(NSString *)referer {
    NSString *proxyBase = [NSString stringWithFormat:@"http://127.0.0.1:%lu", (unsigned long)self.port];
    NSString *script =
    @"(function(){"
     "var P='__KL_PROXY__',BASE='__KL_BASE__',REF='__KL_REF__';"
     "var HOST='';try{var hm=BASE.match(/^https?:\\/\\/([^\\/:]+)/);if(hm)HOST=hm[1];}catch(e){}"
     "if(HOST){try{Object.defineProperty(document,'domain',{configurable:true,get:function(){return HOST;},set:function(v){}});}catch(e){}}"
     "function enc(s){try{return btoa(unescape(encodeURIComponent(String(s)))).replace(/\\+/g,'-').replace(/\\//g,'_').replace(/=+$/,'');}catch(e){return '';}}"
     "function skip(u){if(!u)return true;u=String(u);if(u.charAt(0)==='#')return true;"
     "var l=u.toLowerCase();"
     "if(l.indexOf('data:')===0||l.indexOf('blob:')===0||l.indexOf('javascript:')===0||l.indexOf('about:')===0||l.indexOf('mailto:')===0||l.indexOf('tel:')===0)return true;"
     "if(l.indexOf('http://127.0.0.1:')===0||l.indexOf('http://localhost:')===0)return true;return false;}"
     "function abs(u){u=String(u);if(u.indexOf('//')===0)u='https:'+u;"
     "if(u.indexOf('http://')===0||u.indexOf('https://')===0)return u;"
     "try{return new URL(u,BASE).href;}catch(e){}"
     "try{var a=document.createElement('a');a.href=u;var r=a.href;if(r&&r.indexOf('http')===0)return r;}catch(e){}"
     "try{if(u.charAt(0)==='/'){var m=BASE.match(/^https?:\\/\\/[^\\/]+/);if(m)return m[0]+u;}}catch(e){}"
     "var i=BASE.lastIndexOf('/');return i>8?BASE.substring(0,i+1)+u:u;}"
     "function px(u){if(skip(u))return u;u=abs(u);if(u.indexOf('http')!==0)return u;"
     "var out=P+'/p/'+enc(REF+'\\n'+u);var q=u.indexOf('?');"
     "if(q>=0){var s=u.substring(q+1);var h=s.indexOf('#');if(h>=0)s=s.substring(0,h);if(s)out+='?'+s;}return out;}"
     "window.__klpx=px;"
     "var _open=XMLHttpRequest.prototype.open;"
     "XMLHttpRequest.prototype.open=function(m,u){try{if(arguments.length>1)arguments[1]=px(u);}catch(e){}return _open.apply(this,arguments);};"
     "if(window.fetch){var _f=window.fetch;window.fetch=function(i,o){try{if(typeof i==='string')i=px(i);}catch(e){}return _f.call(this,i,o);};}"
     "var _set=Element.prototype.setAttribute;"
     "Element.prototype.setAttribute=function(n,v){try{var k=String(n).toLowerCase();"
     "if(k==='src'||k==='href'||k==='poster'||k==='data-src'||k==='data-original')v=px(v);}catch(e){}return _set.call(this,n,v);};"
     "function hook(proto,prop){try{var d=Object.getOwnPropertyDescriptor(proto,prop);if(!d||!d.set)return;"
     "Object.defineProperty(proto,prop,{configurable:true,enumerable:d.enumerable,get:d.get,set:function(v){try{v=px(v);}catch(e){}d.set.call(this,v);}});}catch(e){}}"
     "if(window.HTMLMediaElement)hook(HTMLMediaElement.prototype,'src');"
     "if(window.HTMLSourceElement)hook(HTMLSourceElement.prototype,'src');"
     "if(window.HTMLScriptElement)hook(HTMLScriptElement.prototype,'src');"
     "if(window.HTMLIFrameElement)hook(HTMLIFrameElement.prototype,'src');"
     "if(window.HTMLImageElement)hook(HTMLImageElement.prototype,'src');"
     "if(window.HTMLLinkElement)hook(HTMLLinkElement.prototype,'href');"
     "function scan(){try{var els=document.querySelectorAll('[src],[href],[poster],[data-src],[data-original]');"
     "for(var i=0;i<els.length;i++){var el=els[i];var at=['src','href','poster','data-src','data-original'];"
     "for(var j=0;j<at.length;j++){var a=at[j];var v=el.getAttribute(a);"
     "if(v&&!skip(v)){var p=px(v);if(p!==v)el.setAttribute(a,p);}}}}catch(e){}}"
     "document.addEventListener('DOMContentLoaded',scan);"
     "setTimeout(scan,0);setTimeout(scan,600);setTimeout(scan,1800);setTimeout(scan,4000);"
     "if(window.MutationObserver){try{new MutationObserver(function(){scan();}).observe(document.documentElement,{childList:true,subtree:true,attributes:true,attributeFilter:['src','href','poster','data-src','data-original']});}catch(e){}}"
     "var _wo=window.open;window.open=function(u){try{u=px(u);}catch(e){}return _wo.call(window,u);};"
     "})();";

    script = [script stringByReplacingOccurrencesOfString:@"__KL_PROXY__" withString:KLJSEscape(proxyBase)];
    script = [script stringByReplacingOccurrencesOfString:@"__KL_BASE__" withString:KLJSEscape(remote ?: @"")];
    script = [script stringByReplacingOccurrencesOfString:@"__KL_REF__" withString:KLJSEscape(referer ?: @"")];
    return script;
}

- (NSString *)rewriteHTML:(NSString *)html remote:(NSString *)remote referer:(NSString *)referer {
    NSMutableString *output = [html mutableCopy];

    // The rewritten document is always UTF-8; normalise legacy meta charsets.
    for (NSString *charset in @[@"gb2312", @"gbk", @"gb18030", @"big5", @"gb_2312-80"]) {
        NSString *pattern = [NSString stringWithFormat:@"charset=%@", charset];
        [output replaceOccurrencesOfString:pattern
                                withString:@"charset=utf-8"
                                   options:NSCaseInsensitiveSearch
                                     range:NSMakeRange(0, output.length)];
    }

    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"(src|href|action|poster|data-src|data-original)\\s*=\\s*(\"([^\"]*)\"|'([^']*)')"
                                                                           options:NSRegularExpressionCaseInsensitive
                                                                             error:NULL];
    NSArray *matches = [regex matchesInString:output options:0 range:NSMakeRange(0, output.length)];
    for (NSTextCheckingResult *match in [matches reverseObjectEnumerator]) {
        if (match.numberOfRanges < 5) continue;
        NSRange nameRange = [match rangeAtIndex:1];
        NSRange valueRange = [match rangeAtIndex:3];
        if (valueRange.location == NSNotFound) valueRange = [match rangeAtIndex:4];
        if (valueRange.location == NSNotFound) continue;
        NSString *value = [output substringWithRange:valueRange];
        // Subresources of a document carry the document itself as referer,
        // matching normal browser behaviour (important for parser iframes).
        NSString *proxied = [self proxiedURL:value remote:remote referer:remote];
        if (!proxied.length || [proxied isEqualToString:value]) continue;
        NSString *name = [output substringWithRange:nameRange];
        NSString *replacement = [NSString stringWithFormat:@"%@=\"%@\"", name, proxied];
        [output replaceCharactersInRange:match.range withString:replacement];
    }

    [self rewriteCSSURLsInMutableString:output remote:remote referer:referer];

    NSString *baseTag = [NSString stringWithFormat:@"<base href=\"%@\">", KLHTMLEscape(remote ?: @"")];
    NSString *injection = [NSString stringWithFormat:@"%@<script>%@</script>", baseTag, [self injectionScriptForRemote:remote referer:remote]];

    NSRange head = [output rangeOfString:@"<head" options:NSCaseInsensitiveSearch];
    if (head.location != NSNotFound) {
        NSRange close = [output rangeOfString:@">" options:0 range:NSMakeRange(head.location, output.length - head.location)];
        if (close.location != NSNotFound) {
            [output insertString:injection atIndex:NSMaxRange(close)];
        } else {
            [output insertString:injection atIndex:0];
        }
    } else {
        NSRange htmlTag = [output rangeOfString:@"<html" options:NSCaseInsensitiveSearch];
        if (htmlTag.location != NSNotFound) {
            NSRange close = [output rangeOfString:@">" options:0 range:NSMakeRange(htmlTag.location, output.length - htmlTag.location)];
            if (close.location != NSNotFound) {
                [output insertString:injection atIndex:NSMaxRange(close)];
                return output;
            }
        }
        [output insertString:injection atIndex:0];
    }
    return output;
}

#pragma mark - Task plumbing

- (void)registerConnection:(KLProxyConnection *)connection forTask:(NSURLSessionDataTask *)task {
    if (!task) return;
    NSNumber *key = @(task.taskIdentifier);
    dispatch_sync(self.stateQueue, ^{
        self.connectionsByTask[key] = connection;
    });
}

- (KLProxyConnection *)connectionForTask:(NSURLSessionTask *)task {
    if (!task) return nil;
    NSNumber *key = @(task.taskIdentifier);
    __block KLProxyConnection *connection = nil;
    dispatch_sync(self.stateQueue, ^{
        connection = self.connectionsByTask[key];
    });
    return connection;
}

- (void)unregisterTask:(NSURLSessionDataTask *)task {
    if (!task) return;
    NSNumber *key = @(task.taskIdentifier);
    dispatch_sync(self.stateQueue, ^{
        [self.connectionsByTask removeObjectForKey:key];
    });
}

- (void)startTaskForConnection:(KLProxyConnection *)connection range:(NSString *)range {
    NSURL *url = [NSURL URLWithString:connection.remoteURL];
    if (!url) {
        [connection failWithError:[NSError errorWithDomain:@"KLStreamProxy" code:-1
                                                  userInfo:@{NSLocalizedDescriptionKey: @"无效的远程地址"}]];
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
                                                          cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                      timeoutInterval:30];
    request.HTTPMethod = connection.method.length ? connection.method : (connection.headOnly ? @"HEAD" : @"GET");
    if (connection.body.length) request.HTTPBody = connection.body;
    if (connection.contentType.length) [request setValue:connection.contentType forHTTPHeaderField:@"Content-Type"];
    NSString *ua = self.userAgent.length ? self.userAgent : [KLHttp shared].userAgent;
    [request setValue:ua forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [request setValue:@"zh-CN,zh;q=0.9,en;q=0.8" forHTTPHeaderField:@"Accept-Language"];

    NSString *referer = connection.referer.length ? connection.referer : self.defaultReferer;
    if (referer.length) [request setValue:referer forHTTPHeaderField:@"Referer"];
    if (range.length) [request setValue:range forHTTPHeaderField:@"Range"];

    // Rewrite Origin to the real remote origin (the page's own origin is the
    // loopback proxy, which API servers would reject).
    BOOL hasOrigin = NO;
    for (NSString *key in connection.requestHeaders) {
        if ([key.lowercaseString isEqualToString:@"origin"]) { hasOrigin = YES; break; }
    }
    NSURL *remoteComponents = [NSURL URLWithString:connection.remoteURL];
    if (hasOrigin && remoteComponents.scheme && remoteComponents.host) {
        NSString *origin = [NSString stringWithFormat:@"%@://%@", remoteComponents.scheme, remoteComponents.host];
        if (remoteComponents.port) origin = [origin stringByAppendingFormat:@":%@", remoteComponents.port];
        [request setValue:origin forHTTPHeaderField:@"Origin"];
    }

    // Forward custom headers used by API-style players (for example the
    // AGE parser's Video-Parse-Sign / Video-Parse-Time / ... headers).
    for (NSString *key in connection.requestHeaders) {
        if (!KLShouldForwardHeader(key)) continue;
        NSString *value = connection.requestHeaders[key];
        if ([value isKindOfClass:[NSString class]] && value.length) {
            [request setValue:value forHTTPHeaderField:key];
        }
    }

    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request];
    connection.task = task;
    [self registerConnection:connection forTask:task];
    [task resume];
}

#pragma mark - NSURLSession delegate

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
        challenge.protectionSpace.serverTrust) {
        completionHandler(NSURLSessionAuthChallengeUseCredential,
                          [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust]);
        return;
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    [self URLSession:session didReceiveChallenge:challenge completionHandler:completionHandler];
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    KLProxyConnection *connection = [self connectionForTask:dataTask];
    if (!connection) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (![response isKindOfClass:[NSHTTPURLResponse class]]) {
        completionHandler(NSURLSessionResponseCancel);
        [connection failWithError:[NSError errorWithDomain:@"KLStreamProxy" code:-2
                                                  userInfo:@{NSLocalizedDescriptionKey: @"远程响应无效"}]];
        return;
    }

    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    connection.response = http;
    connection.finalURL = http.URL.absoluteString.length ? http.URL.absoluteString : connection.remoteURL;
    connection.kind = [connection bodyKindForResponse:http];

    if (connection.headOnly || connection.kind == KLProxyBodyKindBinary) {
        connection.streaming = YES;
        [connection beginStreamingWithResponse:http];
    } else {
        connection.streaming = NO;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    KLProxyConnection *connection = [self connectionForTask:dataTask];
    if (!connection || connection.closed || data.length == 0) return;
    if (connection.streaming) [connection writeData:data];
    else [connection.buffer appendData:data];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    KLProxyConnection *connection = [self connectionForTask:task];
    if (!connection) return;
    [self unregisterTask:(NSURLSessionDataTask *)task];
    if (error && error.code != NSURLErrorCancelled) {
        [connection failWithError:error];
    } else {
        [connection finish];
    }
}

@end

#pragma mark - Connection implementation

@implementation KLProxyConnection

- (instancetype)initWithSocket:(int)fd proxy:(KLStreamProxy *)proxy {
    self = [super init];
    if (self) {
        _fd = fd;
        _proxy = proxy;
        _input = [NSMutableData data];
        _buffer = [NSMutableData data];
        _kind = KLProxyBodyKindBinary;
    }
    return self;
}

- (void)start {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self readRequest];
    });
}

- (void)readRequest {
    uint8_t chunk[4096];
    NSData *separator = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];

    while (!self.closed) {
        ssize_t received = recv(self.fd, chunk, sizeof(chunk), 0);
        if (received <= 0) {
            [self close];
            return;
        }
        [self.input appendBytes:chunk length:(NSUInteger)received];

        NSRange range = [self.input rangeOfData:separator options:0 range:NSMakeRange(0, self.input.length)];
        if (range.location != NSNotFound) {
            NSData *headerData = [self.input subdataWithRange:NSMakeRange(0, range.location)];
            NSString *headerText = [[NSString alloc] initWithData:headerData encoding:NSUTF8StringEncoding];
            if (!headerText) headerText = [[NSString alloc] initWithData:headerData encoding:NSISOLatin1StringEncoding];

            NSUInteger headerEnd = NSMaxRange(range);
            NSData *remaining = [self.input subdataWithRange:NSMakeRange(headerEnd, self.input.length - headerEnd)];
            NSInteger contentLength = [self contentLengthFromHeaderText:headerText];
            if (contentLength > 0 && contentLength <= 8 * 1024 * 1024) {
                NSMutableData *body = [remaining mutableCopy];
                while ((NSInteger)body.length < contentLength) {
                    ssize_t more = recv(self.fd, chunk, sizeof(chunk), 0);
                    if (more <= 0) {
                        [self close];
                        return;
                    }
                    [body appendBytes:chunk length:(NSUInteger)more];
                }
                if ((NSInteger)body.length > contentLength) {
                    body = [[body subdataWithRange:NSMakeRange(0, (NSUInteger)contentLength)] mutableCopy];
                }
                [self handleRequest:headerText body:body];
            } else {
                [self handleRequest:headerText body:nil];
            }
            return;
        }
        if (self.input.length > 65536) {
            [self close];
            return;
        }
    }
}

- (NSInteger)contentLengthFromHeaderText:(NSString *)headerText {
    NSArray *lines = [headerText componentsSeparatedByString:@"\r\n"];
    for (NSString *line in lines) {
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *key = [[line substringToIndex:colon.location] lowercaseString];
        if (![key isEqualToString:@"content-length"]) continue;
        NSString *value = [[line substringFromIndex:colon.location + 1]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        return [value integerValue];
    }
    return 0;
}

- (void)handleRequest:(NSString *)headerText body:(NSData *)body {
    NSArray *lines = [headerText componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) {
        [self close];
        return;
    }
    NSArray *requestParts = [lines[0] componentsSeparatedByString:@" "];
    if (requestParts.count < 2) {
        [self close];
        return;
    }

    NSString *method = requestParts[0];
    NSString *target = requestParts[1];
    self.method = method.uppercaseString;
    self.body = body;
    self.headOnly = [method isEqualToString:@"HEAD"];

    NSString *range = nil;
    NSMutableDictionary *requestHeaders = [NSMutableDictionary dictionary];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *key = [line substringToIndex:colon.location];
        NSString *value = [[line substringFromIndex:colon.location + 1]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *lower = key.lowercaseString;
        if ([lower isEqualToString:@"range"]) range = value;
        if ([lower isEqualToString:@"content-type"]) self.contentType = value;
        requestHeaders[key] = value;
    }
    self.requestHeaders = requestHeaders;

    NSString *path = target;
    NSRange query = [target rangeOfString:@"?"];
    if (query.location != NSNotFound) path = [target substringToIndex:query.location];

    if ([path isEqualToString:@"/health"]) {
        [self writeSimpleStatus:200 body:@"klproxy-ok"];
        return;
    }
    if (![path hasPrefix:@"/p/"]) {
        [self writeSimpleStatus:404 body:@"not found"];
        return;
    }

    NSString *rest = [path substringFromIndex:3];
    NSRange hintSeparator = [rest rangeOfString:@"/"];
    NSString *encoded = hintSeparator.location != NSNotFound ? [rest substringToIndex:hintSeparator.location] : rest;
    NSString *payload = KLBase64URLDecode(encoded);
    if (!payload.length) {
        [self writeSimpleStatus:400 body:@"bad proxy url"];
        return;
    }

    NSString *referer = @"";
    NSString *remote = payload;
    NSRange newline = [payload rangeOfString:@"\n"];
    if (newline.location != NSNotFound) {
        referer = [payload substringToIndex:newline.location];
        remote = [payload substringFromIndex:newline.location + 1];
    }
    if (![remote hasPrefix:@"http://"] && ![remote hasPrefix:@"https://"]) {
        [self writeSimpleStatus:400 body:@"bad remote url"];
        return;
    }

    self.remoteURL = remote;
    self.referer = referer;
    [self.proxy startTaskForConnection:self range:range];
}

#pragma mark - Response helpers

- (NSString *)effectiveURL {
    return self.finalURL.length ? self.finalURL : (self.remoteURL ?: @"");
}

- (KLProxyBodyKind)bodyKindForResponse:(NSHTTPURLResponse *)response {
    if (response.statusCode < 200 || response.statusCode >= 300) return KLProxyBodyKindBinary;
    NSString *contentType = [KLHeaderValue(response, @"Content-Type") lowercaseString] ?: @"";
    NSString *url = [self effectiveURL].lowercaseString ?: @"";
    if ([url containsString:@".m3u8"] || [contentType containsString:@"mpegurl"] || [contentType containsString:@"m3u8"]) {
        return KLProxyBodyKindPlaylist;
    }
    if ([contentType containsString:@"text/html"] || [contentType containsString:@"application/xhtml"]) {
        return KLProxyBodyKindHTML;
    }
    if ([contentType containsString:@"text/css"] || [url containsString:@".css"]) {
        return KLProxyBodyKindCSS;
    }
    return KLProxyBodyKindBinary;
}

- (NSString *)inferredContentType {
    NSString *url = [self effectiveURL].lowercaseString ?: @"";
    if (self.kind == KLProxyBodyKindPlaylist) return @"application/vnd.apple.mpegurl";
    if ([url containsString:@".mp4"]) return @"video/mp4";
    if ([url containsString:@".m4v"]) return @"video/mp4";
    if ([url containsString:@".ts"]) return @"video/mp2t";
    if ([url containsString:@".aac"]) return @"audio/aac";
    if ([url containsString:@".mp3"]) return @"audio/mpeg";
    if ([url containsString:@".jpg"] || [url containsString:@".jpeg"]) return @"image/jpeg";
    if ([url containsString:@".png"]) return @"image/png";
    if ([url containsString:@".webp"]) return @"image/webp";
    if ([url containsString:@".gif"]) return @"image/gif";
    if ([url containsString:@".css"]) return @"text/css; charset=utf-8";
    if ([url containsString:@".js"]) return @"application/javascript; charset=utf-8";
    return nil;
}

- (long long)remoteContentLengthForResponse:(NSHTTPURLResponse *)response {
    NSString *encoding = KLHeaderValue(response, @"Content-Encoding");
    if (encoding.length && [encoding caseInsensitiveCompare:@"identity"] != NSOrderedSame) return -1;
    NSString *length = KLHeaderValue(response, @"Content-Length");
    if (length.length == 0) return -1;
    return [length longLongValue];
}

- (NSStringEncoding)declaredEncodingForResponse:(NSHTTPURLResponse *)response {
    NSString *contentType = KLHeaderValue(response, @"Content-Type");
    if (contentType.length == 0) return 0;
    NSRange marker = [contentType rangeOfString:@"charset=" options:NSCaseInsensitiveSearch];
    if (marker.location == NSNotFound) return 0;
    NSString *charset = [contentType substringFromIndex:NSMaxRange(marker)];
    NSRange semicolon = [charset rangeOfString:@";"];
    if (semicolon.location != NSNotFound) charset = [charset substringToIndex:semicolon.location];
    charset = [charset stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    charset = [charset stringByReplacingOccurrencesOfString:@"\"" withString:@""];
    charset = [charset stringByReplacingOccurrencesOfString:@"'" withString:@""];
    charset = charset.lowercaseString;

    if ([charset isEqualToString:@"gbk"] || [charset isEqualToString:@"gb2312"] ||
        [charset isEqualToString:@"gb18030"] || [charset isEqualToString:@"x-gbk"]) {
        return CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
    }
    if ([charset isEqualToString:@"big5"] || [charset isEqualToString:@"x-big5"]) {
        return CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingBig5);
    }
    if ([charset isEqualToString:@"iso-8859-1"] || [charset isEqualToString:@"latin1"]) {
        return NSISOLatin1StringEncoding;
    }
    if ([charset isEqualToString:@"utf-8"] || [charset isEqualToString:@"utf8"]) {
        return NSUTF8StringEncoding;
    }
    return 0;
}

- (void)writeResponseHead:(NSHTTPURLResponse *)response length:(long long)length {
    NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.1 %ld %@\r\n",
                             (long)response.statusCode, KLHTTPReason(response.statusCode)];

    NSString *contentType = KLHeaderValue(response, @"Content-Type");
    if (contentType.length == 0) contentType = [self inferredContentType];
    // Rewritten HTML/CSS is always re-encoded as UTF-8, so make sure the
    // browser does not decode it with the remote page's legacy charset.
    if (self.kind == KLProxyBodyKindHTML) contentType = @"text/html; charset=utf-8";
    else if (self.kind == KLProxyBodyKindCSS) contentType = @"text/css; charset=utf-8";
    else if (self.kind == KLProxyBodyKindPlaylist) contentType = @"application/vnd.apple.mpegurl";
    if (contentType.length) [head appendFormat:@"Content-Type: %@\r\n", contentType];

    NSString *contentRange = KLHeaderValue(response, @"Content-Range");
    if (contentRange.length) [head appendFormat:@"Content-Range: %@\r\n", contentRange];

    NSString *acceptRanges = KLHeaderValue(response, @"Accept-Ranges");
    if (acceptRanges.length == 0) acceptRanges = @"bytes";
    if (acceptRanges.length) [head appendFormat:@"Accept-Ranges: %@\r\n", acceptRanges];

    NSString *cacheControl = KLHeaderValue(response, @"Cache-Control");
    if (cacheControl.length) [head appendFormat:@"Cache-Control: %@\r\n", cacheControl];

    if (length >= 0) [head appendFormat:@"Content-Length: %lld\r\n", length];
    [head appendString:@"Connection: close\r\n\r\n"];
    [self writeString:head];
}

- (void)beginStreamingWithResponse:(NSHTTPURLResponse *)response {
    [self writeResponseHead:response length:[self remoteContentLengthForResponse:response]];
}

- (void)writeSimpleStatus:(NSInteger)status body:(NSString *)body {
    NSData *data = [(body ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    NSString *head = [NSString stringWithFormat:@"HTTP/1.1 %ld %@\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                      (long)status, KLHTTPReason(status), (unsigned long)data.length];
    [self writeString:head];
    [self writeData:data];
    [self close];
}

- (void)writeData:(NSData *)data {
    if (self.closed || data.length == 0) return;
    const uint8_t *bytes = data.bytes;
    NSUInteger total = data.length;
    NSUInteger offset = 0;
    while (offset < total) {
        ssize_t sent = send(self.fd, bytes + offset, total - offset, 0);
        if (sent <= 0) {
            [self close];
            return;
        }
        offset += (NSUInteger)sent;
    }
}

- (void)writeString:(NSString *)string {
    if (!string.length) return;
    [self writeData:[string dataUsingEncoding:NSUTF8StringEncoding]];
}

- (void)finish {
    if (self.closed) return;
    if (self.streaming) {
        [self close];
        return;
    }

    NSStringEncoding encoding = [self declaredEncodingForResponse:self.response];
    NSString *text = nil;
    if (encoding != 0) text = [[NSString alloc] initWithData:self.buffer encoding:encoding];
    if (!text) text = [[NSString alloc] initWithData:self.buffer encoding:NSUTF8StringEncoding];
    if (!text) {
        text = [[NSString alloc] initWithData:self.buffer
                                     encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
    }

    NSData *output = self.buffer;
    if (text.length) {
        // Some APIs return JSON with a text/html content type. Do not inject
        // our HTML hooks into anything that is not really a document.
        if (self.kind == KLProxyBodyKindHTML) {
            NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSRange firstTag = [trimmed rangeOfString:@"<"];
            if (firstTag.location == NSNotFound || firstTag.location > 200) {
                self.kind = KLProxyBodyKindBinary;
            }
        }

        NSString *rewritten = nil;
        NSString *baseURL = [self effectiveURL];
        if (self.kind == KLProxyBodyKindPlaylist) {
            rewritten = [self.proxy rewritePlaylist:text remote:baseURL referer:self.referer];
        } else if (self.kind == KLProxyBodyKindHTML) {
            rewritten = [self.proxy rewriteHTML:text remote:baseURL referer:self.referer];
        } else if (self.kind == KLProxyBodyKindCSS) {
            rewritten = [self.proxy rewriteCSS:text remote:baseURL referer:self.referer];
        }
        if (rewritten) output = [rewritten dataUsingEncoding:NSUTF8StringEncoding];
    }

    if (self.headOnly) {
        [self writeResponseHead:self.response length:(long long)output.length];
        [self close];
        return;
    }

    [self writeResponseHead:self.response length:(long long)output.length];
    [self writeData:output];
    [self close];
}

- (void)failWithError:(NSError *)error {
    if (self.closed) return;
    if (self.streaming) {
        [self close];
        return;
    }
    NSString *message = error.localizedDescription ?: @"代理请求失败";
    NSData *body = [message dataUsingEncoding:NSUTF8StringEncoding];
    NSString *head = [NSString stringWithFormat:@"HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
                      (unsigned long)body.length];
    [self writeString:head];
    [self writeData:body];
    [self close];
}

- (void)close {
    if (self.closed) return;
    self.closed = YES;
    if (self.fd >= 0) {
        close(self.fd);
        self.fd = -1;
    }
    NSURLSessionDataTask *task = self.task;
    self.task = nil;
    if (task && task.state != NSURLSessionTaskStateCompleted) [task cancel];
}

- (void)dealloc {
    if (self.fd >= 0) {
        close(self.fd);
        self.fd = -1;
    }
}

@end
