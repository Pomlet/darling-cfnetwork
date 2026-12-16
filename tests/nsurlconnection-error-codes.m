// Copyright (C) 2026 Lubos Dolezel
#import <Foundation/Foundation.h>

// NSURLConnection reports a failed load in NSURLErrorDomain with the code for the cause
// (NSURLError.h), like NSURLSession (tests/nsurlsession-error-codes.m): a refused connection is
// NSURLErrorCannotConnectToHost, whether the load is synchronous, delegate-driven or block-based.
// usage: nsurlconnection-error-codes [CLOSED_PORT_URL], by default http://127.0.0.1:1/

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static int failures;

static void expect(NSString *what, NSError *error)
{
    BOOL ok = [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCannotConnectToHost;
    printf("%s %s: %s %ld\n", ok ? "ok" : "FAIL", what.UTF8String, error.domain.UTF8String, (long)error.code);
    if (!ok)
        failures++;
}

@interface FailureDelegate : NSObject <NSURLConnectionDataDelegate> {
@public
    NSError *error;
    BOOL done;
}
@end

@implementation FailureDelegate
- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)e
{
    error = [e retain];
    done = YES;
}

- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    done = YES;
}
@end

int main(int argc, char **argv)
{
    @autoreleasepool {
        NSString *url = argc > 1 ? @(argv[1]) : @"http://127.0.0.1:1/";
        NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:url]
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];

        NSError *error = nil;
        NSURLResponse *response = nil;
        [NSURLConnection sendSynchronousRequest:request returningResponse:&response error:&error];
        expect(@"synchronous", error);

        FailureDelegate *delegate = [[FailureDelegate new] autorelease];
        [NSURLConnection connectionWithRequest:request delegate:delegate];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
        while (!delegate->done && deadline.timeIntervalSinceNow > 0)
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        expect(@"delegate", delegate->error);

        __block NSError *blockError = nil;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [NSURLConnection sendAsynchronousRequest:request queue:[[NSOperationQueue new] autorelease]
            completionHandler:^(NSURLResponse *r, NSData *d, NSError *e) {
                blockError = [e retain];
                dispatch_semaphore_signal(done);
            }];
        dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
        expect(@"completion handler", blockError);
    }
    printf(failures ? "FAILED (%d)\n" : "PASS\n", failures);
    return failures != 0;
}
