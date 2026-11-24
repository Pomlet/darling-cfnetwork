//
//  NSCFURLSession.m
//  CFNetwork
//
//  Copyright (c) 2014 Apportable. All rights reserved.
//
//  A data task moves each HTTP exchange through a transfer (see
//  NSURLSessionTransport.h). Redirect handling, the libcurl error mapping and
//  the response-disposition pause follow swift-corelibs-foundation's
//  URLSession (Apache License 2.0 with Runtime Library Exception).
//

#import "NSCFURLSession.h"
#import "NSURLSessionTransport.h"
#import "NSURLRequestInternal.h"
#import <CFNetwork/CFNSURLConnection.h>

#import <Foundation/NSArray.h>
#import <Foundation/NSBundle.h>
#import <Foundation/NSCharacterSet.h>
#import <Foundation/NSData.h>
#import <Foundation/NSDate.h>
#import <Foundation/NSDateInterval.h>
#import <Foundation/NSDictionary.h>
#import <Foundation/NSError.h>
#import <Foundation/NSHTTPCookie.h>
#import <Foundation/NSHTTPCookieStorage.h>
#import <Foundation/NSException.h>
#import <Foundation/NSLock.h>
#import <Foundation/NSOperation.h>
#import <Foundation/NSPathUtilities.h>
#import <Foundation/NSProcessInfo.h>
#import <Foundation/NSSet.h>
#import <Foundation/NSString.h>
#import <Foundation/NSURL.h>
#import <Foundation/NSURLError.h>
#import <Foundation/NSURLResponse.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <sys/utsname.h>

// swift-corelibs-foundation's limit; Apple does not document one.
static const NSUInteger kMaximumRedirects = 20;

typedef void (^DataTaskCompletionHandler)(NSData *data, NSURLResponse *response, NSError *error);

// Whether a task takes a priority it is given. A task's priority is a hint
// for the order of its transfers; the transport does not use it yet.
static BOOL acceptsTaskPriority(float priority)
{
    // QUIRK: a priority below 0 or above 1 is ignored, and the task keeps the
    // priority it had; NaN, neither, is taken. The documentation only asks for
    // a value from 0 to 1. Evidence: black-box observation on macOS 26.7.3 and
    // Mac OS X 10.14.4 (tier 2). Test: "quirk: a priority out of range is
    // ignored" in tests/nsurlsessiontask-priority.m.
    return !(priority < 0 || priority > 1);
}

@protocol _NSURLSessionMetricsDelegate
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics;
@end

// Apple sends the metrics before URLSession:task:didCompleteWithError:, whether or not the task
// has a completion handler. Delegates may wait for both before treating a task as finished.
static void deliverMetrics(__NSCFURLSession *session, NSURLSessionTask *task, NSURLSessionTaskMetrics *metrics)
{
    id delegate = [session _delegateForTask:task respondingTo:@selector(URLSession:task:didFinishCollectingMetrics:)];
    [(id <_NSURLSessionMetricsDelegate>)delegate URLSession:session task:task didFinishCollectingMetrics:metrics];
}

@interface __NSCFURLSession ()
- (NSURLSessionConfiguration *)_configurationNoCopy;
- (id)_delegateRespondingTo:(SEL)selector;
- (id)_delegateForTask:(NSURLSessionTask *)task respondingTo:(SEL)selector;
- (void)_addDelegateBlock:(void (^)(void))block;
- (void)_taskDidFinish:(NSURLSessionTask *)task;
@end

@interface __NSCFURLSessionDataTask () <_NSURLSessionTransferClient>
- (void)_setBodyObserver:(void (^)(int64_t received, int64_t expected))observer;
@end

@implementation __NSCFURLSession

@synthesize delegateQueue = _delegateQueue;

- (id)initWithConfiguration:(NSURLSessionConfiguration *)configuration delegate:(id <NSURLSessionDelegate>)delegate delegateQueue:(NSOperationQueue *)queue
{
    if (configuration == nil)
    {
        [self release];
        [NSException raise:NSInvalidArgumentException format:@"NSURLSession requires a configuration"];
    }
    self = [super init];
    if (self)
    {
        _configuration = [configuration copy];
        _delegate = [delegate retain];
        if (queue != nil)
        {
            _delegateQueue = [queue retain];
        }
        else
        {
            _delegateQueue = [[NSOperationQueue alloc] init];
            [_delegateQueue setMaxConcurrentOperationCount:1];
        }
        _lock = [[NSLock alloc] init];
        _tasks = [[NSMutableSet alloc] init];
        _nextTaskIdentifier = 1;
    }
    return self;
}

- (void)dealloc
{
    [_configuration release];
    [_delegateQueue release];
    [_delegate release];
    [_sessionDescription release];
    [_lock release];
    [_tasks release];
    [super dealloc];
}

- (void)_markShared
{
    _isSharedSession = YES;
}

- (NSURLSessionConfiguration *)configuration
{
    return [[_configuration copy] autorelease];
}

- (NSURLSessionConfiguration *)_configurationNoCopy
{
    return _configuration;
}

- (id <NSURLSessionDelegate>)delegate
{
    [_lock lock];
    id delegate = [_delegate retain];
    [_lock unlock];
    return [delegate autorelease];
}

- (id)_delegateRespondingTo:(SEL)selector
{
    id delegate = [self delegate];
    return [delegate respondsToSelector:selector] ? delegate : nil;
}

// A message about a task goes to the task's own delegate when it implements
// it, and otherwise to the session's.
- (id)_delegateForTask:(NSURLSessionTask *)task respondingTo:(SEL)selector
{
    id delegate = [task delegate];
    if ([delegate respondsToSelector:selector])
        return delegate;
    return [self _delegateRespondingTo:selector];
}

- (NSString *)sessionDescription
{
    [_lock lock];
    NSString *description = [_sessionDescription retain];
    [_lock unlock];
    return [description autorelease];
}

- (void)setSessionDescription:(NSString *)description
{
    NSString *copy = [description copy];
    [_lock lock];
    NSString *old = _sessionDescription;
    _sessionDescription = copy;
    [_lock unlock];
    [old release];
}

- (void)_addDelegateBlock:(void (^)(void))block
{
    [_delegateQueue addOperationWithBlock:block];
}

- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request completionHandler:(DataTaskCompletionHandler)completionHandler
{
    if (request == nil)
    {
        [NSException raise:NSInvalidArgumentException format:@"Cannot create a data task without a request"];
    }
    [_lock lock];
    if (_invalid)
    {
        [_lock unlock];
        [NSException raise:NSGenericException format:@"Task created in a session that has been invalidated"];
    }
    __NSCFURLSessionDataTask *task = [[__NSCFURLSessionDataTask alloc] _initWithSession:self request:request identifier:_nextTaskIdentifier++ completionHandler:completionHandler];
    [_tasks addObject:task];
    [_lock unlock];
    return [task autorelease];
}

- (NSURLSessionDataTask *)dataTaskWithRequest:(NSURLRequest *)request
{
    return [self dataTaskWithRequest:request completionHandler:nil];
}

- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url completionHandler:(DataTaskCompletionHandler)completionHandler
{
    return [self dataTaskWithRequest:[NSURLRequest requestWithURL:url] completionHandler:completionHandler];
}

- (NSURLSessionDataTask *)dataTaskWithURL:(NSURL *)url
{
    return [self dataTaskWithURL:url completionHandler:nil];
}

- (NSURLSessionDataTask *)dataTaskWithHTTPGetRequest:(NSURL *)url
{
    return [self dataTaskWithURL:url completionHandler:nil];
}

- (NSURLSessionDataTask *)dataTaskWithHTTPGetRequest:(NSURL *)url completionHandler:(DataTaskCompletionHandler)completionHandler
{
    return [self dataTaskWithURL:url completionHandler:completionHandler];
}

- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request completionHandler:(DownloadTaskCompletionHandler)completionHandler
{
    if (request == nil)
    {
        [NSException raise:NSInvalidArgumentException format:@"Cannot create a download task without a request"];
    }
    [_lock lock];
    if (_invalid)
    {
        [_lock unlock];
        [NSException raise:NSGenericException format:@"Task created in a session that has been invalidated"];
    }
    NSUInteger ident = _nextTaskIdentifier++;
    [_lock unlock];

    __NSCFURLSessionDownloadTask *task = [[__NSCFURLSessionDownloadTask alloc] _initWithSession:self request:request identifier:ident completionHandler:completionHandler];

    [_lock lock];
    [_tasks addObject:task];
    [_lock unlock];
    return [task autorelease];
}

- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request
{
    return [self downloadTaskWithRequest:request completionHandler:nil];
}

- (NSURLSessionDownloadTask *)downloadTaskWithURL:(NSURL *)url completionHandler:(DownloadTaskCompletionHandler)completionHandler
{
    return [self downloadTaskWithRequest:[NSURLRequest requestWithURL:url] completionHandler:completionHandler];
}

- (NSURLSessionDownloadTask *)downloadTaskWithURL:(NSURL *)url
{
    return [self downloadTaskWithURL:url completionHandler:nil];
}

- (NSURLSessionDownloadTask *)downloadTaskWithResumeData:(NSData *)resumeData completionHandler:(DownloadTaskCompletionHandler)completionHandler
{
    return [self downloadTaskWithRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"about:blank"]] completionHandler:completionHandler];
}

- (NSURLSessionDownloadTask *)downloadTaskWithResumeData:(NSData *)resumeData
{
    return [self downloadTaskWithResumeData:resumeData completionHandler:nil];
}

- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL completionHandler:(DataTaskCompletionHandler)completionHandler
{
    return [self uploadTaskWithRequest:request fromData:[NSData dataWithContentsOfURL:fileURL] completionHandler:completionHandler];
}

- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromFile:(NSURL *)fileURL
{
    return [self uploadTaskWithRequest:request fromFile:fileURL completionHandler:nil];
}

// The upload body replaces the request's.
- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData completionHandler:(DataTaskCompletionHandler)completionHandler
{
    NSMutableURLRequest *upload = [[request mutableCopy] autorelease];
    [upload setHTTPBody:bodyData];
    return (NSURLSessionUploadTask *)[self dataTaskWithRequest:upload completionHandler:completionHandler];
}

- (NSURLSessionUploadTask *)uploadTaskWithRequest:(NSURLRequest *)request fromData:(NSData *)bodyData
{
    return [self uploadTaskWithRequest:request fromData:bodyData completionHandler:nil];
}

- (NSURLSessionUploadTask *)uploadTaskWithStreamedRequest:(NSURLRequest *)request
{
    return (NSURLSessionUploadTask *)[self dataTaskWithRequest:request completionHandler:nil];
}

- (void)getTasksWithCompletionHandler:(void (^)(NSArray *dataTasks, NSArray *uploadTasks, NSArray *downloadTasks))completionHandler
{
    NSMutableArray *dataTasks = [NSMutableArray array];
    [_lock lock];
    for (NSURLSessionTask *task in _tasks)
    {
        if ([task state] != NSURLSessionTaskStateCompleted)
            [dataTasks addObject:task];
    }
    [_lock unlock];
    [self _addDelegateBlock:^{
        completionHandler(dataTasks, [NSArray array], [NSArray array]);
    }];
}

- (void)getAllTasksWithCompletionHandler:(void (^)(NSArray *tasks))completionHandler
{
    NSMutableArray *tasks = [NSMutableArray array];
    [_lock lock];
    for (NSURLSessionTask *task in _tasks)
    {
        if ([task state] != NSURLSessionTaskStateCompleted)
            [tasks addObject:task];
    }
    [_lock unlock];
    [self _addDelegateBlock:^{
        completionHandler(tasks);
    }];
}

- (void)_getAllTasksWithCompletionHandler:(void (^)(NSArray *tasks))completionHandler
{
    [self getAllTasksWithCompletionHandler:completionHandler];
}

