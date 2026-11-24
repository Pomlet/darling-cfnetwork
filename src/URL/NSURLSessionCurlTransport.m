//
//  NSURLSessionCurlTransport.m
//  CFNetwork
//
//  NSURLSessionTask's libcurl transport: upstream Darling's curl
//  data task, cut down to one HTTP exchange. Everything above the exchange
//  stays in __NSCFURLSessionDataTask.
//

#import "NSURLSessionTransport.h"
#import "NSURLSessionCurl.h"
#import "NSURLSessionCurlErrors.h"
#import "NSCFURLSession.h"
#import <Foundation/NSArray.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSError.h>
#import <Foundation/NSString.h>
#import <Foundation/NSURL.h>
#import <Foundation/NSURLError.h>
#import <Foundation/NSURLRequest.h>
#import <Foundation/NSURLResponse.h>
#import <Foundation/NSURLSession.h>
#include <stdlib.h>

__attribute__((visibility("hidden")))
@interface _NSURLSessionCurlTransfer : NSObject <_NSURLSessionTransfer, _NSURLSessionCurlTransfer> {
    NSURLRequest *_request;
    uint16_t _minimumTLSVersion;
    uint16_t _maximumTLSVersion;
    BOOL _preconnect;
    int64_t _bytesPerSecondLimit;

    // Transport thread only, once started.
    id <_NSURLSessionTransferClient> _client;
    void *_easy;
    void *_headerList;
    NSData *_uploadBody;
    char *_errorBuffer;
    NSInteger _pendingStatusCode;
    NSString *_pendingHTTPVersion;
    NSMutableArray *_pendingHeaderLines;
    int64_t _bytesSent;
    BOOL _inMulti;
}
- (void)_receivedHeaderLine:(const char *)bytes length:(size_t)length;
- (void)_receivedBody:(const char *)bytes length:(size_t)length;
- (void)_uploadedBytes:(int64_t)uploaded;
@end

static size_t headerCallback(char *buffer, size_t size, size_t count, void *transfer)
{
    [(_NSURLSessionCurlTransfer *)transfer _receivedHeaderLine:buffer length:size * count];
    return size * count;
}

static size_t writeCallback(char *buffer, size_t size, size_t count, void *transfer)
{
    [(_NSURLSessionCurlTransfer *)transfer _receivedBody:buffer length:size * count];
    return size * count;
}

static int progressCallback(void *transfer, curl_off_t downloadTotal, curl_off_t downloaded, curl_off_t uploadTotal, curl_off_t uploaded)
{
    [(_NSURLSessionCurlTransfer *)transfer _uploadedBytes:uploaded];
    return 0;
}

// tls_protocol_version_t is the TLS wire version; libcurl numbers 1.0 to 1.3 from 4.
static long curlTLSVersion(uint16_t version)
{
    return version >= 0x0301 && version <= 0x0304 ? CURL_SSLVERSION_TLSv1_0 + (version - 0x0301) : CURL_SSLVERSION_DEFAULT;
}

@implementation _NSURLSessionCurlTransfer

- (id)initWithRequest:(NSURLRequest *)request configuration:(NSURLSessionConfiguration *)configuration
    settings:(_NSURLSessionTaskSettings *)settings client:(id <_NSURLSessionTransferClient>)client
{
    self = [super init];
    if (self)
    {
        _request = [request copy];
        _minimumTLSVersion = [configuration TLSMinimumSupportedProtocolVersion];
        _maximumTLSVersion = [configuration TLSMaximumSupportedProtocolVersion];
        _preconnect = [settings preconnect];
        _bytesPerSecondLimit = [settings bytesPerSecondLimit];
        _client = [client retain];
        _pendingHeaderLines = [[NSMutableArray alloc] init];
    }
    return self;
}

- (void)dealloc
{
    [_request release];
    [_client release];
    [_pendingHTTPVersion release];
    [_pendingHeaderLines release];
    free(_errorBuffer);
    [super dealloc];
}

