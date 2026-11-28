#import "KLBangumiAPI.h"
#import "KLHttp.h"
#import "KLStore.h"

static NSString *KLApiBase(void) {
    NSString *mode = [[KLStore shared] stringForKey:@"bangumiMode" defaultValue:@"official"];
    if ([mode isEqualToString:@"mirror"]) return @"https://api.kazumi.fyi";
    if ([mode isEqualToString:@"custom"]) {
        NSString *custom = [[KLStore shared] stringForKey:@"bangumiCustomBase" defaultValue:@""];
        if (custom.length) {
            NSString *trimmed = [custom stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            while ([trimmed hasSuffix:@"/"]) trimmed = [trimmed substringToIndex:trimmed.length - 1];
            if (trimmed.length) return trimmed;
        }
    }
    return @"https://api.bgm.tv";
}

static NSString *KLNextBase(void) {
    NSString *mode = [[KLStore shared] stringForKey:@"bangumiMode" defaultValue:@"official"];
    if ([mode isEqualToString:@"mirror"]) return @"https://api.kazumi.fyi";
    if ([mode isEqualToString:@"custom"]) return KLApiBase();
    return @"https://next.bgm.tv";
}

static NSString *KLMode(void) {
    return [[KLStore shared] stringForKey:@"bangumiMode" defaultValue:@"official"];
}

static NSString *KLRaceError(NSString *what) {
    return [NSString stringWithFormat:@"%@失败：所有 Bangumi 线路均无响应。请检查网络/DNS，或在“我的 → Bangumi 线路”切换镜像/自定义线路。", what ?: @"请求"];
}

typedef void (^KLHttpDone)(id json, NSData *data, NSHTTPURLResponse *response, NSError *error);
typedef void (^KLHttpStarter)(KLHttpDone done);

@interface KLBangumiAPI ()
@property (nonatomic, strong) NSMutableDictionary *cache;
@end

@implementation KLBangumiAPI

+ (instancetype)shared {
    static KLBangumiAPI *api = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ api = [[KLBangumiAPI alloc] init]; });
    return api;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _token = [[KLStore shared] stringForKey:@"bangumiToken" defaultValue:@""];
        _username = [[KLStore shared] stringForKey:@"bangumiUsername" defaultValue:@""];
        _cache = [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSDictionary *)headersWithAuth:(BOOL)auth {
    NSMutableDictionary *h = [NSMutableDictionary dictionary];
    h[@"Accept"] = @"application/json";
    if (auth && self.token.length) h[@"Authorization"] = [@"Bearer " stringByAppendingString:self.token];
    return h;
}

#pragma mark - Candidates

- (NSArray *)apiBaseCandidates {
    NSMutableArray *bases = [NSMutableArray array];
    NSString *current = KLApiBase();
    if (current.length) [bases addObject:current];
    for (NSString *candidate in @[@"https://api.bgm.tv", @"https://next.bgm.tv", @"https://api.kazumi.fyi"]) {
        if (![bases containsObject:candidate]) [bases addObject:candidate];
    }
    return bases;
}

- (NSArray *)nextBaseCandidates {
    NSMutableArray *bases = [NSMutableArray array];
    NSString *current = KLNextBase();
    if (current.length) [bases addObject:current];
    for (NSString *candidate in @[@"https://next.bgm.tv", @"https://api.bgm.tv"]) {
        if (![bases containsObject:candidate]) [bases addObject:candidate];
    }
    return bases;
}

#pragma mark - Race

