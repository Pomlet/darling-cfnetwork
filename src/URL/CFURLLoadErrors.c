//
//  Copyright (C) 2026 Lubos Dolezel
//
//  Darling is free software: you can redistribute it and/or modify
//  it under the terms of the GNU General Public License as published by
//  the Free Software Foundation, either version 3 of the License, or
//  (at your option) any later version.
//
#include "CFURLLoadErrors.h"
#include <CFNetwork/CFNetworkErrors.h>
#include <CoreFoundation/CFDictionary.h>
#include <Security/SecBase.h>
#include <errno.h>

static const CFStringRef URLErrorDomain = CFSTR("NSURLErrorDomain");

static CFIndex codeForPOSIXError(CFIndex code)
{
    switch (code)
    {
        case ECONNREFUSED:
        case EHOSTUNREACH:
        case ENETUNREACH:
        case EADDRNOTAVAIL:
            return kCFURLErrorCannotConnectToHost;
        case ETIMEDOUT:
            return kCFURLErrorTimedOut;
        case ECONNRESET:
        case EPIPE:
        case ENOTCONN:
            return kCFURLErrorNetworkConnectionLost;
        case ENETDOWN:
            return kCFURLErrorNotConnectedToInternet;
        default:
            return kCFURLErrorUnknown;
    }
}

static CFIndex codeForSSLError(CFIndex code)
{
    switch (code)
    {
        case errSSLXCertChainInvalid:
        case errSSLUnknownRootCert:
        case errSSLNoRootCert:
        case errSSLHostNameMismatch:
            return kCFURLErrorServerCertificateUntrusted;
        case errSSLCertExpired:
            return kCFURLErrorServerCertificateHasBadDate;
        case errSSLCertNotYetValid:
            return kCFURLErrorServerCertificateNotYetValid;
        default:
            return code <= -9800 && code > -9900 ? kCFURLErrorSecureConnectionFailed : kCFURLErrorUnknown;
    }
}

static CFIndex codeForStreamError(CFErrorRef error)
{
    CFStringRef domain = CFErrorGetDomain(error);
    CFIndex code = CFErrorGetCode(error);

    if (CFEqual(domain, CFSTR("POSIX")) || CFEqual(domain, kCFErrorDomainPOSIX))
        return codeForPOSIXError(code);
    if (CFEqual(domain, CFSTR("NetDB")))
        return kCFURLErrorCannotFindHost;
    if (CFEqual(domain, kCFErrorDomainCFNetwork) && (code == kCFHostErrorHostNotFound || code == kCFHostErrorUnknown))
        return kCFURLErrorCannotFindHost;
    if (CFEqual(domain, CFSTR("SSL")) || CFEqual(domain, CFSTR("MacOSStatus")) || CFEqual(domain, kCFErrorDomainOSStatus))
        return codeForSSLError(code);
    return kCFURLErrorUnknown;
}

CFErrorRef _CFURLLoadErrorCreateForStreamError(CFErrorRef streamError)
{
    if (streamError == NULL)
        return CFErrorCreate(kCFAllocatorDefault, URLErrorDomain, kCFURLErrorUnknown, NULL);

    if (CFEqual(CFErrorGetDomain(streamError), URLErrorDomain))
        return (CFErrorRef)CFRetain(streamError);

    const void *keys[] = { kCFErrorUnderlyingErrorKey };
    const void *values[] = { streamError };
    CFDictionaryRef userInfo = CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFErrorRef error = CFErrorCreate(kCFAllocatorDefault, URLErrorDomain, codeForStreamError(streamError), userInfo);
    CFRelease(userInfo);
    return error;
}
