#include <windows.h>
#include <xmmintrin.h>
#include <pmmintrin.h>
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

static double now_us(void) {
    LARGE_INTEGER f, t;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&t);
    return (double)t.QuadPart * 1e6 / (double)f.QuadPart;
}

static uint32_t f2u(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static float u2f(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }

__attribute__((noinline))
static __m128 test_addss_nep(__m128 a, __m128 b) {
    return _mm_add_ss(a, b);
}

__attribute__((noinline))
static float test_minss(float a, float b) {
    __m128 va = _mm_set_ss(a);
    __m128 vb = _mm_set_ss(b);
    return _mm_cvtss_f32(_mm_min_ss(va, vb));
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int fails = 0;

    /* 1. Verify FPCR.NEP: upper 3 lanes of xmm0 must be preserved by addss */
    __m128 a = _mm_set_ps(40.0f, 30.0f, 20.0f, 1.5f);
    __m128 b = _mm_set_ps(99.0f, 88.0f, 77.0f, 2.5f);
    __m128 r = test_addss_nep(a, b);
    float out[4];
    _mm_storeu_ps(out, r);
    if (out[0] == 4.0f && out[1] == 20.0f && out[2] == 30.0f && out[3] == 40.0f) {
        printf("PASS afp_nep (addss preserved upper lanes: %.1f %.1f %.1f %.1f)\n", out[0], out[1], out[2], out[3]);
    } else {
        printf("FAIL afp_nep (got %.1f %.1f %.1f %.1f)\n", out[0], out[1], out[2], out[3]);
        fails++;
    }

    /* 2. Verify FPCR.AH: x86 minss(NaN, 1.0f) == 1.0f, minss(1.0f, NaN) == NaN */
    float qnan = u2f(0x7fc00000U);
    float m1 = test_minss(qnan, 1.0f);
    float m2 = test_minss(1.0f, qnan);
    if (m1 == 1.0f && isnan(m2)) {
        printf("PASS afp_ah (minss(NaN,1)=%.1f, minss(1,NaN)=NaN)\n", m1);
    } else {
        printf("FAIL afp_ah (minss(NaN,1)=%f, minss(1,NaN)=%f)\n", m1, m2);
        fails++;
    }

    /* 3. Verify FPCR.FIZ (MXCSR.DAZ) survives across Win32 API calls */
    unsigned int orig_mxcsr = _mm_getcsr();
    _MM_SET_DENORMALS_ZERO_MODE(_MM_DENORMALS_ZERO_ON);
    volatile float sub = u2f(0x00000001U); /* smallest positive subnormal */
    volatile float one = 1.0f;
    /* Cross ARM64EC Win32 boundary while DAZ=1, then verify subnormal still flushes to 0! */
    Sleep(0);
    volatile float sum = sub + 0.0f;
    float check_zero = sum;
    _mm_setcsr(orig_mxcsr);
    if (f2u(check_zero) == 0 && one == 1.0f) {
        printf("PASS afp_fiz_daz (subnormal flushed to 0 across Win32 Sleep(0))\n");
    } else {
        printf("FAIL afp_fiz_daz (got 0x%08x)\n", f2u(check_zero));
        fails++;
    }

    /* 4. Benchmark redundant LDMXCSR throughput (tests SetRoundingMode MSR FPCR elision) */
    const int N = 2000000;
    unsigned int cur = _mm_getcsr();
    double t0 = now_us();
    for (int i = 0; i < N; i++) {
        _mm_setcsr(cur);
    }
    double dt = now_us() - t0;
    printf("redundant_ldmxcsr_bench  : %6.2f ns/op  (%d iters, %.1f ms)\n", dt * 1000.0 / N, N, dt / 1000.0);

    printf("RESULT %s (fails=%d)\n", fails ? "FAIL" : "PASS", fails);
    return fails ? 1 : 0;
}