- (void)race:(NSArray *)starters
      accept:(BOOL (^)(id json, NSHTTPURLResponse *response))accept
  completion:(void (^)(id json, NSError *error))completion {
    if (starters.count == 0) {
        if (completion) completion(nil, [NSError errorWithDomain:@"KLBangumi" code:-10 userInfo:@{NSLocalizedDescriptionKey: KLRaceError(@"请求")}]);
        return;
    }
    __block NSInteger pending = (NSInteger)starters.count;
    __block BOOL finished = NO;
    __block NSError *lastError = nil;
    for (KLHttpStarter starter in starters) {
        starter(^(id json, NSData *data, NSHTTPURLResponse *response, NSError *error) {
            if (finished) return;
            if (accept && accept(json, response)) {
                finished = YES;
                if (completion) completion(json, nil);
                return;
            }
            if (error) lastError = error;
            else if (response && response.statusCode >= 400) {
                lastError = [NSError errorWithDomain:@"KLBangumi" code:response.statusCode userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld", (long)response.statusCode]}];
            }
            pending--;
            if (pending <= 0) {
                finished = YES;
                if (!lastError) lastError = [NSError errorWithDomain:@"KLBangumi" code:-11 userInfo:@{NSLocalizedDescriptionKey: KLRaceError(@"请求")}];
                if (completion) completion(nil, lastError);
            }
        });
    }
}

#pragma mark - Calendar

- (NSArray *)parseCalendar:(id)json {
    NSMutableArray *days = [NSMutableArray array];
    for (NSInteger i = 0; i < 7; i++) [days addObject:[NSMutableArray array]];

    if ([json isKindOfClass:[NSDictionary class]]) {
        for (NSInteger i = 1; i <= 7; i++) {
            NSArray *list = json[[NSString stringWithFormat:@"%ld", (long)i]];
            if (![list isKindOfClass:[NSArray class]]) continue;
            for (NSDictionary *wrapper in list) {
                if (![wrapper isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *subject = [wrapper[@"subject"] isKindOfClass:[NSDictionary class]] ? wrapper[@"subject"] : wrapper;
                KLBangumiItem *item = [KLBangumiItem fromDictionary:subject];
                if (item && item.bid > 0) {
                    item.airWeekday = i;
                    [days[i - 1] addObject:item];
                }
            }
        }
        return days;
    }

    if ([json isKindOfClass:[NSArray class]]) {
        for (NSDictionary *day in json) {
            if (![day isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *weekday = [day[@"weekday"] isKindOfClass:[NSDictionary class]] ? day[@"weekday"] : nil;
            NSInteger index = weekday ? [weekday[@"id"] integerValue] : 0;
            if (index < 1 || index > 7) index = (NSInteger)days.count;
            NSArray *items = [day[@"items"] isKindOfClass:[NSArray class]] ? day[@"items"] : @[];
            for (NSDictionary *subject in items) {
                if (![subject isKindOfClass:[NSDictionary class]]) continue;
                KLBangumiItem *item = [KLBangumiItem fromDictionary:subject];
                if (item && item.bid > 0) {
                    item.airWeekday = index;
                    [days[index - 1] addObject:item];
                }
            }
        }
    }
    return days;
}

- (void)calendar:(void (^)(NSArray *, NSError *))completion {
    NSMutableArray *starters = [NSMutableArray array];
    NSDictionary *headers = [self headersWithAuth:NO];
    NSString *mode = KLMode();
    if ([mode isEqualToString:@"mirror"] || [mode isEqualToString:@"custom"]) {
        NSString *base = [mode isEqualToString:@"mirror"] ? @"https://api.kazumi.fyi" : KLApiBase();
        NSString *path = [mode isEqualToString:@"mirror"] ? @"/kazumi/v1/calendar/season" : @"/p1/calendar";
        NSString *url = [base stringByAppendingString:path];
        [starters addObject:^void(KLHttpDone done) {
            [KLHttp GET:url headers:headers completion:done];
        }];
    }
    NSString *nextURL = @"https://next.bgm.tv/p1/calendar";
    [starters addObject:^void(KLHttpDone done) {
        [KLHttp GET:nextURL headers:headers completion:done];
    }];
    NSString *legacyURL = @"https://api.bgm.tv/calendar";
    [starters addObject:^void(KLHttpDone done) {
        [KLHttp GET:legacyURL headers:headers completion:done];
    }];

    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        if ([json isKindOfClass:[NSArray class]]) return [(NSArray *)json count] > 0;
        if (![json isKindOfClass:[NSDictionary class]]) return NO;
        for (NSInteger i = 1; i <= 7; i++) {
            if ([json[[NSString stringWithFormat:@"%ld", (long)i]] isKindOfClass:[NSArray class]]) return YES;
        }
        return NO;
    } completion:^(id json, NSError *error) {
        if (!json) {
            if (completion) completion(nil, error ?: [NSError errorWithDomain:@"KLBangumi" code:-12 userInfo:@{NSLocalizedDescriptionKey: KLRaceError(@"时间表加载")}]);
            return;
        }
        if (completion) completion([self parseCalendar:json], nil);
    }];
}

#pragma mark - Items

- (NSArray *)parseTrendingItems:(id)json {
    NSMutableArray *items = [NSMutableArray array];
    NSArray *list = nil;
    if ([json isKindOfClass:[NSDictionary class]] && [json[@"data"] isKindOfClass:[NSArray class]]) {
        list = json[@"data"];
    } else if ([json isKindOfClass:[NSArray class]]) {
        list = json;
    }
    for (NSDictionary *wrapper in list) {
        if (![wrapper isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *subject = [wrapper[@"subject"] isKindOfClass:[NSDictionary class]] ? wrapper[@"subject"] : wrapper;
        KLBangumiItem *item = [KLBangumiItem fromDictionary:subject];
        if (item && item.bid > 0) [items addObject:item];
    }
    return items;
}

- (void)trendingWithLimit:(NSInteger)limit offset:(NSInteger)offset completion:(void (^)(NSArray *, NSError *))completion {
    NSDictionary *headers = [self headersWithAuth:NO];
    NSDictionary *body = @{
        @"keyword": @"",
        @"sort": @"heat",
        @"filter": @{@"type": @[@2], @"nsfw": @NO}
    };
    NSMutableArray *starters = [NSMutableArray array];

    [starters addObject:^void(KLHttpDone done) {
        NSString *url = [NSString stringWithFormat:@"https://api.bgm.tv/v0/search/subjects?limit=%ld&offset=%ld", (long)limit, (long)offset];
        [KLHttp POSTJSON:url headers:headers body:body completion:done];
    }];
    [starters addObject:^void(KLHttpDone done) {
        NSString *url = [NSString stringWithFormat:@"https://next.bgm.tv/p1/trending/subjects?type=2&limit=%ld&offset=%ld", (long)limit, (long)offset];
        [KLHttp GET:url headers:headers completion:done];
    }];
    for (NSString *base in [self nextBaseCandidates]) {
        if ([base isEqualToString:@"https://next.bgm.tv"]) continue;
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/p1/trending/subjects?type=2&limit=%ld&offset=%ld", base, (long)limit, (long)offset];
            [KLHttp GET:url headers:headers completion:done];
        }];
    }
    // The legacy /calendar endpoint is not deployed on every Bangumi
    // instance. /v0/subjects (browse) is part of the stable v0 API and can
    // still return a usable list when the calendar/trending endpoints fail.
    for (NSString *base in [self apiBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/v0/subjects?type=2&sort=rank&limit=%ld&offset=%ld", base, (long)limit, (long)offset];
            [KLHttp GET:url headers:headers completion:done];
        }];
    }
    [starters addObject:^void(KLHttpDone done) {
        NSString *url = [NSString stringWithFormat:@"https://api.bgm.tv/v0/subjects?type=2&sort=date&limit=%ld&offset=%ld", (long)limit, (long)offset];
        [KLHttp GET:url headers:headers completion:done];
    }];

    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        return [self parseTrendingItems:json].count > 0;
    } completion:^(id json, NSError *error) {
        NSArray *items = [self parseTrendingItems:json];
        if (items.count == 0) {
            if (completion) completion(@[], error ?: [NSError errorWithDomain:@"KLBangumi" code:-13 userInfo:@{NSLocalizedDescriptionKey: KLRaceError(@"热门加载")}]);
            return;
        }
        if (completion) completion(items, nil);
    }];
}