// Runs the completion handler of flush and reset. Observed on macOS 26.7.3 and 10.14.4 (black-box probe,
// tests/nsurlsession-reset-flush.m): the handler is called asynchronously on a queue of the session's own, not on
// the delegate queue, and a nil handler is accepted.
static void deliverFlushCompletion(void (^completionHandler)(void))
{
    if (completionHandler == nil)
        return;
    static dispatch_once_t once;
    static dispatch_queue_t queue;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("org.darlinghq.NSURLSession.work", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_async(queue, completionHandler);
}

// Observed on macOS 26.7.3 and 10.14.4: a request sent after a flush or a reset keeps using the session's idle
// connection (the documentation says later requests use a new one, but the observation is what applications see).
// The cookie store already writes through to disk on every change, the credential store has no disk file, and the
// cache has no separate transient part, so there is nothing else to flush.
- (void)flushWithCompletionHandler:(void (^)(void))completionHandler
{
    deliverFlushCompletion(completionHandler);
}

// Documented: empties all cookies, caches and credential stores and flushes. Only the stores of this session's
// configuration are emptied. Downloads are written to disk as they arrive, so there is nothing to flush for them.
- (void)resetWithCompletionHandler:(void (^)(void))completionHandler
{
    NSHTTPCookieStorage *cookies = [_configuration HTTPCookieStorage];
    [cookies removeCookiesSinceDate:[NSDate distantPast]];

    NSURLCredentialStorage *credentials = [_configuration URLCredentialStorage];
    NSDictionary *all = [credentials allCredentials];
    for (NSURLProtectionSpace *space in all)
    {
        for (NSURLCredential *credential in [[all objectForKey:space] allValues])
            [credentials removeCredential:credential forProtectionSpace:space];
    }

    [[_configuration URLCache] removeAllCachedResponses];
    [self flushWithCompletionHandler:completionHandler];
}

// Returns YES if the caller must deliver the invalidation.
- (BOOL)_invalidateLocked
{
    if (_invalid)
        return NO;
    _invalid = YES;
    return [_tasks count] == 0;
}

- (void)_deliverInvalidation
{
    [self _addDelegateBlock:^{
        id delegate = [self _delegateRespondingTo:@selector(URLSession:didBecomeInvalidWithError:)];
        [delegate URLSession:self didBecomeInvalidWithError:nil];
        [_lock lock];
        id old = _delegate;
        _delegate = nil;
        [_lock unlock];
        [old release];
    }];
}

- (void)finishTasksAndInvalidate
{
    if (_isSharedSession)
        return;
    [_lock lock];
    BOOL deliver = [self _invalidateLocked];
    [_lock unlock];
    if (deliver)
        [self _deliverInvalidation];
}

- (void)invalidateAndCancel
{
    if (_isSharedSession)
        return;
    [_lock lock];
    BOOL deliver = [self _invalidateLocked];
    NSArray *tasks = [_tasks allObjects];
    [_lock unlock];
    for (NSURLSessionTask *task in tasks)
        [task cancel];
    if (deliver)
        [self _deliverInvalidation];
}

// Called on the delegate queue after the task's last callback.
- (void)_taskDidFinish:(NSURLSessionTask *)task
{
    [_lock lock];
    [_tasks removeObject:task];
    BOOL deliver = _invalid && [_tasks count] == 0;
    [_lock unlock];
    if (deliver)
        [self _deliverInvalidation];
}

@end

NSString *_NSURLSessionDefaultUserAgent(void)
{
    static NSString *agent = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *name = [[NSProcessInfo processInfo] processName];
        NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (version == nil)
            version = @"(unknown version)";
        int32_t cfnetwork = NSVersionOfRunTimeLibrary("CFNetwork");
        struct utsname host;
        uname(&host);
        agent = [[NSString alloc] initWithFormat:@"%@/%@ CFNetwork/%d.%d.%d Darwin/%s", name, version,
                 cfnetwork >> 16, (cfnetwork >> 8) & 0xff, cfnetwork & 0xff, host.release];
    });
    return agent;
}


NSHTTPCookieStorage *_NSURLSessionCookieStorageForRequest(NSURLSessionConfiguration *configuration, NSURLRequest *request)
{
    if (![configuration HTTPShouldSetCookies] || ![request HTTPShouldHandleCookies])
        return nil;
    return [configuration HTTPCookieStorage];
}

BOOL _NSURLSessionHasCookieHeader(NSURLSessionConfiguration *configuration, NSURLRequest *request)
{
    NSDictionary *sources[2] = { [request allHTTPHeaderFields], [configuration HTTPAdditionalHeaders] };
    for (int i = 0; i < 2; i++)
    {
        for (NSString *name in sources[i])
        {
            if ([name caseInsensitiveCompare:@"Cookie"] == NSOrderedSame)
                return YES;
        }
    }
    return NO;
}

// The storage's -getCookiesForTask:completionHandler: may answer later and on any thread;
// block runs on that thread, so a caller moves it to its own.
void _NSURLSessionGetCookieHeader(NSHTTPCookieStorage *storage, NSURLSessionTask *task, void (^block)(NSString *header))
{
    void (^copy)(NSString *) = [block copy];
    [storage getCookiesForTask:task completionHandler:^(NSArray *cookies) {
        NSString *header = [[NSHTTPCookie requestHeaderFieldsWithCookies:cookies ? cookies : @[]] objectForKey:@"Cookie"];
        copy(header);
        [copy release];
    }];
}

void _NSURLSessionStoreResponseCookies(NSHTTPCookieStorage *storage, NSURLSessionTask *task, NSHTTPURLResponse *response)
{
    if (storage == nil)
        return;
    NSArray *cookies = [NSHTTPCookie cookiesWithResponseHeaderFields:[response allHeaderFields] forURL:[[task currentRequest] URL]];
    if ([cookies count] != 0)
        [storage storeCookies:cookies forTask:task];
}

static BOOL isRedirectStatus(NSInteger status)
{
    return status == 301 || status == 302 || status == 303 || status == 307 || status == 308;
}

// CR or LF would let a field add header lines or split the request.
static BOOL isValidHeaderField(NSString *name, NSString *value)
{
    static NSCharacterSet *badNameCharacters, *badValueCharacters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        badNameCharacters = [[NSCharacterSet characterSetWithCharactersInString:@"\r\n: \t"] retain];
        badValueCharacters = [[NSCharacterSet characterSetWithCharactersInString:@"\r\n"] retain];
    });
    return [name length] != 0 &&
        [name rangeOfCharacterFromSet:badNameCharacters].location == NSNotFound &&
        [value rangeOfCharacterFromSet:badValueCharacters].location == NSNotFound;
}

static NSInteger effectivePort(NSURL *url)
{
    if ([url port] != nil)
        return [[url port] integerValue];
    return [[[url scheme] lowercaseString] isEqualToString:@"https"] ? 443 : 80;
}

static BOOL isSameOrigin(NSURL *a, NSURL *b)
{
    if ([a host] == nil || [b host] == nil)
        return NO;
    return [[a scheme] caseInsensitiveCompare:[b scheme]] == NSOrderedSame &&
        [[a host] caseInsensitiveCompare:[b host]] == NSOrderedSame &&
        effectivePort(a) == effectivePort(b);
}

