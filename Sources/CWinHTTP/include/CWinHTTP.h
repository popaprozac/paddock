// WinHTTP and CryptoAPI for PaddockClient on Windows: Swift's WinSDK module leaves winhttp.h out.
#pragma once
#if defined(_WIN32)
#include <windows.h>
#include <winhttp.h>
#include <wincrypt.h>
#endif
