//
//  Copyright (C) 2026 Lubos Dolezel
//
//  Darling is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
// The error a URL load reports for a failure of its CF stream. The stream stack reports socket,
// resolver and TLS failures in their own domains; URL loads (CFURLConnection, NSURLConnection,
// NSURLSession) report NSURLErrorDomain with the stream's error underneath.

#ifndef CFURLLOADERRORS_H
#define CFURLLOADERRORS_H

#include <CoreFoundation/CFError.h>

// Returns streamError retained if it already is in NSURLErrorDomain, otherwise a new
// NSURLErrorDomain error whose kCFErrorUnderlyingErrorKey is streamError. NULL gives
// kCFURLErrorUnknown without an underlying error.
__attribute__((visibility("hidden")))
CFErrorRef _CFURLLoadErrorCreateForStreamError(CFErrorRef streamError);

#endif
