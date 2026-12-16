/* Darling, Andrew Hyatt, 2018 */

#import <Foundation/Foundation.h>

// Delegate methods of the documented protocol that our header lacks.
@interface NSObject (NSURLDownloadDelegateAuthentication)
- (BOOL)download:(NSURLDownload *)download canAuthenticateAgainstProtectionSpace:(NSURLProtectionSpace *)space;
- (BOOL)downloadShouldUseCredentialStorage:(NSURLDownload *)download;
@end

// Loads through an NSURLConnection scheduled like the download itself and forwards its
// callbacks to the download delegate, writing the body to the destination file.
@interface _NSURLDownloadLoader : NSObject
{
@public
    NSURLDownload *_download;
    id _delegate;
    NSURLRequest *_request;
    NSURLConnection *_connection;
    NSString *_destination;
    BOOL _allowOverwrite;
    BOOL _deletesFileUponFailure;
    BOOL _began;
    NSString *_path;
    NSFileHandle *_file;
}
@end

@implementation _NSURLDownloadLoader

- (void)dealloc
{
    [_delegate release];
    [_request release];
    [_connection release];
    [_destination release];
    [_path release];
    [_file release];
    [super dealloc];
}

- (void)_begin
{
    if (_began)
        return;

    _began = YES;
    if ([_delegate respondsToSelector:@selector(downloadDidBegin:)])
        [_delegate downloadDidBegin:_download];
}

// Ends the load; the delegate gets no further messages.
- (void)_stop
{
    [_connection cancel];
    [_connection release];
    _connection = nil;

    [_file closeFile];
    [_file release];
    _file = nil;

    [_delegate autorelease];
    _delegate = nil;
}

- (void)_removeFile
{
    if (_path && _deletesFileUponFailure)
        [[NSFileManager defaultManager] removeItemAtPath:_path error:NULL];
}

- (void)_failWithError:(NSError *)error
{
    id delegate = [[_delegate retain] autorelease];

    [self _stop];
    [self _removeFile];
    if ([delegate respondsToSelector:@selector(download:didFailWithError:)])
        [delegate download:_download didFailWithError:error];
}

- (NSString *)_availablePath:(NSString *)path
{
    NSFileManager *manager = [NSFileManager defaultManager];
    if (_allowOverwrite || ![manager fileExistsAtPath:path])
        return path;

    NSString *directory = [path stringByDeletingLastPathComponent];
    NSString *name = [[path lastPathComponent] stringByDeletingPathExtension];
    NSString *extension = [path pathExtension];
    for (NSUInteger n = 1;; n++)
    {
        NSString *candidate = [NSString stringWithFormat:@"%@-%lu", name, (unsigned long)n];
        if ([extension length])
            candidate = [candidate stringByAppendingPathExtension:extension];

        candidate = [directory stringByAppendingPathComponent:candidate];
        if (![manager fileExistsAtPath:candidate])
            return candidate;
    }
}

- (void)_createDestination:(NSURLResponse *)response
{
    if (!_destination && [_delegate respondsToSelector:@selector(download:decideDestinationWithSuggestedFilename:)])
        [_delegate download:_download decideDestinationWithSuggestedFilename:[response suggestedFilename]];
    if (!_connection)
        return;

    NSString *path = _destination ? [self _availablePath:_destination] : nil;
    if (!path || ![[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil])
    {
        NSDictionary *info = path ? @{ NSFilePathErrorKey: path } : nil;
        [self _failWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotCreateFile userInfo:info]];
        return;
    }

    _path = [path copy];
    _file = [[NSFileHandle fileHandleForWritingAtPath:path] retain];
    if ([_delegate respondsToSelector:@selector(download:didCreateDestination:)])
        [_delegate download:_download didCreateDestination:path];
}

- (NSURLRequest *)connection:(NSURLConnection *)connection willSendRequest:(NSURLRequest *)request redirectResponse:(NSURLResponse *)response
{
    [self _begin];
    if ([_delegate respondsToSelector:@selector(download:willSendRequest:redirectResponse:)])
        return [_delegate download:_download willSendRequest:request redirectResponse:response];

    return request;
}

- (BOOL)connection:(NSURLConnection *)connection canAuthenticateAgainstProtectionSpace:(NSURLProtectionSpace *)space
{
    if ([_delegate respondsToSelector:@selector(download:canAuthenticateAgainstProtectionSpace:)])
        return [_delegate download:_download canAuthenticateAgainstProtectionSpace:space];

    return NO;
}

