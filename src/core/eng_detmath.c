// Deterministic sim math — ADR-13 (M8-T1). Contract: eng_detmath.h.
//
// Ported line-for-line from the validated Python prototype (3-term
// Cody-Waite reduction + Taylor/Horner kernels; ULP envelope measured in
// the ADR-13 record). Every constant below is a decimal literal verified
// to round-trip to the intended double (Python repr), and every algorithm
// step mirrors the prototype's operation order — Python floats are
// IEEE-754 doubles without FMA, the same op order this file computes
// under -ffp-contract=off. Do not "simplify" the op order: the ULP
// envelope is a property of this exact sequence.
#include "eng_detmath.h"

#include <stdint.h>
#include <string.h> // memcpy only — the bit-cast helper. No libm anywhere.

// --- bit helpers (no libm: no isnan/isinf/fabs/copysign) -------------------

static uint64_t det_bits(double d) {
    uint64_t u;
    memcpy(&u, &d, 8);
    return u;
}

static double det_from_bits(uint64_t u) {
    double d;
    memcpy(&d, &u, 8);
    return d;
}

static int det_signbit(double d) { return (int)(det_bits(d) >> 63); }

static double det_abs(double d) {
    return det_from_bits(det_bits(d) & 0x7fffffffffffffffull);
}

static double det_copysign(double mag, double sgn) {
    return det_from_bits(det_bits(mag) | (det_bits(sgn) & 0x8000000000000000ull));
}

// The canonical quiet NaN, bit-built (C99 leaves the payload open).
static double det_nan(void) { return det_from_bits(0x7ff8000000000000ull); }

// --- constants ---------------------------------------------------------------
//
// Every literal round-trips (repr-verified); the hex of the intended double
// is in the comment. P1+P2+P3 == pi/2 as a double; P1/P2 carry 26/28
// trailing-zero mantissa bits, so k*P1 and k*P2 are exact for |k| < 2^24 —
// the reduction stays exact over the whole in-contract domain (split
// residual * 2^24 = 7.3e-28).

static const double DET_P1   = 1.570796325802803;     // 0x1.921fb54000000p+0
static const double DET_P2   = 9.920935739593517e-10; // 0x1.10b4610000000p-30
static const double DET_P3   = 5.721188726109832e-18; // 0x1.a62633145c06ep-58
static const double DET_2OPI = 0.6366197723675814;    // 0x1.45f306dc9c883p-1  (2/pi)
static const double DET_PI   = 3.141592653589793;     // 0x1.921fb54442d18p+1
static const double DET_PI2  = 1.5707963267948966;    // 0x1.921fb54442d18p+0
static const double DET_PI4  = 0.7853981633974483;    // 0x1.921fb54442d18p-1
static const double DET_PI8  = 0.39269908169872414;   // 0x1.921fb54442d18p-2
// 3*pi/4, correctly rounded (== DET_PI2 + DET_PI4, verified bit-identical).
static const double DET_PI34 = 2.356194490192345;     // 0x1.2d97c7f3321d2p+1
// tan(pi/8) = sqrt(2) - 1 (exact by Sterbenz); this literal round-trips to
// the same double as the prototype's math.sqrt(2.0) - 1.0.
static const double DET_T8   = 0.41421356237309515;   // 0x1.a827999fcef34p-2
// DBL_MAX = 0x1.fffffffffffffp+1023; the only finite double above it is inf.
static const double DET_DBL_MAX = 1.7976931348623157e308;