@implementation __NSCFURLSessionDataTask

- (id)_initWithSession:(__NSCFURLSession *)session request:(NSURLRequest *)request identifier:(NSUInteger)identifier completionHandler:(DataTaskCompletionHandler)completionHandler
{
    self = [super init];
    if (self)
    {
        _session = [session retain];
        _taskIdentifier = identifier;
        _originalRequest = [request copy];
        _currentRequest = [_originalRequest retain];
        _completionHandler = [completionHandler copy];
        _state = NSURLSessionTaskStateSuspended;
        _suspendCount = 1;
        _priority = NSURLSessionTaskPriorityDefault;
        _countOfBytesExpectedToSend = [[request HTTPBody] length];
        _settings = [[_NSURLSessionTaskSettings alloc] init];
        _queue = dispatch_queue_create("com.apple.NSURLSession-task", DISPATCH_QUEUE_SERIAL);
        _heldEvents = [[NSMutableArray alloc] init];
    }
    return self;
}

- (_NSURLSessionTaskSettings *)_settings
{
    return _settings;
}

// The session's configuration, or the one adopted for this task alone.
- (NSURLSessionConfiguration *)_configuration
{
    NSURLSessionConfiguration *configuration = [_settings effectiveConfiguration];
    return configuration != nil ? configuration : [_session _configurationNoCopy];
}

- (void)dealloc
{
    [_session release];
    [_originalRequest release];
    [_currentRequest release];
    [_response release];
    [_taskDescription release];
    [_error release];
    [_completionHandler release];
    [_transfer release];
    [_heldEvents release];
    if (_timer != NULL)
        dispatch_release(_timer);
    dispatch_release(_queue);
    [_receivedData release];
    [_bodyObserver release];
    [_redirectBody release];
    [_redirectRequest release];
    [_redirectResponse release];
    [_delegate release];
    [_settings release];
    [super dealloc];
}

- (NSUInteger)taskIdentifier
{
    return _taskIdentifier;
}

- (NSURLRequest *)originalRequest
{
    return _originalRequest;
}

#define LOCKED_GETTER(type, name, ivar) \
- (type)name \
{ \
    @synchronized(self) { return ivar; } \
}

#define LOCKED_OBJECT_GETTER(type, name, ivar) \
- (type)name \
{ \
    @synchronized(self) { return [[ivar retain] autorelease]; } \
}

LOCKED_OBJECT_GETTER(NSURLRequest *, currentRequest, _currentRequest)
LOCKED_OBJECT_GETTER(NSURLResponse *, response, _response)
LOCKED_OBJECT_GETTER(NSError *, error, _error)
LOCKED_OBJECT_GETTER(NSString *, taskDescription, _taskDescription)
LOCKED_GETTER(NSURLSessionTaskState, state, _state)
LOCKED_GETTER(int64_t, countOfBytesReceived, _countOfBytesReceived)
LOCKED_GETTER(int64_t, countOfBytesSent, _countOfBytesSent)
LOCKED_GETTER(int64_t, countOfBytesExpectedToSend, _countOfBytesExpectedToSend)
LOCKED_GETTER(int64_t, countOfBytesExpectedToReceive, _countOfBytesExpectedToReceive)

- (void)setTaskDescription:(NSString *)taskDescription
{
    NSString *copy = [taskDescription copy];
    @synchronized(self)
    {
        [_taskDescription release];
        _taskDescription = copy;
    }
}

LOCKED_GETTER(float, priority, _priority)

- (void)setPriority:(float)priority
{
    if (!acceptsTaskPriority(priority))
        return;
    @synchronized(self)
    {
        _priority = priority;
    }
}

LOCKED_OBJECT_GETTER(id <NSURLSessionTaskDelegate>, delegate, _delegate)

- (void)setDelegate:(id <NSURLSessionTaskDelegate>)delegate
{
    id old;
    [delegate retain];
    @synchronized(self)
    {
        old = _delegate;
        _delegate = delegate;
    }
    [old release];
}

- (NSDictionary *)_failingURLInfo
{
    NSURL *url = [[self currentRequest] URL];
    if (url == nil)
        return @{};
    return @{ NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: [url absoluteString] };
}

- (NSError *)_errorWithCode:(NSInteger)code description:(NSString *)description
{
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithDictionary:[self _failingURLInfo]];
    if (description != nil)
        [info setObject:description forKey:NSLocalizedDescriptionKey];
    return [NSError errorWithDomain:NSURLErrorDomain code:code userInfo:info];
}

// A transfer's error, with the failing URL as the task reports it.
- (NSError *)_taskErrorForTransferError:(NSError *)error
{
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithDictionary:[self _failingURLInfo]];
    [info addEntriesFromDictionary:[error userInfo]];
    return [NSError errorWithDomain:[error domain] code:[error code] userInfo:info];
}

- (BOOL)_isSuspended
{
    @synchronized(self)
    {
        return _suspendCount > 0;
    }
}

- (void)resume
{
    BOOL start;
    @synchronized(self)
    {
        if (_state == NSURLSessionTaskStateCompleted || _state == NSURLSessionTaskStateCanceling || _suspendCount == 0)
            return;
        if (--_suspendCount > 0)
            return;
        _state = NSURLSessionTaskStateRunning;
        start = !_started;
        _started = YES;
        if (start)
            _startTime = CFAbsoluteTimeGetCurrent();
    }
    dispatch_async(_queue, ^{
        if (start)
        {
            [self _startTransferWithRequest:_currentRequest];
            return;
        }
        _idleDeadline = CFAbsoluteTimeGetCurrent() + [self _idleTimeoutForRequest:_currentRequest];
        [self _updateTransferPause];
        [self _replayHeldEvents];
        [self _armTimer];
    });
}

- (void)suspend
{
    BOOL started;
    @synchronized(self)
    {
        if (_state == NSURLSessionTaskStateCompleted || _state == NSURLSessionTaskStateCanceling)
            return;
        if (++_suspendCount > 1)
            return;
        _state = NSURLSessionTaskStateSuspended;
        started = _started;
    }
    if (started)
    {
        dispatch_async(_queue, ^{
            [self _updateTransferPause];
        });
    }
}