- (void)connection:(NSURLConnection *)connection didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
{
    [self _begin];
    if ([_delegate respondsToSelector:@selector(download:didReceiveAuthenticationChallenge:)])
        [_delegate download:_download didReceiveAuthenticationChallenge:challenge];
    else
        [[challenge sender] continueWithoutCredentialForAuthenticationChallenge:challenge];
}

- (void)connection:(NSURLConnection *)connection didCancelAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge
{
    if ([_delegate respondsToSelector:@selector(download:didCancelAuthenticationChallenge:)])
        [_delegate download:_download didCancelAuthenticationChallenge:challenge];
}

- (BOOL)connectionShouldUseCredentialStorage:(NSURLConnection *)connection
{
    if ([_delegate respondsToSelector:@selector(downloadShouldUseCredentialStorage:)])
        return [_delegate downloadShouldUseCredentialStorage:_download];

    return YES;
}

- (void)connection:(NSURLConnection *)connection didReceiveResponse:(NSURLResponse *)response
{
    [self _begin];
    if (_file)
    {
        // A new response restarts the body (e.g. a multipart reply).
        [_file truncateFileAtOffset:0];
    }

    if ([_delegate respondsToSelector:@selector(download:didReceiveResponse:)])
        [_delegate download:_download didReceiveResponse:response];
    if (_connection && !_file)
        [self _createDestination:response];
}

- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data
{
    if (!_file)
        return;

    @try
    {
        [_file writeData:data];
    }
    @catch (NSException *exception)
    {
        NSDictionary *info = @{ NSFilePathErrorKey: _path };
        [self _failWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCannotWriteToFile userInfo:info]];
        return;
    }

    if ([_delegate respondsToSelector:@selector(download:didReceiveDataOfLength:)])
        [_delegate download:_download didReceiveDataOfLength:[data length]];
}

- (NSCachedURLResponse *)connection:(NSURLConnection *)connection willCacheResponse:(NSCachedURLResponse *)response
{
    return nil;
}

- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error
{
    [self _begin];
    [self _failWithError:error];
}

- (void)connectionDidFinishLoading:(NSURLConnection *)connection
{
    id delegate = [[_delegate retain] autorelease];

    [self _stop];
    if ([delegate respondsToSelector:@selector(downloadDidFinish:)])
        [delegate downloadDidFinish:_download];
}

@end

@implementation NSURLDownload

#define LOADER ((_NSURLDownloadLoader *)_NSURLDownloadInternal)

+ (BOOL) canResumeDownloadDecodedWithEncodingMIMEType: (NSString *)MIMEType
{
	return NO;
}

- (id) initWithRequest: (NSURLRequest *)request delegate: (id)delegate
{
	self = [super init];
	if (!self)
		return nil;

	_NSURLDownloadLoader *loader = [[_NSURLDownloadLoader alloc] init];
	loader->_download = self;
	loader->_delegate = [delegate retain];
	loader->_request = [request copy];
	loader->_deletesFileUponFailure = YES;
	_NSURLDownloadInternal = loader;

	// Like NSURLConnection, the download starts at once in the current run loop's default mode.
	loader->_connection = [[NSURLConnection alloc] initWithRequest:request delegate:loader startImmediately:YES];
	return self;
}

- (id) initWithResumeData: (NSData *)resumeData
		 delegate: (id)delegate
		     path: (NSString *)path
{
	// No download produces resume data (resumeData returns nil), so there is nothing to resume.
	[self release];
	return nil;
}

- (void) dealloc
{
	_NSURLDownloadLoader *loader = LOADER;

	[loader _stop];
	loader->_download = nil;
	[loader release];
	[super dealloc];
}

- (void) cancel
{
	_NSURLDownloadLoader *loader = LOADER;
	if (!loader->_connection)
		return;

	[loader _stop];
	if (loader->_path)
		[[NSFileManager defaultManager] removeItemAtPath:loader->_path error:NULL];
}

- (BOOL) deletesFileUponFailure
{
	return LOADER->_deletesFileUponFailure;
}

- (void) setDeletesFileUponFailure: (BOOL)deletesFileUponFailure
{
	LOADER->_deletesFileUponFailure = deletesFileUponFailure;
}

- (NSURLRequest *) request
{
	return LOADER->_request;
}

- (NSData *) resumeData
{
	return nil;
}

- (void) setDestination: (NSString *)path allowOverwrite: (BOOL)allowOverwrite
{
	_NSURLDownloadLoader *loader = LOADER;
	if (loader->_file)
		return;

	[loader->_destination release];
	loader->_destination = [path copy];
	loader->_allowOverwrite = allowOverwrite;
}

@end
