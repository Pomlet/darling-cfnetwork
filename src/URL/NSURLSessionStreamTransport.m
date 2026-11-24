//
//  NSURLSessionStreamTransport.m
//  CFNetwork
//
//  NSURLSessionTask's default transport: one CFURLConnection per
//  exchange, on the CF stream stack NSURLConnection uses, so tasks share its
//  TLS checks, cookies and gzip/deflate decoding.
//

#import "NSURLSessionTransport.h"
#import "NSCFURLSession.h"
#import "NSURLRequestInternal.h"
#import "NSURLResponseInternal.h"
#import <CFNetwork/CFNetworkErrors.h>
#import <CFNetwork/CFURLConnection.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSError.h>
#import <Foundation/NSSet.h>
#import <Foundation/NSString.h>
#import <Foundation/NSURLError.h>
#import <Foundation/NSURLRequest.h>
#import <Foundation/NSURLResponse.h>
#import <Foundation/NSURLSession.h>
#import <Foundation/NSValue.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include "SecureTransportPriv.h"

@class _NSURLSessionStreamTransfer;
@class _NSURLSessionCurlTransfer;

Class _NSURLSessionTransferClass(_NSURLSessionTaskSettings *settings)
{
    static BOOL curlSelected;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *name = getenv("DARLING_URLSESSION_TRANSPORT");
        curlSelected = name != NULL && strcmp(name, "curl") == 0;
    });
    if (curlSelected || [settings preconnect] || [settings bytesPerSecondLimit] > 0)
        return [_NSURLSessionCurlTransfer class];
    return [_NSURLSessionStreamTransfer class];
}

static CFRunLoopRef transportRunLoop;

static void *transportThread(void *ready)
{
    pthread_setname_np("com.apple.NSURLSession-stream");
    transportRunLoop = (CFRunLoopRef)CFRetain(CFRunLoopGetCurrent());
    // A run loop with no source returns at once.
    CFRunLoopSourceContext context = { 0 };
    CFRunLoopSourceRef keepAlive = CFRunLoopSourceCreate(NULL, 0, &context);
    CFRunLoopAddSource(transportRunLoop, keepAlive, kCFRunLoopDefaultMode);
    CFRelease(keepAlive);
    dispatch_semaphore_signal((dispatch_semaphore_t)ready);
    for (;;)
        CFRunLoopRun();
    return NULL;
}

// Runs block on the transport thread, which owns every CFURLConnection here:
// a connection delivers its events on the run loop that scheduled it.
static void performOnTransportThread(void (^block)(void))
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        pthread_t thread;
        pthread_create(&thread, NULL, transportThread, ready);
        pthread_detach(thread);
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        dispatch_release(ready);
    });
    CFRunLoopPerformBlock(transportRunLoop, kCFRunLoopDefaultMode, ^{
        @autoreleasepool {
            block();
        }
    });
    CFRunLoopWakeUp(transportRunLoop);
}

static NSDictionary *sslSettingsForConfiguration(NSURLSessionConfiguration *configuration)
{
    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
    if (configuration.TLSMinimumSupportedProtocol != kSSLProtocolUnknown)
        settings[@"kCFStreamSSLProtocolVersionMin"] = @(configuration.TLSMinimumSupportedProtocol);
    if (configuration.TLSMaximumSupportedProtocol != kSSLProtocolUnknown)
        settings[@"kCFStreamSSLProtocolVersionMax"] = @(configuration.TLSMaximumSupportedProtocol);
    return settings.count ? settings : nil;
}

static NSInteger codeForPOSIXError(NSInteger code)
{
    switch (code)
    {
        case ECONNREFUSED:
        case EHOSTUNREACH:
        case ENETUNREACH:
        case EADDRNOTAVAIL:
            return NSURLErrorCannotConnectToHost;
        case ETIMEDOUT:
            return NSURLErrorTimedOut;
        case ECONNRESET:
        case EPIPE:
        case ENOTCONN:
            return NSURLErrorNetworkConnectionLost;
        case ENETDOWN:
            return NSURLErrorNotConnectedToInternet;
        default:
            return NSURLErrorUnknown;
    }
}

static NSInteger codeForSSLError(NSInteger code)
{
    switch (code)
    {
        case errSSLXCertChainInvalid:
        case errSSLUnknownRootCert:
        case errSSLNoRootCert:
        case errSSLHostNameMismatch:
            return NSURLErrorServerCertificateUntrusted;
        case errSSLCertExpired:
            return NSURLErrorServerCertificateHasBadDate;
        case errSSLCertNotYetValid:
            return NSURLErrorServerCertificateNotYetValid;
        default:
            return code <= -9800 && code > -9900 ? NSURLErrorSecureConnectionFailed : NSURLErrorUnknown;
    }
}

// The CF stream stack reports socket, resolver and TLS failures in their own
// domains; tasks report NSURLErrorDomain with the cause underneath.
static NSError *sessionError(NSError *error)
{
    NSString *domain = [error domain];
    if ([domain isEqualToString:NSURLErrorDomain])
        return error;

    NSInteger code = NSURLErrorUnknown;
    if ([domain isEqualToString:@"POSIX"] || [domain isEqualToString:NSPOSIXErrorDomain])
        code = codeForPOSIXError([error code]);
    else if ([domain isEqualToString:@"NetDB"])
        code = NSURLErrorCannotFindHost;
    else if ([domain isEqualToString:(NSString *)kCFErrorDomainCFNetwork] && ([error code] == kCFHostErrorHostNotFound || [error code] == kCFHostErrorUnknown))
        code = NSURLErrorCannotFindHost;
    else if ([domain isEqualToString:@"SSL"] || [domain isEqualToString:@"MacOSStatus"] || [domain isEqualToString:NSOSStatusErrorDomain])
        code = codeForSSLError([error code]);
    return [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:@{ NSUnderlyingErrorKey: error }];
}