- (void)cancel
{
    @synchronized(self)
    {
        if (_state == NSURLSessionTaskStateCompleted || _state == NSURLSessionTaskStateCanceling)
            return;
        _state = NSURLSessionTaskStateCanceling;
    }
    NSError *error = [self _errorWithCode:NSURLErrorCancelled description:@"cancelled"];
    dispatch_async(_queue, ^{
        [self _finishWithError:error];
    });
}

// The methods below run on _queue.

- (void)_updateTransferPause
{
    [_transfer setSuspended:[self _isSuspended] || _awaitingDisposition];
}

// Transfer events wait, in order, while the task is suspended or the delegate
// has not yet decided what to do with the response.
- (void)_handleEvent:(void (^)(void))event
{
    if (_finished)
        return;
    if ([self _isSuspended] || _awaitingDisposition || [_heldEvents count] != 0)
    {
        void (^copy)(void) = [event copy];
        [_heldEvents addObject:copy];
        [copy release];
        return;
    }
    event();
}

- (void)_replayHeldEvents
{
    while ([_heldEvents count] != 0 && !_finished && ![self _isSuspended] && !_awaitingDisposition)
    {
        void (^event)(void) = [[[_heldEvents objectAtIndex:0] retain] autorelease];
        [_heldEvents removeObjectAtIndex:0];
        event();
    }
}

- (void)_setCurrentRequest:(NSURLRequest *)request
{
    @synchronized(self)
    {
        if (request != _currentRequest)
        {
            [_currentRequest release];
            _currentRequest = [request copy];
        }
    }
}

- (NSTimeInterval)_idleTimeoutForRequest:(NSURLRequest *)request
{
    // NSURLRequest cannot tell whether its timeout was set explicitly, so the
    // default value defers to the session configuration.
    NSTimeInterval timeout = [request timeoutInterval];
    if (timeout == [NSURLRequest defaultTimeoutInterval])
        timeout = [[self _configuration] timeoutIntervalForRequest];
    return timeout;
}

// What goes on the wire: the request's valid fields, then the session's
// additional ones it does not override, the cookies of the session's storage
// and a default User-Agent. The session handles cookies itself, so the
// transfer's request does not.
- (NSURLRequest *)_transferRequestForRequest:(NSURLRequest *)request cookieHeader:(NSString *)cookieHeader
{
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    NSMutableSet *lowercaseNames = [NSMutableSet set];
    NSDictionary *sources[2] = { [request allHTTPHeaderFields], [[self _configuration] HTTPAdditionalHeaders] };
    for (int i = 0; i < 2; i++)
    {
        for (NSString *name in sources[i])
        {
            if (!isValidHeaderField(name, [sources[i] objectForKey:name]))
                continue;
            NSString *lowercase = [name lowercaseString];
            if ([lowercaseNames containsObject:lowercase])
                continue;
            [lowercaseNames addObject:lowercase];
            [headers setObject:[sources[i] objectForKey:name] forKey:name];
        }
    }
    if ([cookieHeader length] != 0 && ![lowercaseNames containsObject:@"cookie"])
        [headers setObject:cookieHeader forKey:@"Cookie"];
    if (![lowercaseNames containsObject:@"user-agent"])
        [headers setObject:_NSURLSessionDefaultUserAgent() forKey:@"User-Agent"];

    NSMutableURLRequest *sent = [[request mutableCopy] autorelease];
    [sent setAllHTTPHeaderFields:headers];
    [sent setHTTPShouldHandleCookies:NO];
    return sent;
}

- (void)_startTransferWithRequest:(NSURLRequest *)request
{
    if (_finished)
        return;
    [self _setCurrentRequest:request];

    NSURL *url = [request URL];
    NSString *scheme = [[url scheme] lowercaseString];
    if (!([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]))
    {
        [self _finishWithError:[self _errorWithCode:NSURLErrorUnsupportedURL description:@"unsupported URL"]];
        return;
    }
    if ([request HTTPBodyStream] != nil)
    {
        [self _finishWithError:[self _errorWithCode:NSURLErrorUnknown description:@"HTTPBodyStream request bodies are not supported yet"]];
        return;
    }

    NSHTTPCookieStorage *cookieStorage = _NSURLSessionCookieStorageForRequest([self _configuration], request);
    if (cookieStorage == nil || _NSURLSessionHasCookieHeader([self _configuration], request))
    {
        [self _openTransferWithRequest:request cookieHeader:nil];
        return;
    }
    _NSURLSessionGetCookieHeader(cookieStorage, self, ^(NSString *header) {
        NSString *copied = [header copy];
        dispatch_async(_queue, ^{
            [self _openTransferWithRequest:request cookieHeader:copied];
            [copied release];
        });
    });
}

- (void)_openTransferWithRequest:(NSURLRequest *)request cookieHeader:(NSString *)cookieHeader
{
    if (_finished)
        return;
    NSURL *url = [request URL];
    NSURLSessionConfiguration *configuration = [self _configuration];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_resourceDeadline == 0 && [configuration timeoutIntervalForResource] > 0)
        _resourceDeadline = now + [configuration timeoutIntervalForResource];
    if (_resourceDeadline != 0 && now >= _resourceDeadline)
    {
        [self _finishWithError:[self _errorWithCode:NSURLErrorTimedOut description:@"The resource timeout expired"]];
        return;
    }

    @synchronized(self)
    {
        _countOfBytesSent = 0;
        _countOfBytesExpectedToSend = [[request HTTPBody] length];
    }

    [_transfer release];
    _transfer = [[_NSURLSessionTransferClass(_settings) alloc] initWithRequest:[self _transferRequestForRequest:request cookieHeader:cookieHeader]
                                                                 configuration:configuration settings:_settings client:self];
    _idleDeadline = now + [self _idleTimeoutForRequest:request];
    [self _armTimer];
    [self _updateTransferPause];
    [_transfer start];
}

