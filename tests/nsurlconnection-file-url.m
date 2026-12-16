// Copyright (C) 2026 Lubos Dolezel
#import <Foundation/Foundation.h>

// file: URLs loaded through NSURLConnection (CFURLConnection underneath): the file's bytes, a
// plain NSURLResponse with the file's length and a MIME type from the extension, and the URL
// error codes for a missing file and a directory.
// Prints PASS/FAIL lines; the exit status is the number of failures.

static int failures;

static void expect(BOOL ok, NSString *what)
{
    printf("%s: %s\n", ok ? "PASS" : "FAIL", [what UTF8String]);
    if (!ok)
        failures++;
}

static NSData *load(NSURL *url, NSURLResponse **response, NSError **error)
{
    NSURLRequest *request = [NSURLRequest requestWithURL:url
                                             cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                         timeoutInterval:10];
    NSDate *start = [NSDate date];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSData *data = [NSURLConnection sendSynchronousRequest:request returningResponse:response error:error];
#pragma clang diagnostic pop
    expect(-[start timeIntervalSinceNow] < 5, [NSString stringWithFormat:@"%@ completes without waiting for a timeout", [url lastPathComponent]]);
    return data;
}

int main(void)
{
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                   [NSString stringWithFormat:@"nsurlconnection-file-url-%d", getpid()]];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];

        NSMutableData *bytes = [NSMutableData data];
        for (int i = 0; i < 5000; i++)
            [bytes appendBytes:&i length:1];
        NSString *textPath = [directory stringByAppendingPathComponent:@"body.txt"];
        [bytes writeToFile:textPath atomically:NO];

        NSURLResponse *response = nil;
        NSError *error = nil;
        NSData *data = load([NSURL fileURLWithPath:textPath], &response, &error);
        expect([data isEqualToData:bytes], @"the body is the file's bytes");
        expect(error == nil, @"no error");
        expect(response != nil && ![response isKindOfClass:[NSHTTPURLResponse class]], @"the response is a plain NSURLResponse");
        expect([response expectedContentLength] == 5000, @"the expected length is the file's size");
        expect([[response MIMEType] isEqualToString:@"text/plain"], @"a .txt file is text/plain");
        expect([[response URL] isEqual:[NSURL fileURLWithPath:textPath]], @"the response URL is the file URL");

        NSString *emptyPath = [directory stringByAppendingPathComponent:@"empty.html"];
        [[NSData data] writeToFile:emptyPath atomically:NO];
        response = nil;
        error = nil;
        data = load([NSURL fileURLWithPath:emptyPath], &response, &error);
        expect(data != nil && [data length] == 0 && error == nil, @"an empty file loads as no bytes");
        expect([[response MIMEType] isEqualToString:@"text/html"], @"a .html file is text/html");

        error = nil;
        data = load([NSURL fileURLWithPath:[directory stringByAppendingPathComponent:@"missing.txt"]], &response, &error);
        expect(data == nil && [[error domain] isEqualToString:NSURLErrorDomain] && [error code] == NSURLErrorFileDoesNotExist,
               [NSString stringWithFormat:@"a missing file fails with NSURLErrorFileDoesNotExist (got %ld)", (long)[error code]]);

        error = nil;
        data = load([NSURL fileURLWithPath:directory isDirectory:YES], &response, &error);
        expect(data == nil && [error code] == NSURLErrorFileIsDirectory,
               [NSString stringWithFormat:@"a directory fails with NSURLErrorFileIsDirectory (got %ld)", (long)[error code]]);

        [[NSFileManager defaultManager] removeItemAtPath:directory error:NULL];
    }
    return failures;
}
