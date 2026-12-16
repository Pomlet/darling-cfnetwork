// Copyright (C) 2026 Lubos Dolezel
#import <Foundation/Foundation.h>
#import <stdatomic.h>

// The first connections of a process, started from many threads at once with -[NSURLConnection
// start], all load their URL and the process keeps running. The connections are created on the
// main thread and scheduled in its run loop, which receives the delegate messages. The URL is
// /plain of tests/cfurlconnection-test-server.py.
// usage: nsurlconnection-concurrent-first-start HTTP_BASE   e.g. ... http://127.0.0.1:8770
// Prints PASS/FAIL; the exit status is 1 on failure.

static const int count = 32;

@interface Collector : NSObject <NSURLConnectionDataDelegate> {
@public
    NSMutableData *body;
    BOOL done;
}
@end

@implementation Collector
- (id)init
{
    self = [super init];
    body = [[NSMutableData alloc] init];
    return self;
}

- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    [body appendData:data];
}

- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    done = YES;
}

- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error
{
    done = YES;
}
@end

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: %s HTTP_BASE\n", argv[0]);
            return 2;
        }

        NSURL *url = [NSURL URLWithString:[@(argv[1]) stringByAppendingString:@"/plain"]];
        NSURLRequest *request = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                             timeoutInterval:30];
        NSMutableArray *collectors = [NSMutableArray array];
        NSMutableArray *connections = [NSMutableArray array];
        for (int i = 0; i < count; i++) {
            Collector *collector = [[Collector alloc] init];
            NSURLConnection *connection = [[NSURLConnection alloc] initWithRequest:request delegate:collector
                                                                  startImmediately:NO];
            [connection scheduleInRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
            [collectors addObject:collector];
            [connections addObject:connection];
        }

        static atomic_int ready, go;
        for (NSURLConnection *connection in connections) {
            [NSThread detachNewThreadWithBlock:^{
                atomic_fetch_add(&ready, 1);
                while (!atomic_load(&go))
                    ;
                [connection start];
            }];
        }
        while (atomic_load(&ready) < count)
            usleep(1000);
        atomic_store(&go, 1);

        NSData *expected = [@"plain body" dataUsingEncoding:NSUTF8StringEncoding];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];
        int loaded = 0;
        while (deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            int finished = 0;
            loaded = 0;
            for (Collector *collector in collectors) {
                finished += collector->done;
                loaded += collector->done && [collector->body isEqual:expected];
            }
            if (finished == count)
                break;
        }
        BOOL ok = loaded == count;
        printf("%s: %d of %d connections loaded the body\n", ok ? "PASS" : "FAIL", loaded, count);
        return !ok;
    }
}