// One timer covers both limits. The request timeout counts time without
// transfer events, and stops while the task waits on the app.
- (void)_armTimer
{
    if (_finished)
        return;
    if (_timer == NULL)
    {
        _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        dispatch_source_set_event_handler(_timer, ^{
            [self _timerFired];
        });
        dispatch_resume(_timer);
    }

    CFAbsoluteTime deadline = _resourceDeadline;
    BOOL idleCounts = [self _idleTimeoutForRequest:_currentRequest] > 0 && ![self _isSuspended] && !_awaitingDisposition;
    if (idleCounts && (deadline == 0 || _idleDeadline < deadline))
        deadline = _idleDeadline;
    if (deadline == 0)
    {
        dispatch_source_set_timer(_timer, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
        return;
    }
    CFTimeInterval delay = deadline - CFAbsoluteTimeGetCurrent();
    dispatch_time_t start = dispatch_time(DISPATCH_TIME_NOW, delay > 0 ? (int64_t)(delay * NSEC_PER_SEC) : 0);
    dispatch_source_set_timer(_timer, start, DISPATCH_TIME_FOREVER, NSEC_PER_SEC / 100);
}

- (void)_timerFired
{
    if (_finished)
        return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (_resourceDeadline != 0 && now >= _resourceDeadline)
    {
        [self _finishWithError:[self _errorWithCode:NSURLErrorTimedOut description:@"The resource timeout expired"]];
        return;
    }
    BOOL idleCounts = [self _idleTimeoutForRequest:_currentRequest] > 0 && ![self _isSuspended] && !_awaitingDisposition;
    if (idleCounts && now >= _idleDeadline)
    {
        [self _finishWithError:[self _errorWithCode:NSURLErrorTimedOut description:@"The request timed out."]];
        return;
    }
    [self _armTimer];
}

// Runs fn on _queue for events of the current transfer only.
- (void)_fromTransfer:(id)transfer perform:(void (^)(void))fn
{
    dispatch_async(_queue, ^{
        if (transfer != _transfer || _finished)
            return;
        _idleDeadline = CFAbsoluteTimeGetCurrent() + [self _idleTimeoutForRequest:_currentRequest];
        [self _handleEvent:fn];
    });
}

- (void)_transfer:(id)transfer didReceiveResponse:(NSHTTPURLResponse *)response
{
    [self _fromTransfer:transfer perform:^{
        [self _receivedResponse:response];
    }];
}

- (void)_transfer:(id)transfer didReceiveData:(NSData *)data
{
    [self _fromTransfer:transfer perform:^{
        [self _receivedData:data];
    }];
}

- (void)_transfer:(id)transfer didSendBodyBytes:(int64_t)totalBytesSent
{
    [self _fromTransfer:transfer perform:^{
        [self _uploadedBytes:totalBytesSent];
    }];
}

- (void)_transfer:(id)transfer didCompleteWithError:(NSError *)error
{
    [self _fromTransfer:transfer perform:^{
        [_transfer release];
        _transfer = nil;
        [self _transferDoneWithError:error];
    }];
}

- (NSURLRequest *)_redirectRequestForResponse:(NSHTTPURLResponse *)response
{
    NSInteger status = [response statusCode];
    if (!isRedirectStatus(status))
        return nil;
    NSString *location = [[response allHeaderFields] objectForKey:@"Location"];
    if (location == nil)
        return nil;
    NSURL *target = [[NSURL URLWithString:location relativeToURL:[_currentRequest URL]] absoluteURL];
    if (target == nil)
        return nil;

    NSMutableURLRequest *request = [[_currentRequest mutableCopy] autorelease];
    [request setURL:target];
    NSMutableSet *dropped = [NSMutableSet set];
    if (!isSameOrigin([_currentRequest URL], target))
        [dropped addObjectsFromArray:@[ @"authorization", @"cookie" ]];
    NSString *method = [[request HTTPMethod] uppercaseString];
    if ((status == 303 && ![method isEqualToString:@"HEAD"]) ||
        ((status == 301 || status == 302) && [method isEqualToString:@"POST"]))
    {
        [request setHTTPMethod:@"GET"];
        [request setHTTPBody:nil];
        [dropped addObjectsFromArray:@[ @"content-type", @"content-length", @"transfer-encoding" ]];
    }
    if ([dropped count] != 0)
    {
        NSMutableDictionary *headers = [NSMutableDictionary dictionary];
        NSDictionary *current = [request allHTTPHeaderFields];
        for (NSString *name in current)
        {
            if (![dropped containsObject:[name lowercaseString]])
                [headers setObject:[current objectForKey:name] forKey:name];
        }
        [request setAllHTTPHeaderFields:headers];
    }
    return request;
}

- (void)_receivedResponse:(NSHTTPURLResponse *)response
{
    // the cookies of every response, redirects included
    _NSURLSessionStoreResponseCookies(_NSURLSessionCookieStorageForRequest([self _configuration], _currentRequest), self, response);

    NSURLRequest *redirect = [self _redirectRequestForResponse:response];
    if (redirect != nil)
    {
        _redirectRequest = [redirect retain];
        _redirectResponse = [response retain];
        // Kept in case the delegate declines the redirect.
        if ([_session _delegateForTask:self respondingTo:@selector(URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:)] != nil)
            _redirectBody = [[NSMutableData alloc] init];
        return;
    }
    [self _deliverResponse:response];
}

- (void)_deliverResponse:(NSURLResponse *)response
{
    @synchronized(self)
    {
        [_response release];
        _response = [response retain];
        _countOfBytesExpectedToReceive = [response expectedContentLength];
    }
    if (_completionHandler != nil)
        return;
    id delegate = [_session _delegateForTask:self respondingTo:@selector(URLSession:dataTask:didReceiveResponse:completionHandler:)];
    if (delegate == nil)
        return;

    _awaitingDisposition = YES;
    [self _updateTransferPause];
    [_session _addDelegateBlock:^{
        [delegate URLSession:_session dataTask:self didReceiveResponse:response completionHandler:^(NSURLSessionResponseDisposition disposition) {
            dispatch_async(_queue, ^{
                [self _applyDisposition:disposition];
            });
        }];
    }];
}

- (void)_applyDisposition:(NSURLSessionResponseDisposition)disposition
{
    if (_finished || !_awaitingDisposition)
        return;
    _awaitingDisposition = NO;

    if (disposition == NSURLSessionResponseAllow)
    {
        _idleDeadline = CFAbsoluteTimeGetCurrent() + [self _idleTimeoutForRequest:_currentRequest];
        [self _updateTransferPause];
        [self _replayHeldEvents];
        [self _armTimer];
        return;
    }

    @synchronized(self)
    {
        _state = NSURLSessionTaskStateCanceling;
    }
    if (disposition == NSURLSessionResponseCancel)
        [self _finishWithError:[self _errorWithCode:NSURLErrorCancelled description:@"cancelled"]];
    else
        [self _finishWithError:[self _errorWithCode:NSURLErrorUnknown description:[NSString stringWithFormat:@"response disposition %ld is not supported yet", (long)disposition]]];
}

// May run on any thread.
- (void)_setBodyObserver:(void (^)(int64_t received, int64_t expected))observer
{
    void (^old)(int64_t, int64_t);
    void (^newCopy)(int64_t, int64_t) = [observer copy];
    @synchronized(self)
    {
        old = _bodyObserver;
        _bodyObserver = newCopy;
    }
    [old release];
}

- (void)_deliverData:(NSData *)data
{
    int64_t received, expected;
    void (^observer)(int64_t, int64_t) = nil;
    @synchronized(self)
    {
        _countOfBytesReceived += [data length];
        received = _countOfBytesReceived;
        expected = _countOfBytesExpectedToReceive;
        observer = [_bodyObserver retain];
    }
    if (observer != nil)
    {
        observer(received, expected);
        [observer release];
    }
    if (_completionHandler != nil)
    {
        if (_receivedData == nil)
            _receivedData = [[NSMutableData alloc] init];
        [_receivedData appendData:data];
        return;
    }
    id delegate = [_session _delegateForTask:self respondingTo:@selector(URLSession:dataTask:didReceiveData:)];
    if (delegate != nil)
    {
        [_session _addDelegateBlock:^{
            [delegate URLSession:_session dataTask:self didReceiveData:data];
        }];
    }
}

- (void)_receivedData:(NSData *)data
{
    if (_redirectRequest != nil)
    {
        [_redirectBody appendData:data];
        return;
    }
    [self _deliverData:data];
}

- (void)_uploadedBytes:(int64_t)uploaded
{
    int64_t sent, expected, delta;
    @synchronized(self)
    {
        delta = uploaded - _countOfBytesSent;
        if (delta <= 0)
            return;
        _countOfBytesSent = uploaded;
        sent = _countOfBytesSent;
        expected = _countOfBytesExpectedToSend;
    }
    id delegate = [_session _delegateForTask:self respondingTo:@selector(URLSession:task:didSendBodyData:totalBytesSent:totalBytesExpectedToSend:)];
    if (delegate == nil)
        return;
    [_session _addDelegateBlock:^{
        [delegate URLSession:_session task:self didSendBodyData:delta totalBytesSent:sent totalBytesExpectedToSend:expected];
    }];
}

- (void)_transferDoneWithError:(NSError *)error
{
    if (error != nil)
    {
        [self _finishWithError:[self _taskErrorForTransferError:error]];
        return;
    }
    if (_redirectRequest != nil)
    {
        [self _followRedirect];
        return;
    }
    [self _finishWithError:nil];
}

- (void)_followRedirect
{
    NSURLRequest *request = [_redirectRequest autorelease];
    NSHTTPURLResponse *response = [_redirectResponse autorelease];
    _redirectRequest = nil;
    _redirectResponse = nil;

    if (++_redirectCount > kMaximumRedirects)
    {
        [self _finishWithError:[self _errorWithCode:NSURLErrorHTTPTooManyRedirects description:@"too many HTTP redirects"]];
        return;
    }

    id delegate = [_session _delegateForTask:self respondingTo:@selector(URLSession:task:willPerformHTTPRedirection:newRequest:completionHandler:)];
    if (delegate == nil)
    {
        [self _redirectDecided:request response:response];
        return;
    }
    [_session _addDelegateBlock:^{
        [delegate URLSession:_session task:self willPerformHTTPRedirection:response newRequest:request completionHandler:^(NSURLRequest *chosen) {
            NSURLRequest *copy = [chosen copy];
            dispatch_async(_queue, ^{
                [self _redirectDecided:copy response:response];
            });
            [copy release];
        }];
    }];
}

- (void)_redirectDecided:(NSURLRequest *)request response:(NSHTTPURLResponse *)response
{
    if (_finished)
        return;
    NSData *body = [_redirectBody autorelease];
    _redirectBody = nil;
    if (request != nil)
    {
        [self _startTransferWithRequest:request];
        return;
    }

    // Declined: the redirect response and its body become the result, after
    // the delegate allows the response.
    [self _deliverResponse:response];
    [self _handleEvent:^{
        if ([body length] != 0)
            [self _deliverData:body];
        [self _finishWithError:nil];
    }];
}

- (void)_finishWithError:(NSError *)error
{
    @synchronized(self)
    {
        if (_finished)
            return;
        _finished = YES;
        _state = NSURLSessionTaskStateCompleted;
        [_error release];
        _error = [error copy];
    }
    [_transfer cancel];
    [_transfer release];
    _transfer = nil;
    [_heldEvents removeAllObjects];
    if (_timer != NULL)
    {
        // Its handler holds this task.
        dispatch_source_cancel(_timer);
        dispatch_release(_timer);
        _timer = NULL;
    }

    NSData *data = nil;
    if (error == nil)
        data = _receivedData != nil ? [[_receivedData copy] autorelease] : [NSData data];
    NSURLResponse *response = [self response];
    __NSCFURLSession *session = _session;
    NSURLSessionTaskMetrics *metrics = _metricsReportedByOwner ? nil : [self _metrics];
    [session _addDelegateBlock:^{
        [self retain];
        if (metrics != nil)
            deliverMetrics(session, self, metrics);
        if (_completionHandler != nil)
        {
            void (^handler)(NSData *data, NSURLResponse *response, NSError *error) = [[_completionHandler retain] autorelease];
            [_completionHandler release];
            _completionHandler = nil;
            handler(data, response, error);
        }
        else
        {
            id delegate = [session _delegateForTask:self respondingTo:@selector(URLSession:task:didCompleteWithError:)];
            [delegate URLSession:session task:self didCompleteWithError:error];
        }
        [self setDelegate:nil];
        [session _taskDidFinish:self];
        [self autorelease];
    }];
}

- (NSURLSessionTaskMetrics *)_incompleteTaskMetrics
{
    return [self _metrics];
}

- (NSURLSessionTaskMetrics *)_metrics
{
    CFAbsoluteTime start, end = CFAbsoluteTimeGetCurrent();
    NSUInteger redirects;
    @synchronized(self)
    {
        start = _started ? _startTime : end;
        redirects = _redirectCount;
    }
    NSDateInterval *interval = [[[NSDateInterval alloc] initWithStartDate:[NSDate dateWithTimeIntervalSinceReferenceDate:start]
                                                                   endDate:[NSDate dateWithTimeIntervalSinceReferenceDate:end]] autorelease];
    return [[[NSURLSessionTaskMetrics alloc] _initWithTaskInterval:interval redirectCount:redirects] autorelease];
}

- (void)_setMetricsReportedByOwner
{
    _metricsReportedByOwner = YES;
}

@end

@implementation __NSCFURLSessionDownloadTask

- (id)_initWithSession:(__NSCFURLSession *)session request:(NSURLRequest *)request identifier:(NSUInteger)identifier completionHandler:(DownloadTaskCompletionHandler)completionHandler
{
    self = [super init];
    if (self) {
        _session = session;
        _originalRequest = [request copy];
        _currentRequest = [request copy];
        _taskIdentifier = identifier;
        _completionHandler = [completionHandler copy];
        _state = NSURLSessionTaskStateSuspended;
        _priority = NSURLSessionTaskPriorityDefault;
        _settings = [[_NSURLSessionTaskSettings alloc] init];

        [self retain];
        _innerTask = [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            [self _handleInnerCompletionWithData:data response:response error:error];
            [self autorelease];
        }] retain];
        [(__NSCFURLSessionDataTask *)_innerTask _setMetricsReportedByOwner];
        /* The delegate hears how far the download is; at most ten times a second, and
           always the last piece. */
        if (_completionHandler == nil) {
            __block int64_t reported = 0;
            __block CFAbsoluteTime reportedAt = 0;
            [(__NSCFURLSessionDataTask *)_innerTask _setBodyObserver:^(int64_t received, int64_t expected) {
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (received != expected && now - reportedAt < 0.1)
                    return;
                id delegate = [session _delegateForTask:self respondingTo:@selector(URLSession:downloadTask:didWriteData:totalBytesWritten:totalBytesExpectedToWrite:)];
                if (delegate == nil)
                    return;
                int64_t written = received - reported;
                reported = received;
                reportedAt = now;
                [session _addDelegateBlock:^{
                    [delegate URLSession:session downloadTask:self didWriteData:written totalBytesWritten:received
                        totalBytesExpectedToWrite:expected >= 0 ? expected : NSURLSessionTransferSizeUnknown];
                }];
            }];
        }
    }
    return self;
}