#pragma mark - Search

- (NSArray *)parseSearchItems:(id)json {
    NSMutableArray *items = [NSMutableArray array];
    NSArray *list = nil;
    if ([json isKindOfClass:[NSDictionary class]] && [json[@"data"] isKindOfClass:[NSArray class]]) list = json[@"data"];
    else if ([json isKindOfClass:[NSDictionary class]] && [json[@"list"] isKindOfClass:[NSArray class]]) list = json[@"list"];
    else if ([json isKindOfClass:[NSArray class]]) list = json;
    for (NSDictionary *dict in list) {
        if (![dict isKindOfClass:[NSDictionary class]]) continue;
        KLBangumiItem *item = [KLBangumiItem fromDictionary:dict];
        if (item && item.bid > 0 && item.displayName.length) [items addObject:item];
    }
    return items;
}

- (void)search:(NSString *)keyword limit:(NSInteger)limit offset:(NSInteger)offset completion:(void (^)(NSArray *, NSInteger, NSError *))completion {
    NSDictionary *headers = [self headersWithAuth:NO];
    NSDictionary *body = @{
        @"keyword": keyword ?: @"",
        @"sort": @"heat",
        @"filter": @{@"type": @[@2], @"nsfw": @NO}
    };
    NSMutableArray *starters = [NSMutableArray array];
    for (NSString *base in [self apiBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/v0/search/subjects?limit=%ld&offset=%ld", base, (long)limit, (long)offset];
            [KLHttp POSTJSON:url headers:headers body:body completion:done];
        }];
    }
    NSString *encoded = [KLHttp encode:keyword ?: @""];
    [starters addObject:^void(KLHttpDone done) {
        NSString *url = [NSString stringWithFormat:@"https://next.bgm.tv/p1/search/subjects?keyword=%@&limit=%ld&offset=%ld", encoded, (long)limit, (long)offset];
        [KLHttp GET:url headers:headers completion:done];
    }];

    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        if (response && response.statusCode >= 200 && response.statusCode < 300) {
            if ([json isKindOfClass:[NSDictionary class]]) return YES;
            if ([json isKindOfClass:[NSArray class]]) return YES;
        }
        return [self parseSearchItems:json].count > 0;
    } completion:^(id json, NSError *error) {
        if (!json) {
            NSError *finalError = error;
            if ([finalError.domain isEqualToString:NSURLErrorDomain] && finalError.code == NSURLErrorTimedOut) {
                finalError = [NSError errorWithDomain:@"KLBangumi" code:NSURLErrorTimedOut userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"搜索超时。%@", @"请检查网络/DNS，或在“我的 → Bangumi 线路”切换镜像/自定义线路。"]}];
            }
            if (completion) completion(@[], 0, finalError ?: [NSError errorWithDomain:@"KLBangumi" code:-14 userInfo:@{NSLocalizedDescriptionKey: KLRaceError(@"搜索")}]);
            return;
        }
        NSArray *items = [self parseSearchItems:json];
        if (completion) completion(items, (NSInteger)items.count, nil);
    }];
}