- (const _NSURLSessionCurlAPI *)_curl
{
    NSString *unused;
    return _NSURLSessionCurlGetAPI(&unused);
}

- (void)_completeWithCode:(NSInteger)code description:(NSString *)description
{
    id <_NSURLSessionTransferClient> client = _client;
    _client = nil;
    NSError *error = nil;
    if (code != 0)
        error = [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:description ? @{ NSLocalizedDescriptionKey: description } : nil];
    [client _transfer:self didCompleteWithError:error];
    [client release];
}

- (void)start
{
    NSString *loadError = nil;
    if (_NSURLSessionCurlGetAPI(&loadError) == NULL)
    {
        [self _completeWithCode:NSURLErrorUnknown description:loadError];
        return;
    }
    [self retain];
    _NSURLSessionCurlPerform(^{
        [self _startTransfer];
        [self release];
    });
}

- (void)setSuspended:(BOOL)suspended
{
    [self retain];
    _NSURLSessionCurlPerform(^{
        if (_easy != NULL)
            [self _curl]->easy_pause(_easy, suspended ? CURLPAUSE_ALL : CURLPAUSE_CONT);
        [self release];
    });
}

- (void)cancel
{
    NSString *unused;
    if (_NSURLSessionCurlGetAPI(&unused) == NULL)
        return;
    [self retain];
    _NSURLSessionCurlPerform(^{
        if (_easy != NULL)
            _NSURLSessionCurlRemoveHandle(_easy);
        [self _releaseEasy];
        [_client release];
        _client = nil;
        [self _leaveMulti];
        [self release];
    });
}

// The methods below run on the transport thread.

- (void)_releaseEasy
{
    const _NSURLSessionCurlAPI *curl = [self _curl];
    if (_easy != NULL)
    {
        curl->easy_cleanup(_easy);
        _easy = NULL;
    }
    if (_headerList != NULL)
    {
        curl->slist_free_all(_headerList);
        _headerList = NULL;
    }
    [_uploadBody release];
    _uploadBody = nil;
}

- (struct curl_slist *)_headerList
{
    const _NSURLSessionCurlAPI *curl = [self _curl];
    NSDictionary *headers = [_request allHTTPHeaderFields];
    BOOL hasExpect = NO;
    struct curl_slist *list = NULL;
    for (NSString *name in headers)
    {
        NSString *value = [headers objectForKey:name];
        // "Name;" is libcurl's spelling of a header with an empty value.
        NSString *line = [value length] != 0 ? [NSString stringWithFormat:@"%@: %@", name, value] : [name stringByAppendingString:@";"];
        list = curl->slist_append(list, [line UTF8String]);
        if ([name caseInsensitiveCompare:@"Expect"] == NSOrderedSame)
            hasExpect = YES;
    }
    if (!hasExpect)
        list = curl->slist_append(list, "Expect:");
    return list;
}

