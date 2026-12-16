#import "macos.h"

@interface Download : NSObject
@property uint64_t identifier;
@property(strong) NSURLSessionDataTask *task;
@property size_t limit;
@property(strong) NSMutableData *bytes;
@property(strong) NSHTTPURLResponse *response;
@property(copy) NSString *errorMessage;
@end
@implementation Download
@end

@interface Transport : NSObject <NSURLSessionDataDelegate>
@property(strong) NSURLSession *session;
@property(strong) NSMutableDictionary<NSNumber *, Download *> *active;
@end

static Transport *transport;

void closeTransport(void) {
    [transport.session invalidateAndCancel];
    transport = nil;
}

// Drop the delegate entry before cancellation so an old completion cannot
// consume a slot or deliver a response to a newer navigation.
void platform_cancel_request(uint64_t identifier) {
    for (NSNumber *key in transport.active.allKeys) {
        Download *item = transport.active[key];
        if (item.identifier != identifier) continue;
        [transport.active removeObjectForKey:key];
        [item.task cancel];
        break;
    }
}

@implementation Transport
- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    self.active = [NSMutableDictionary dictionary];
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.URLCache = nil;
    configuration.HTTPCookieStorage = nil;
    configuration.URLCredentialStorage = nil;
    configuration.HTTPShouldSetCookies = NO;
    configuration.timeoutIntervalForRequest = 20;
    configuration.timeoutIntervalForResource = 30;
    self.session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:NSOperationQueue.mainQueue];
    return self;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
        willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
        completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)request;
    self.active[@(task.taskIdentifier)].response = response;
    completionHandler(nil);
}
static BOOL skipResponseBody(NSInteger status) {
    switch (status) {
        case 301: case 302: case 303: case 304: case 307: case 308:
            return YES;
        default:
            return NO;
    }
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
        didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    Download *download = self.active[@(task.taskIdentifier)];
    if (!download || ![response isKindOfClass:NSHTTPURLResponse.class]) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    download.response = (NSHTTPURLResponse *)response;
    const NSInteger status = download.response.statusCode;
    if (skipResponseBody(status)) {
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    if (response.expectedContentLength > (int64_t)download.limit) {
        download.errorMessage = @"The response exceeded the download limit.";
        completionHandler(NSURLSessionResponseCancel);
    } else {
        completionHandler(NSURLSessionResponseAllow);
    }
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    (void)session;
    Download *download = self.active[@(task.taskIdentifier)];
    if (!download) return;
    if (data.length > download.limit - download.bytes.length) {
        download.errorMessage = @"The response exceeded the download limit.";
        [task cancel];
        return;
    }
    [download.bytes appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    NSNumber *key = @(task.taskIdentifier);
    Download *download = self.active[key];
    if (!download) return;
    [self.active removeObjectForKey:key];
    const NSInteger status = download.response.statusCode;
    NSString *problem = download.errorMessage;
    logResponse(download.response, download.bytes.length);
    if (!problem && error && !(skipResponseBody(status) && error.code == NSURLErrorCancelled)) {
        problem = error.localizedDescription;
    }
    // Pass Foundation's combined field intact for cookie-date parsing in Zig.
    __attribute__((objc_precise_lifetime)) NSString *setCookie = [download.response valueForHTTPHeaderField:@"Set-Cookie"];
    const char *cookieValue = setCookie.UTF8String;
    if (cookieValue && strlen(cookieValue) != [setCookie lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) cookieValue = NULL;
    const char *setCookies[] = { cookieValue };
    StardustCacheHeaders headers = {
        [download.response valueForHTTPHeaderField:@"Cache-Control"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Vary"].UTF8String,
        [download.response valueForHTTPHeaderField:@"ETag"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Last-Modified"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Date"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Age"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Expires"].UTF8String,
    };
    browser_network_response(download.identifier, (unsigned)status,
        [download.response valueForHTTPHeaderField:@"Location"].UTF8String,
        [download.response valueForHTTPHeaderField:@"Content-Type"].UTF8String,
        download.bytes.bytes, download.bytes.length, problem.UTF8String,
        [download.response valueForHTTPHeaderField:@"Content-Security-Policy"].UTF8String,
        setCookies[0] ? setCookies : NULL, setCookies[0] ? 1 : 0, &headers);
}
@end

bool platform_request(uint64_t id, const char *url, size_t limit, const uint8_t *body, size_t body_length, const char *cookie, const char *etag, const char *modified) {
    if (!transport) transport = [[Transport alloc] init];
    if (transport.active.count >= 24) return false;
    NSURL *target = [NSURL URLWithString:String(url)];
    if (!target || ![target.scheme.lowercaseString isEqualToString:@"https"] || !target.host ||
        target.user || target.password) return false;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:target];
    request.HTTPShouldHandleCookies = NO;
    if (etag) [request setValue:String(etag) forHTTPHeaderField:@"If-None-Match"];
    if (modified) [request setValue:String(modified) forHTTPHeaderField:@"If-Modified-Since"];
    if (cookie) [request setValue:String(cookie) forHTTPHeaderField:@"Cookie"];
    if (body) {
        request.HTTPMethod = @"POST";
        request.HTTPBody = [NSData dataWithBytes:body length:body_length];
        [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    }
    NSURLSessionDataTask *task = [transport.session dataTaskWithRequest:request];
    if (!task) return false;
    Download *download = [[Download alloc] init];
    download.identifier = id;
    download.task = task;
    download.limit = limit;
    download.bytes = [NSMutableData data];
    transport.active[@(task.taskIdentifier)] = download;
    [task resume];
    return true;
}