#pragma mark - Subject

- (void)subject:(NSInteger)bid completion:(void (^)(KLBangumiItem *, NSError *))completion {
    NSDictionary *headers = [self headersWithAuth:NO];
    NSMutableArray *starters = [NSMutableArray array];
    for (NSString *base in [self nextBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/p1/subjects/%ld", base, (long)bid];
            [KLHttp GET:url headers:headers completion:done];
        }];
    }
    for (NSString *base in [self apiBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/v0/subjects/%ld", base, (long)bid];
            [KLHttp GET:url headers:headers completion:done];
        }];
    }
    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        return [json isKindOfClass:[NSDictionary class]] && [KLBangumiItem fromDictionary:json].bid > 0;
    } completion:^(id json, NSError *error) {
        KLBangumiItem *item = [KLBangumiItem fromDictionary:json];
        if (completion) completion(item, item ? nil : error);
    }];
}

#pragma mark - Episodes

- (void)episodes:(NSInteger)bid completion:(void (^)(NSArray *, NSError *))completion {
    NSDictionary *headers = [self headersWithAuth:NO];
    NSArray *bases = @[@"https://api.bgm.tv", @"https://next.bgm.tv"];
    NSMutableArray *all = [NSMutableArray array];
    __block NSInteger offset = 0;
    __block NSInteger total = -1;
    __block NSInteger baseIndex = 0;
    __block void (^fetch)(void);
    fetch = ^void(void) {
        NSString *base = bases[MIN(baseIndex, (NSInteger)bases.count - 1)];
        NSString *url = [NSString stringWithFormat:@"%@/v0/episodes?subject_id=%ld&offset=%ld&limit=100", base, (long)bid, (long)offset];
        [KLHttp GET:url headers:headers completion:^(id json, NSData *data, NSHTTPURLResponse *response, NSError *error) {
            if (![json isKindOfClass:[NSDictionary class]] || ![json[@"data"] isKindOfClass:[NSArray class]]) {
                if (baseIndex + 1 < (NSInteger)bases.count) {
                    baseIndex++;
                    fetch();
                    return;
                }
                if (completion) completion(all.count ? all : nil, error ?: [NSError errorWithDomain:@"KLBangumi" code:-15 userInfo:@{NSLocalizedDescriptionKey: KLRaceError(@"剧集加载")}]);
                return;
            }
            NSArray *list = json[@"data"];
            total = [json[@"total"] integerValue];
            for (NSDictionary *d in list) {
                KLEpisode *e = [KLEpisode fromDictionary:d];
                if (e) [all addObject:e];
            }
            offset += list.count;
            if (list.count > 0 && (total <= 0 || offset < total)) fetch();
            else if (completion) completion(all, nil);
        }];
    };
    fetch();
}