- (void)_startTransfer
{
    if (_client == nil)
        return;

    const _NSURLSessionCurlAPI *curl = [self _curl];
    CURL *easy = curl->easy_init();
    if (easy == NULL)
    {
        [self _completeWithCode:NSURLErrorUnknown description:@"curl_easy_init failed"];
        return;
    }
    _easy = easy;
    _errorBuffer = malloc(CURL_ERROR_SIZE);
    _errorBuffer[0] = '\0';

    curl->easy_setopt(easy, CURLOPT_URL, [[[_request URL] absoluteString] UTF8String]);
    curl->easy_setopt(easy, CURLOPT_PRIVATE, self);
    curl->easy_setopt(easy, CURLOPT_ERRORBUFFER, _errorBuffer);
    curl->easy_setopt(easy, CURLOPT_NOSIGNAL, 1L);
    curl->easy_setopt(easy, CURLOPT_PROTOCOLS, (long)(CURLPROTO_HTTP | CURLPROTO_HTTPS));
    curl->easy_setopt(easy, CURLOPT_FOLLOWLOCATION, 0L);
    curl->easy_setopt(easy, CURLOPT_SUPPRESS_CONNECT_HEADERS, 1L);
    curl->easy_setopt(easy, CURLOPT_ACCEPT_ENCODING, "");
    curl->easy_setopt(easy, CURLOPT_HEADERFUNCTION, headerCallback);
    curl->easy_setopt(easy, CURLOPT_HEADERDATA, self);
    curl->easy_setopt(easy, CURLOPT_WRITEFUNCTION, writeCallback);
    curl->easy_setopt(easy, CURLOPT_WRITEDATA, self);

    // libcurl's TLS backend decides server trust, using libcurl's CA bundle
    // (/etc/ssl/cert.pem) as the only anchors; SecTrust, the keychain and
    // its trust settings are not consulted. Verification is libcurl's
    // default, and is set here too so that it stays on. A server that fails
    // it ends the task with NSURLErrorServerCertificateUntrusted. Without a
    // SecTrustRef for the connection, delegates are not offered
    // NSURLAuthenticationMethodServerTrust challenges.
    curl->easy_setopt(easy, CURLOPT_SSL_VERIFYPEER, 1L);
    curl->easy_setopt(easy, CURLOPT_SSL_VERIFYHOST, 2L);
    long maximum = curlTLSVersion(_maximumTLSVersion);
    curl->easy_setopt(easy, CURLOPT_SSLVERSION, curlTLSVersion(_minimumTLSVersion) | (maximum != CURL_SSLVERSION_DEFAULT ? maximum << 16 : 0));

    NSString *method = [[_request HTTPMethod] uppercaseString];
    NSData *body = [_request HTTPBody];
    if ([body length] != 0)
    {
        _uploadBody = [body retain];
        curl->easy_setopt(easy, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)[body length]);
        curl->easy_setopt(easy, CURLOPT_POSTFIELDS, [body bytes]);
        if (![method isEqualToString:@"POST"])
            curl->easy_setopt(easy, CURLOPT_CUSTOMREQUEST, [method UTF8String]);
        curl->easy_setopt(easy, CURLOPT_NOPROGRESS, 0L);
        curl->easy_setopt(easy, CURLOPT_XFERINFOFUNCTION, progressCallback);
        curl->easy_setopt(easy, CURLOPT_XFERINFODATA, self);
    }
    else if ([method isEqualToString:@"GET"])
    {
        curl->easy_setopt(easy, CURLOPT_HTTPGET, 1L);
    }
    else if ([method isEqualToString:@"HEAD"])
    {
        curl->easy_setopt(easy, CURLOPT_NOBODY, 1L);
    }
    else if ([method isEqualToString:@"POST"])
    {
        curl->easy_setopt(easy, CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)0);
        curl->easy_setopt(easy, CURLOPT_POSTFIELDS, "");
    }
    else
    {
        curl->easy_setopt(easy, CURLOPT_CUSTOMREQUEST, [method UTF8String]);
    }

    _headerList = [self _headerList];
    curl->easy_setopt(easy, CURLOPT_HTTPHEADER, _headerList);

    // A preconnect task only opens the connection (and does the TLS handshake); it completes
    // without sending the request, so it has no response. Observed on macOS 26.7.3; test:
    // nsurlsessiontask-preconnect.
    if (_preconnect)
        curl->easy_setopt(easy, CURLOPT_CONNECT_ONLY, 1L);
    if (_bytesPerSecondLimit > 0)
        curl->easy_setopt(easy, CURLOPT_MAX_RECV_SPEED_LARGE, (curl_off_t)_bytesPerSecondLimit);

    CURLMcode added = _NSURLSessionCurlAddHandle(easy);
    if (added != CURLM_OK)
    {
        [self _releaseEasy];
        [self _completeWithCode:NSURLErrorUnknown description:[NSString stringWithFormat:@"curl_multi_add_handle failed (%d)", added]];
        return;
    }
    // The multi handle holds the easy handle until it completes or is cancelled.
    _inMulti = YES;
    [self retain];
}

- (void)_leaveMulti
{
    if (!_inMulti)
        return;
    _inMulti = NO;
    [self autorelease];
}

