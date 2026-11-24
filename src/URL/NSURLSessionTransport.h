// How an NSURLSessionTask moves one HTTP exchange. The task owns
// the URL session semantics: headers, redirects, timeouts, delegate calls and
// error codes. A transfer sends one request, never follows a redirect and
// reports what came back.
//
// The CF stream transport, shared with NSURLConnection, is the default;
// DARLING_URLSESSION_TRANSPORT=curl selects upstream Darling's libcurl one. A task
// that preconnects or limits its receive rate uses the libcurl one, which
// implements both; the stream transport would send the request at full speed.

#import <Foundation/NSObject.h>

@class NSData, NSError, NSHTTPURLResponse, NSURLRequest, NSURLSessionConfiguration, _NSURLSessionTaskSettings;

// Called on the transfer's own thread, in order. Nothing is called after
// -_transfer:didCompleteWithError: or once -cancel has run on that thread.
@protocol _NSURLSessionTransferClient <NSObject>
// The final response of the exchange; 1xx responses are not reported.
- (void)_transfer:(id)transfer didReceiveResponse:(NSHTTPURLResponse *)response;
- (void)_transfer:(id)transfer didReceiveData:(NSData *)data;
- (void)_transfer:(id)transfer didSendBodyBytes:(int64_t)totalBytesSent;
// error is in NSURLErrorDomain, or nil when the exchange finished.
- (void)_transfer:(id)transfer didCompleteWithError:(NSError *)error;
@end

@protocol _NSURLSessionTransfer <NSObject>
// request carries every header to send. settings are the task's own (preconnect,
// receive rate limit). The transfer retains client until it completes or is cancelled.
- (id)initWithRequest:(NSURLRequest *)request configuration:(NSURLSessionConfiguration *)configuration
    settings:(_NSURLSessionTaskSettings *)settings client:(id <_NSURLSessionTransferClient>)client;
- (void)start;
// Stops reading from the network while suspended, where the transport can.
- (void)setSuspended:(BOOL)suspended;
- (void)cancel;
@end

__attribute__((visibility("hidden")))
Class _NSURLSessionTransferClass(_NSURLSessionTaskSettings *settings);