#pragma mark - Comments

- (void)comments:(NSInteger)bid limit:(NSInteger)limit offset:(NSInteger)offset completion:(void (^)(NSArray *, NSError *))completion {
    NSDictionary *headers = [self headersWithAuth:NO];
    NSMutableArray *starters = [NSMutableArray array];
    for (NSString *base in [self nextBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/p1/subjects/%ld/comments?limit=%ld&offset=%ld", base, (long)bid, (long)limit, (long)offset];
            [KLHttp GET:url headers:headers completion:done];
        }];
    }
    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        return [json isKindOfClass:[NSArray class]] || ([json isKindOfClass:[NSDictionary class]] && [json[@"data"] isKindOfClass:[NSArray class]]);
    } completion:^(id json, NSError *error) {
        NSArray *list = nil;
        if ([json isKindOfClass:[NSDictionary class]] && [json[@"data"] isKindOfClass:[NSArray class]]) list = json[@"data"];
        else if ([json isKindOfClass:[NSArray class]]) list = json;
        NSMutableArray *clean = [NSMutableArray array];
        for (id item in list) if ([item isKindOfClass:[NSDictionary class]]) [clean addObject:item];
        if (completion) completion(clean, error);
    }];
}

#pragma mark - Relations

- (void)relations:(NSInteger)bid completion:(void (^)(NSArray *, NSError *))completion {
    NSDictionary *headers = [self headersWithAuth:NO];
    NSMutableArray *starters = [NSMutableArray array];
    for (NSString *base in [self apiBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/v0/subjects/%ld/subjects", base, (long)bid];
            [KLHttp GET:url headers:headers completion:done];
        }];
    }
    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        return [json isKindOfClass:[NSArray class]];
    } completion:^(id json, NSError *error) {
        NSMutableArray *items = [NSMutableArray array];
        if ([json isKindOfClass:[NSArray class]]) {
            for (NSDictionary *d in json) {
                KLBangumiItem *item = [KLBangumiItem fromDictionary:d];
                if (item.bid > 0) [items addObject:item];
            }
        }
        if (completion) completion(items, error);
    }];
}