__attribute__((visibility("hidden")))
@interface _NSURLSessionStreamTransfer : NSObject <_NSURLSessionTransfer> {
    NSURLRequest *_request;
    NSDictionary *_sslSettings;

    // Transport thread only.
    id <_NSURLSessionTransferClient> _client;
    CFURLConnectionRef _connection;
    BOOL _cancelled;
}
- (void)_receivedResponse:(CFURLResponseRef)response;
- (void)_receivedData:(CFDataRef)data;
- (void)_finishedWithError:(CFErrorRef)error failed:(BOOL)failed;
@end

static void connectionResponse(const void *transfer, CFURLResponseRef response)
{
    @autoreleasepool {
        [(_NSURLSessionStreamTransfer *)transfer _receivedResponse:response];
    }
}

static void connectionData(const void *transfer, CFDataRef data)
{
    @autoreleasepool {
        [(_NSURLSessionStreamTransfer *)transfer _receivedData:data];
    }
}

static void connectionFinished(const void *transfer)
{
    @autoreleasepool {
        [(_NSURLSessionStreamTransfer *)transfer _finishedWithError:NULL failed:NO];
    }
}

static void connectionFailed(const void *transfer, CFErrorRef error)
{
    @autoreleasepool {
        [(_NSURLSessionStreamTransfer *)transfer _finishedWithError:error failed:YES];
    }
}

@implementation _NSURLSessionStreamTransfer

- (id)initWithRequest:(NSURLRequest *)request configuration:(NSURLSessionConfiguration *)configuration
    settings:(_NSURLSessionTaskSettings *)settings client:(id <_NSURLSessionTransferClient>)client
{
    self = [super init];
    if (self)
    {
        NSMutableURLRequest *sent = [[request mutableCopy] autorelease];
        // As on macOS, a POST or PUT without a body says so; CFHTTPMessage
        // only counts a body that is there.
        NSString *method = [[sent HTTPMethod] uppercaseString];
        if (([method isEqualToString:@"POST"] || [method isEqualToString:@"PUT"]) &&
            [[sent HTTPBody] length] == 0 && [sent valueForHTTPHeaderField:@"Content-Length"] == nil)
            [sent setValue:@"0" forHTTPHeaderField:@"Content-Length"];
        _request = [sent copy];
        _sslSettings = [sslSettingsForConfiguration(configuration) retain];
        _client = [client retain];
    }
    return self;
}

- (void)dealloc
{
    [_request release];
    [_sslSettings release];
    [_client release];
    [super dealloc];
}

- (void)start
{
    [self retain];
    performOnTransportThread(^{
        [self _startConnection];
        [self release];
    });
}

// CFURLConnection cannot stop reading part-way, so a suspended task holds
// what arrives instead.
- (void)setSuspended:(BOOL)suspended
{
}

- (void)cancel
{
    [self retain];
    performOnTransportThread(^{
        _cancelled = YES;
        [self _releaseConnectionCancelling:YES];
        [_client release];
        _client = nil;
        [self release];
    });
}

// The methods below run on the transport thread.

- (void)_startConnection
{
    if (_cancelled)
        return;

    CFURLConnectionContext context = {
        .version = 0,
        .info = self,
        .failed = connectionFailed,
    };
    CFURLConnectionHandlerContext handler = {
        .version = 0,
        .info = self,
        .response = connectionResponse,
        .data = connectionData,
        .finished = connectionFinished,
    };
    _connection = CFURLConnectionCreate(kCFAllocatorDefault, [_request _CFURLRequest], &context);
    // Held while the connection can call back into this transfer.
    [self retain];
    _CFURLConnectionSetSSLSettings(_connection, (CFDictionaryRef)_sslSettings);
    _CFURLConnectionSetFollowsRedirects(_connection, false);
    CFURLConnectionScheduleWithRunLoop(_connection, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    CFURLConnectionSetHandler(_connection, &handler);
    CFURLConnectionStart(_connection);
}

- (void)_releaseConnectionCancelling:(BOOL)cancel
{
    CFURLConnectionRef connection = _connection;
    if (connection == NULL)
        return;
    _connection = NULL;
    if (cancel)
    {
        CFURLConnectionCancel(connection);
        CFURLConnectionUnscheduleFromRunLoop(connection, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    }
    // The connection may be calling into this transfer right now; let it return first.
    CFRunLoopPerformBlock(CFRunLoopGetCurrent(), kCFRunLoopDefaultMode, ^{
        CFRelease(connection);
        [self release];
    });
}

- (void)_receivedResponse:(CFURLResponseRef)response
{
    if (_client == nil)
        return;
    // QUIRK: CFURLConnection reports no upload progress. The server answers
    // after reading the body, so the whole body counts as sent by then.
    NSUInteger bodyLength = [[_request HTTPBody] length];
    if (bodyLength != 0)
        [_client _transfer:self didSendBodyBytes:bodyLength];
    [_client _transfer:self didReceiveResponse:[NSHTTPURLResponse _responseWithCFURLResponse:response]];
}

- (void)_receivedData:(CFDataRef)data
{
    [_client _transfer:self didReceiveData:[[(NSData *)data copy] autorelease]];
}

- (void)_finishedWithError:(CFErrorRef)error failed:(BOOL)failed
{
    id <_NSURLSessionTransferClient> client = _client;
    if (client == nil)
        return;
    _client = nil;
    [self _releaseConnectionCancelling:NO];

    NSError *result = nil;
    if (error != NULL)
        result = sessionError((NSError *)error);
    else if (failed)
        result = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorUnknown userInfo:nil];
    [client _transfer:self didCompleteWithError:result];
    [client release];
}

@end