- (void)_handleInnerCompletionWithData:(NSData *)data response:(NSURLResponse *)response error:(NSError *)error
{
    /* It holds this task: let go of it. */
    [(__NSCFURLSessionDataTask *)_innerTask _setBodyObserver:nil];
    _response = [response retain];
    _error = [error retain];
    _state = NSURLSessionTaskStateCompleted;

    NSURL *tempURL = nil;
    if (error == nil && data != nil) {
        NSString *guid = [[NSProcessInfo processInfo] globallyUniqueString];
        NSString *tempDir = NSTemporaryDirectory();
        if (tempDir == nil)
            tempDir = @"/tmp";
        NSString *tempPath = [tempDir stringByAppendingPathComponent:guid];
        if ([data writeToFile:tempPath atomically:YES]) {
            tempURL = [NSURL fileURLWithPath:tempPath];
        }
    }

    __NSCFURLSession *session = _session;
    deliverMetrics(session, self, [(__NSCFURLSessionDataTask *)_innerTask _metrics]);
    if (_completionHandler != nil) {
        DownloadTaskCompletionHandler handler = [[_completionHandler retain] autorelease];
        [_completionHandler release];
        _completionHandler = nil;
        handler(tempURL, response, error);
    } else {
        if (tempURL != nil) {
            id downloadDelegate = [session _delegateForTask:self respondingTo:@selector(URLSession:downloadTask:didFinishDownloadingToURL:)];
            if (downloadDelegate) {
                [downloadDelegate URLSession:session downloadTask:self didFinishDownloadingToURL:tempURL];
            }
        }
        id taskDelegate = [session _delegateForTask:self respondingTo:@selector(URLSession:task:didCompleteWithError:)];
        if (taskDelegate) {
            [taskDelegate URLSession:session task:self didCompleteWithError:error];
        }
    }
    [self setDelegate:nil];
    [session _taskDidFinish:self];
}