- (void)_receivedHeaderLine:(const char *)bytes length:(size_t)length
{
    NSString *raw = [[NSString alloc] initWithBytes:bytes length:length encoding:NSISOLatin1StringEncoding];
    NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\r\n"]];
    [raw release];

    if ([line hasPrefix:@"HTTP/"])
    {
        NSArray *parts = [line componentsSeparatedByString:@" "];
        if ([parts count] < 2)
            return;
        [_pendingHTTPVersion release];
        _pendingHTTPVersion = [[parts objectAtIndex:0] copy];
        _pendingStatusCode = [[parts objectAtIndex:1] integerValue];
        [_pendingHeaderLines removeAllObjects];
        return;
    }
    // Trailers after a chunked body arrive with no status line before them.
    if (_pendingStatusCode == 0)
        return;
    if ([line length] == 0)
    {
        if (_pendingStatusCode >= 100 && _pendingStatusCode < 200)
            return;
        [self _headersComplete];
        return;
    }
    unichar first = [line characterAtIndex:0];
    if ((first == ' ' || first == '\t') && [_pendingHeaderLines count] != 0)
    {
        NSString *folded = [[_pendingHeaderLines lastObject] stringByAppendingFormat:@" %@", [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
        [_pendingHeaderLines replaceObjectAtIndex:[_pendingHeaderLines count] - 1 withObject:folded];
        return;
    }
    [_pendingHeaderLines addObject:line];
}

- (NSDictionary *)_pendingHeaderFields
{
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    NSMutableDictionary *namesByLowercase = [NSMutableDictionary dictionary];
    NSCharacterSet *whitespace = [NSCharacterSet whitespaceCharacterSet];
    for (NSString *line in _pendingHeaderLines)
    {
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound)
            continue;
        NSString *name = [[line substringToIndex:colon.location] stringByTrimmingCharactersInSet:whitespace];
        NSString *value = [[line substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:whitespace];
        NSString *existingName = [namesByLowercase objectForKey:[name lowercaseString]];
        if (existingName != nil)
        {
            NSString *joined = [NSString stringWithFormat:@"%@, %@", [fields objectForKey:existingName], value];
            [fields setObject:joined forKey:existingName];
        }
        else
        {
            [namesByLowercase setObject:name forKey:[name lowercaseString]];
            [fields setObject:value forKey:name];
        }
    }
    return fields;
}

- (void)_headersComplete
{
    NSHTTPURLResponse *response = [[[NSHTTPURLResponse alloc] initWithURL:[_request URL]
                                                              statusCode:_pendingStatusCode
                                                             HTTPVersion:_pendingHTTPVersion
                                                            headerFields:[self _pendingHeaderFields]] autorelease];
    _pendingStatusCode = 0;
    [_pendingHeaderLines removeAllObjects];
    [_client _transfer:self didReceiveResponse:response];
}

- (void)_receivedBody:(const char *)bytes length:(size_t)length
{
    [_client _transfer:self didReceiveData:[NSData dataWithBytes:bytes length:length]];
}

- (void)_uploadedBytes:(int64_t)uploaded
{
    if (uploaded <= _bytesSent)
        return;
    _bytesSent = uploaded;
    [_client _transfer:self didSendBodyBytes:uploaded];
}

- (void)_curlTransferDidCompleteWithCode:(CURLcode)code
{
    NSString *message = nil;
    long verifyResult = 0;
    if (code != CURLE_OK)
    {
        const char *text = _errorBuffer[0] != '\0' ? _errorBuffer : [self _curl]->easy_strerror(code);
        message = [NSString stringWithUTF8String:text];
        if (code == CURLE_PEER_FAILED_VERIFICATION)
            [self _curl]->easy_getinfo(_easy, CURLINFO_SSL_VERIFYRESULT, &verifyResult);
    }
    [self _releaseEasy];
    [self _leaveMulti];
    [self _completeWithCode:code == CURLE_OK ? 0 : _NSURLSessionErrorCodeForCurl(code, verifyResult) description:message];
}

@end