// Kernel coefficients: (-1)^k/(2k+1)! etc — correctly-rounded doubles
// (repr round-trip verified). Horner order mirrors the prototype.
// sin: r^1 .. r^17 (9 terms; truncation at |r| = pi/4: r^19/19! ~ 8e-20).
static const double DET_SIN_C[9] = {
     1.0,                        //  0x1.0p+0
    -0.16666666666666666,        // -0x1.5555555555555p-3   -1/3!
     0.008333333333333333,       //  0x1.1111111111111p-7    1/5!
    -0.0001984126984126984,      // -0x1.a01a01a01a01ap-13   1/7!
     2.7557319223985893e-06,     //  0x1.71de3a556c734p-19   1/9!
    -2.505210838544172e-08,      // -0x1.ae64567f544e4p-26   1/11!
     1.6059043836821613e-10,     //  0x1.6124613a86d09p-33   1/13!
    -7.647163731819816e-13,      // -0x1.ae7f3e733b81fp-41   1/15!
     2.8114572543455206e-15,     //  0x1.952c77030ad4ap-49   1/17!
};
// cos: r^0 .. r^18 (10 terms; truncation at |r| = pi/4: r^20/20! ~ 5e-19).
static const double DET_COS_C[10] = {
     1.0,                        //  0x1.0p+0
    -0.5,                        // -0x1.0p-1               -1/2!
     0.041666666666666664,       //  0x1.5555555555555p-5    1/4!
    -0.001388888888888889,       // -0x1.6c16c16c16c17p-10   1/6!
     2.48015873015873e-05,       //  0x1.a01a01a01a01ap-16   1/8!
    -2.755731922398589e-07,      // -0x1.27e4fb7789f5cp-22   1/10!
     2.08767569878681e-09,       //  0x1.1eed8eff8d898p-29   1/12!
    -1.1470745597729725e-11,     // -0x1.93974a8c07c9dp-37   1/14!
     4.779477332387385e-14,      //  0x1.ae7f3e733b81fp-45   1/16!
    -1.5619206968586225e-16,     // -0x1.6827863b97d97p-53   1/18!
};
// atan: u^1 .. u^41 (21 terms; |u| <= tan(pi/8), truncation ~ 1e-18 rel).
static const double DET_ATAN_C[21] = {
     1.0,                        //  0x1.0p+0
    -0.3333333333333333,         // -0x1.5555555555555p-2    -1/3
     0.2,                        //  0x1.999999999999ap-3     1/5
    -0.14285714285714285,        // -0x1.2492492492492p-3    -1/7
     0.1111111111111111,         //  0x1.c71c71c71c71cp-4     1/9
    -0.09090909090909091,        // -0x1.745d1745d1746p-4    -1/11
     0.07692307692307693,        //  0x1.3b13b13b13b14p-4     1/13
    -0.06666666666666667,        // -0x1.1111111111111p-4    -1/15
     0.058823529411764705,       //  0x1.e1e1e1e1e1e1ep-5     1/17
    -0.05263157894736842,        // -0x1.af286bca1af28p-5    -1/19
     0.047619047619047616,       //  0x1.8618618618618p-5     1/21
    -0.043478260869565216,       // -0x1.642c8590b2164p-5    -1/23
     0.04,                       //  0x1.47ae147ae147bp-5     1/25
    -0.037037037037037035,       // -0x1.2f684bda12f68p-5    -1/27
     0.034482758620689655,       //  0x1.1a7b9611a7b96p-5     1/29
    -0.03225806451612903,        // -0x1.0842108421084p-5    -1/31
     0.030303030303030304,       //  0x1.f07c1f07c1f08p-6     1/33
    -0.02857142857142857,        // -0x1.d41d41d41d41dp-6    -1/35
     0.02702702702702703,        //  0x1.bacf914c1bad0p-6     1/37
    -0.02564102564102564,        // -0x1.a41a41a41a41ap-6    -1/39
     0.024390243902439025,       //  0x1.8f9c18f9c18fap-6     1/41
};

// --- kernels (Horner; op order mirrors the prototype exactly) ----------------

// sin(r), |r| <= pi/4 (+ negligible reduction slack).
static double det_sin_poly(double r) {
    const double z = r * r;
    double p = DET_SIN_C[8];
    for (int i = 7; i >= 0; i--) {
        p = p * z + DET_SIN_C[i];
    }
    return r * p;
}

// cos(r), |r| <= pi/4 (+ negligible reduction slack).
static double det_cos_poly(double r) {
    const double z = r * r;
    double p = DET_COS_C[9];
    for (int i = 8; i >= 0; i--) {
        p = p * z + DET_COS_C[i];
    }
    return p;
}

// atan(u), |u| <= tan(pi/8).
static double det_atan_poly(double u) {
    const double z = u * u;
    double p = DET_ATAN_C[20];
    for (int i = 19; i >= 0; i--) {
        p = p * z + DET_ATAN_C[i];
    }
    return u * p;
}

// --- range reduction ----------------------------------------------------------

// floor(kd + 0.5) — round-to-nearest (ties toward +inf): the prototype's
// math.floor(x * 2/pi + 0.5). (int64_t) truncates toward zero, so the
// correction recovers floor for negative v. Callers guarantee |kd| < 9e18,
// so the conversion is defined.
static int64_t det_floor_k(double kd) {
    const double v = kd + 0.5;
    int64_t k = (int64_t)v;
    if ((double)k > v) {
        k -= 1;
    }
    return k;
}

// r = x - k*(P1 + P2 + P3), subtractively; each product is exact for
// |k| < 2^24 (trailing-zero mantissas), |r| <= pi/4 in-domain.
static double det_reduce(double x, int64_t k) {
    const double kf = (double)k;
    double r = x - kf * DET_P1;
    r -= kf * DET_P2;
    r -= kf * DET_P3;
    return r;
}

