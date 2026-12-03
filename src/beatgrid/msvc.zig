// This Source Code Form is subject to the terms of the Mozilla Public License,
// v. 2.0. If a copy of the MPL was not distributed with this file, You can
// obtain one at https://mozilla.org/MPL/2.0/.

//! The sine of the binary's C runtime. Rekordbox designs its analysis
//! filters with `_libm_sse2_sincos_` (`0x14108abb0`, body at
//! `0x14108b810`), which is not correctly rounded: about a third of its
//! results differ from `@sin` in the last bit, and the cosine is the sine
//! of `|x| + pi/2`. The filter coefficients only come out bit for bit
//! with this very evaluation, so it is transcribed here.

/// `{ sin(x), cos(x) }` as the runtime returns them. The fast path, which
/// covers every `|x|` below 128000, is transcribed; beyond it — far past
/// any angle a filter design produces — the builtins stand in.
pub fn sinCos(x: f64) struct { sin: f64, cos: f64 } {
    @setFloatMode(.strict);
    const ax = @abs(x);
    if (ax < 0x1p-27) return .{ .sin = x, .cos = 1.0 - (ax * ax) * 0.5 };
    const cx = ax + 0x1.921fb54442d18p+0;
    if (!(highWord(ax) <= 0x40ff4000 and highWord(cx) <= 0x40ff4000)) return .{ .sin = @sin(x), .cos = @cos(x) };
    return .{ .sin = sinLane(x), .cos = sinLane(cx) };
}

fn highWord(x: f64) u32 {
    return @truncate(@as(u64, @bitCast(@abs(x))) >> 32);
}

/// One lane of the vector sine: reduction by a four-part pi, then an odd
/// polynomial split in two interleaved halves.
fn sinLane(v: f64) f64 {
    @setFloatMode(.strict);
    const magic: f64 = 0x1.8p52;
    const biased = v * 0x1.45f306dc9c883p-2 + magic;
    const k = biased - magic;
    const sign: u64 = @as(u64, @bitCast(biased)) << 63;
    const r = ((v - 0x1.921fb4p+1 * k) - 0x1.4442dp-23 * k) - 0x1.846988p-47 * k;
    const r1 = r - 0x1.8cc51701b839ap-71 * k;
    const r2 = r * r;
    const z = r2 * r2;
    const r3 = r2 * r1;
    var a: f64 = 0x1.880ff6993df95p-49 * z;
    var b: f64 = -0x1.ae420dc08499cp-41 * z;
    a += 0x1.6123c686ad430p-33;
    b += -0x1.ae6454b5dc0abp-26;
    a *= z;
    b *= z;
    a += 0x1.71de3a524f063p-19;
    b += -0x1.a01a01a013e1ap-13;
    a *= z;
    b *= z;
    a += 0x1.11111111110b0p-7;
    b += -0x1.5555555555555p-3;
    a *= z;
    b *= r3;
    a *= r1;
    b += r1;
    a += b;
    return @bitCast(@as(u64, @bitCast(a)) ^ sign);
}