- (void)resume {
    _state = NSURLSessionTaskStateRunning;
    [_innerTask resume];
}

- (void)suspend {
    _state = NSURLSessionTaskStateSuspended;
    [_innerTask suspend];
}

- (void)cancel {
    _state = NSURLSessionTaskStateCanceling;
    [_innerTask cancel];
}

- (NSURLSessionTaskState)state {
    return _innerTask ? [_innerTask state] : _state;
}

- (NSURLResponse *)response {
    return _innerTask ? [_innerTask response] : _response;
}

- (NSURLRequest *)originalRequest {
    return _originalRequest;
}

- (NSURLRequest *)currentRequest {
    return _innerTask ? [_innerTask currentRequest] : _currentRequest;
}

- (NSUInteger)taskIdentifier {
    return _taskIdentifier;
}

- (NSString *)taskDescription {
    return _taskDescription;
}

- (void)setTaskDescription:(NSString *)desc {
    [_taskDescription release];
    _taskDescription = [desc copy];
}

- (float)priority {
    return _priority;
}

- (void)setPriority:(float)priority {
    if (acceptsTaskPriority(priority))
        _priority = priority;
}

- (id <NSURLSessionTaskDelegate>)delegate {
    @synchronized(self) {
        return [[_delegate retain] autorelease];
    }
}

- (void)setDelegate:(id <NSURLSessionTaskDelegate>)delegate {
    id old;
    [delegate retain];
    @synchronized(self) {
        old = _delegate;
        _delegate = delegate;
    }
    [old release];
}

- (int64_t)countOfBytesReceived {
    return _innerTask ? [_innerTask countOfBytesReceived] : _countOfBytesReceived;
}

- (int64_t)countOfBytesExpectedToReceive {
    return _innerTask ? [_innerTask countOfBytesExpectedToReceive] : _countOfBytesExpectedToReceive;
}

- (void)dealloc {
    [_originalRequest release];
    [_currentRequest release];
    [_response release];
    [_error release];
    [_innerTask release];
    [_completionHandler release];
    [_taskDescription release];
    [_delegate release];
    [_settings release];
    [super dealloc];
}

- (_NSURLSessionTaskSettings *)_settings
{
    return _settings;
}

- (NSURLSessionTaskMetrics *)_incompleteTaskMetrics
{
    return [(__NSCFURLSessionDataTask *)_innerTask _metrics];
}

@end