double eng_detmath_sin(double x) {
    if (x != x) {
        return x; // NaN in -> NaN out (payload preserved)
    }
    if (x == 0.0) {
        return x; // +-0 preserved: sin(-0) = -0
    }
    const double kd = x * DET_2OPI;
    // The quotient guard: catches +-inf (kd = +-inf) and the int64-overflow
    // zone (|x| > ~1.4e19) — both NaN per the header contract.
    if (!(kd > -9.0e18 && kd < 9.0e18)) {
        return det_nan();
    }
    const int64_t k = det_floor_k(kd);
    const double r = det_reduce(x, k);
    // k & 3 is two's complement (negative k included: k = -1 -> q = 3).
    switch ((int)(k & 3)) {
        case 0:
            return det_sin_poly(r);
        case 1:
            return det_cos_poly(r);
        case 2:
            return -det_sin_poly(r);
        default: // 3
            return -det_cos_poly(r);
    }
}

double eng_detmath_cos(double x) {
    if (x != x) {
        return x;
    }
    if (x == 0.0) {
        return 1.0; // cos(+-0) = 1
    }
    const double kd = x * DET_2OPI;
    if (!(kd > -9.0e18 && kd < 9.0e18)) {
        return det_nan();
    }
    const int64_t k = det_floor_k(kd);
    const double r = det_reduce(x, k);
    switch ((int)(k & 3)) {
        case 0:
            return det_cos_poly(r);
        case 1:
            return -det_sin_poly(r);
        case 2:
            return -det_cos_poly(r);
        default: // 3
            return det_sin_poly(r);
    }
}

// --- atan2 ---------------------------------------------------------------------

// atan(a) for a >= 0 (finite or +inf). The a > 1 branch recurses through
// this function — NOT the raw kernel — because 1/a < 1 may still exceed
// tan(pi/8). a = +inf: 1/a = 0 -> core(0) = 0 -> PI2.
static double det_patan_core(double a) {
    if (a > 1.0) {
        return DET_PI2 - det_patan_core(1.0 / a);
    }
    if (a > DET_T8) {
        // tan(A - pi/8) = (a - T8)/(1 + a*T8)  =>  atan(a) = pi/8 + atan(...)
        // Maps (T8, 1] -> (0, T8], the kernel's domain.
        return DET_PI8 + det_atan_poly((a - DET_T8) / (1.0 + a * DET_T8));
    }
    return det_atan_poly(a);
}

// atan(t) for finite-or-infinite t (no NaN — the caller filters). Odd
// function: the sign is applied to the reduced core (exact sign flip).
static double det_patan(double t) {
    if (t > DET_DBL_MAX) {
        return DET_PI2; // +inf
    }
    if (t < -DET_DBL_MAX) {
        return -DET_PI2; // -inf
    }
    if (det_signbit(t)) {
        return -det_patan_core(det_abs(t));
    }
    return det_patan_core(t);
}

double eng_detmath_atan2(double y, double x) {
    if (x != x || y != y) {
        return x + y; // either NaN -> NaN (C99)
    }
    const uint64_t yu = det_bits(y);
    const uint64_t xu = det_bits(x);
    const int yneg = (int)(yu >> 63);
    const int xneg = (int)(xu >> 63);
    if (yu == 0x7ff0000000000000ull || yu == 0xfff0000000000000ull) {
        // y = +-inf: the quadrant comes from x (C99 table).
        double base;
        if (xu == 0x7ff0000000000000ull) {
            base = DET_PI4; // x = +inf: +-pi/4
        } else if (xu == 0xfff0000000000000ull) {
            base = DET_PI34; // x = -inf: +-3pi/4
        } else {
            base = DET_PI2; // x finite (incl. +-0): +-pi/2
        }
        return yneg ? -base : base;
    }
    if (xu == 0x7ff0000000000000ull || xu == 0xfff0000000000000ull) {
        // x = +-inf, y finite.
        if (y > 0.0) {
            return xneg ? DET_PI : 0.0;
        }
        if (y < 0.0) {
            return xneg ? -DET_PI : -0.0;
        }
        return det_copysign(xneg ? DET_PI : 0.0, y); // y = +-0
    }
    if (x > 0.0) {
        return det_patan(y / x);
    }
    if (x < 0.0) {
        const double t = det_patan(y / x);
        return yneg ? t - DET_PI : t + DET_PI;
    }
    // x == +-0 (x < 0 is false for -0 — the sign bit is the test).
    if (y > 0.0) {
        return DET_PI2;
    }
    if (y < 0.0) {
        return -DET_PI2;
    }
    return xneg ? det_copysign(DET_PI, y) : det_copysign(0.0, y);
}