#pragma mark - Auth / collections

- (void)validateToken:(NSString *)token completion:(void (^)(NSString *, NSError *))completion {
    NSMutableDictionary *h = [self headersWithAuth:NO];
    h[@"Authorization"] = [@"Bearer " stringByAppendingString:token ?: @""];
    NSMutableArray *starters = [NSMutableArray array];
    for (NSString *base in [self apiBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/v0/me", base];
            [KLHttp GET:url headers:h completion:done];
        }];
    }
    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        return [json isKindOfClass:[NSDictionary class]] && [json[@"username"] description].length > 0;
    } completion:^(id json, NSError *error) {
        NSString *name = [json isKindOfClass:[NSDictionary class]] ? json[@"username"] : nil;
        NSError *finalError = error;
        if (name.length == 0 && !finalError) finalError = [NSError errorWithDomain:@"KLBangumi" code:-2 userInfo:@{NSLocalizedDescriptionKey: @"Token 无效或已过期"}];
        if (completion) completion(name, finalError);
    }];
}

- (void)updateCollection:(NSInteger)bid type:(NSInteger)type completion:(void (^)(BOOL, NSError *))completion {
    if (self.token.length == 0) {
        if (completion) completion(NO, [NSError errorWithDomain:@"KLBangumi" code:401 userInfo:@{NSLocalizedDescriptionKey: @"请先在设置中登录 Bangumi"}]);
        return;
    }
    NSMutableDictionary *h = [self headersWithAuth:YES];
    h[@"Content-Type"] = @"application/json";
    NSData *body = [NSJSONSerialization dataWithJSONObject:@{@"type": @(type)} options:0 error:NULL];
    NSMutableArray *starters = [NSMutableArray array];
    for (NSString *base in [self apiBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/v0/users/-/collections/%ld", base, (long)bid];
            [KLHttp requestURL:url method:@"POST" headers:h body:body completion:done];
        }];
    }
    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        return response.statusCode >= 200 && response.statusCode < 300;
    } completion:^(id json, NSError *error) {
        if (completion) completion(error == nil, error);
    }];
}

- (void)userCollections:(NSString *)username token:(NSString *)token completion:(void (^)(NSArray *, NSError *))completion {
    if (!username.length) {
        if (completion) completion(@[], nil);
        return;
    }
    NSMutableDictionary *h = [self headersWithAuth:NO];
    if (token.length) h[@"Authorization"] = [@"Bearer " stringByAppendingString:token];
    NSMutableArray *starters = [NSMutableArray array];
    for (NSString *base in [self apiBaseCandidates]) {
        [starters addObject:^void(KLHttpDone done) {
            NSString *url = [NSString stringWithFormat:@"%@/v0/users/%@/collections?subject_type=2&limit=50&offset=0", base, [KLHttp encode:username]];
            [KLHttp GET:url headers:h completion:done];
        }];
    }
    [self race:starters accept:^BOOL(id json, NSHTTPURLResponse *response) {
        return [json isKindOfClass:[NSDictionary class]] && [json[@"data"] isKindOfClass:[NSArray class]];
    } completion:^(id json, NSError *error) {
        NSMutableArray *items = [NSMutableArray array];
        if ([json isKindOfClass:[NSDictionary class]] && [json[@"data"] isKindOfClass:[NSArray class]]) {
            for (NSDictionary *d in json[@"data"]) {
                if (![d isKindOfClass:[NSDictionary class]]) continue;
                NSDictionary *subject = [d[@"subject"] isKindOfClass:[NSDictionary class]] ? d[@"subject"] : d;
                KLBangumiItem *item = [KLBangumiItem fromDictionary:subject];
                if (item.bid > 0) [items addObject:item];
            }
        }
        if (completion) completion(items, error);
    }];
}

@end
