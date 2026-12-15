// This Zig snapshot ships newer intrinsic headers than its translate-c
// Clang understands. Stardust does not use AVX512 bit-matrix intrinsics.
#define _AVX512BMMINTRIN_H
#define __BMMVLINTRIN_H
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#define WINVER 0x0A00
#define _WIN32_WINNT 0x0A00
#include <windows.h>
#include <shellapi.h>
#include <winhttp.h>
