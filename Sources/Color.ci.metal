// Цветовые ядра Core Image. Значения приходят и уходят как сигнал (то, что записано в файле),
// линейный свет существует только внутри ядра. Номера кривых — Curve.kernelID в ColorScience.swift.
#include <CoreImage/CoreImage.h>
using namespace metal;

constant float3 luma2020 = float3(0.2627, 0.6780, 0.0593);
constant float3 luma709 = float3(0.2126, 0.7152, 0.0722);
constant float white = 203.0;   // нит на единицу линейного света: эталонный белый по BT.2408

// Степень, симметричная вокруг нуля: у значений вне охвата не появляется NaN.
static float3 power(float3 v, float p) { return sign(v) * pow(abs(v), float3(p)); }
static float3 log10of(float3 v) { return log2(max(v, 1e-10)) * 0.30102999566; }
static float3 tenTo(float3 v) { return exp2(v * 3.32192809489); }

// MARK: Сигнал -> линейный свет

static float3 decode(float3 v, int curve) {
    float3 a = abs(v), s = sign(v);
    switch (curve) {
    case 1: return power(v, 2.2);
    case 2: return power(v, 2.4);
    case 3: return power(v, 2.6);
    case 4: return s * select(pow((a + 0.055) / 1.055, float3(2.4)), a / 12.92, a <= 0.04045);
    case 5: return s * select(pow((a + 0.099) / 1.099, float3(1.0 / 0.45)), a / 4.5, a < 0.081);
    case 6: {   // Rec.2100 HLG, экран 1000 нит, системная гамма 1.2
        float3 e = s * select((exp((a - 0.55991073) / 0.17883277) + 0.28466892) / 12.0, a * a / 3.0, a <= 0.5);
        return e * pow(max(dot(e, luma2020), 0.0), 0.2) * (1000.0 / white);
    }
    case 7: {   // Rec.2100 PQ
        float3 p = pow(max(v, 0.0), float3(1.0 / 78.84375));
        return pow(max(p - 0.8359375, 0.0) / (18.8515625 - 18.6875 * p), float3(1.0 / 0.1593017578125)) * (10000.0 / white);
    }
    case 8: {   // Apple Log
        float3 toe = sqrt(max(v, 0.0) / 47.28711236) - 0.05641088;
        return select(exp2((v - 0.69336945) / 0.08550479) - 0.00964052, toe, v < 0.20855411);
    }
    case 9:     // Sony S-Log3
        return select(tenTo((v * 1023.0 - 420.0) / 261.5) * 0.19 - 0.01,
                      (v * 1023.0 - 95.0) * 0.01125 / (171.2102946929 - 95.0), v < 171.2102946929 / 1023.0);
    case 10:    // Panasonic V-Log
        return select(tenTo((v - 0.598206) / 0.241514) - 0.00873, (v - 0.125) / 5.6, v < 0.181);
    case 11:    // ARRI LogC3, EI 800
        return select((tenTo((v - 0.385537) / 0.247190) - 0.052272) / 5.555556, (v - 0.092809) / 5.367655, v <= 0.149658);
    case 12:    // ARRI LogC4
        return select((exp2(14.0 * (v - 0.0928641251) / 0.9071358749 + 6.0) - 64.0) / 2231.8263090677,
                      v * 0.1135972086 - 0.0180569961, v < 0.0);
    case 13: {  // Canon Log
        float3 d = v - 0.12512248;
        return sign(d) * (tenTo(abs(d) / 0.45310179) - 1.0) / 10.1596 * 0.9;
    }
    case 14: {  // Canon Log 2
        float3 d = v - 0.092864125;
        return sign(d) * (tenTo(abs(d) / 0.24136077) - 1.0) / 87.09937546 * 0.9;
    }
    case 15: {  // Canon Log 3
        float3 low = -(tenTo((0.12783901 - v) / 0.36726845) - 1.0) / 14.98325;
        float3 high = (tenTo((v - 0.12240537) / 0.36726845) - 1.0) / 14.98325;
        float3 x = select(high, (v - 0.12512219) / 1.9754798, v <= 0.15277891);
        return select(x, low, v < 0.097465473) * 0.9;
    }
    case 16:    // DaVinci Intermediate
        return select(exp2(v / 0.07329248 - 7.0) - 0.0075, v / 10.44426855, v <= 0.02740668);
    default: return v;
    }
}

// MARK: Линейный свет -> сигнал

static float3 encode(float3 v, int curve) {
    float3 a = abs(v), s = sign(v);
    switch (curve) {
    case 1: return power(v, 1.0 / 2.2);
    case 2: return power(v, 1.0 / 2.4);
    case 3: return power(v, 1.0 / 2.6);
    case 4: return s * select(1.055 * pow(a, float3(1.0 / 2.4)) - 0.055, 12.92 * a, a <= 0.0031308);
    case 5: return s * select(1.099 * pow(a, float3(0.45)) - 0.099, 4.5 * a, a < 0.018);
    case 6: {
        float3 f = v * (white / 1000.0);
        float y = dot(f, luma2020);
        float3 e = y > 0.0 ? f * pow(y, -1.0 / 6.0) : float3(0.0);
        float3 m = abs(e);
        return sign(e) * select(0.17883277 * log(max(12.0 * m - 0.28466892, 1e-6)) + 0.55991073, sqrt(3.0 * m), m <= 1.0 / 12.0);
    }
    case 7: {
        float3 p = pow(max(v, 0.0) * (white / 10000.0), float3(0.1593017578125));
        return pow((0.8359375 + 18.8515625 * p) / (1.0 + 18.6875 * p), float3(78.84375));
    }
    case 8: {
        float3 t = max(v + 0.05641088, 0.0);
        return select(0.08550479 * log2(max(v + 0.00964052, 1e-10)) + 0.69336945, 47.28711236 * t * t, v < 0.01);
    }
    case 9:
        return select((420.0 + log10of((v + 0.01) / 0.19) * 261.5) / 1023.0,
                      (v * (171.2102946929 - 95.0) / 0.01125 + 95.0) / 1023.0, v < 0.01125);
    case 10: return select(0.241514 * log10of(v + 0.00873) + 0.598206, 5.6 * v + 0.125, v < 0.01);
    case 11: return select(0.247190 * log10of(5.555556 * v + 0.052272) + 0.385537, 5.367655 * v + 0.092809, v <= 0.010591);
    case 12:
        return select((log2(max(2231.8263090677 * v + 64.0, 1e-10)) - 6.0) / 14.0 * 0.9071358749 + 0.0928641251,
                      (v + 0.0180569961) / 0.1135972086, v < -0.0180569961);
    case 13: return s * 0.45310179 * log10of(10.1596 * a / 0.9 + 1.0) + 0.12512248;
    case 14: return s * 0.24136077 * log10of(87.09937546 * a / 0.9 + 1.0) + 0.092864125;
    case 15: {
        float3 x = v / 0.9;
        float3 low = -0.36726845 * log10of(1.0 - 14.98325 * x) + 0.12783901;
        float3 high = 0.36726845 * log10of(14.98325 * x + 1.0) + 0.12240537;
        float3 y = select(high, 1.9754798 * x + 0.12512219, x <= 0.014);
        return select(y, low, x < -0.014);
    }
    case 16: return select(0.07329248 * (log2(max(v + 0.0075, 1e-10)) + 7.0), v * 10.44426855, v <= 0.00262409);
    default: return v;
    }
}

// MARK: Сжатие тонов и охвата

// До колена значения не меняются, дальше плавно сжимаются так, чтобы peak попал ровно в 1.
static float3 shoulder(float3 x, float peak) {
    const float knee = 0.5;
    float3 t = max(x - knee, 0.0) / (1.0 - knee);
    float top = (peak - knee) / (1.0 - knee);
    float3 y = knee + (1.0 - knee) * t * (1.0 + t / (top * top)) / (1.0 + t);
    return select(y, x, x <= knee);
}

static float3 toneMap(float3 v, float peak) {
    float m = max(max(v.r, v.g), v.b);
    if (m <= 0.5) { return v; }
    // Поровну: сохраняем оттенок (общий множитель) и даём бликам терять цвет (каналы отдельно).
    float3 hue = v * (shoulder(float3(m), peak).x / m);
    return mix(hue, shoulder(v, peak), 0.5);
}

// Канал, ушедший далеко от самого яркого (в том числе в минус), мягко подтягивается к нулю.
static float3 fitGamut(float3 v) {
    const float start = 0.8;
    float m = max(max(v.r, v.g), v.b);
    if (m <= 0.0) { return max(v, 0.0); }
    float3 d = (m - v) / m;
    float3 t = max(d - start, 0.0) / (1.0 - start);
    float3 soft = start + (1.0 - start) * t / (1.0 + t);
    return m * (1.0 - select(soft, d, d <= start));
}

extern "C" { namespace coreimage {

// Color Space Transform. peak — потолок входа относительно потолка выхода, 0 выключает сжатие тонов.
float4 cst(sample_t p, float inCurve, float outCurve, float3 m0, float3 m1, float3 m2,
           float peak, float top, float fit) {
    float3 v = decode(p.rgb, int(inCurve));
    v = m0 * v.r + m1 * v.g + m2 * v.b;
    if (peak > 1.0) { v = toneMap(v / top, peak) * top; }
    if (fit > 0.5) { v = fitGamut(v); }
    return float4(encode(v, int(outCurve)), p.a);
}

// Экспозиция и баланс белого: умножение в линейном свете.
float4 balance(sample_t p, float curve, float3 gain) {
    return float4(encode(decode(p.rgb, int(curve)) * gain, int(curve)), p.a);
}

// Offset, Gain, Lift, Gamma, затем контраст вокруг серого и насыщенность. Всё прямо по сигналу.
float4 primary(sample_t p, float3 lift, float3 exponent, float3 gain, float3 offset,
               float contrast, float pivot, float saturation) {
    float3 v = (p.rgb + offset) * gain;
    v = v + lift * (1.0 - v);
    v = sign(v) * pow(abs(v), exponent);
    v = (v - pivot) * contrast + pivot;
    return float4(mix(float3(dot(v, luma709)), v, saturation), p.a);
}

// Добавить к накопленному результату вклад ноды: разницу между её выходом и опорной картинкой.
float4 contribute(sample_t sum, sample_t node, sample_t reference, float strength) {
    return float4(sum.rgb + (node.rgb - reference.rgb) * strength, sum.a);
}

// То же самое, но сила в каждой точке берётся из маски.
float4 contributeMasked(sample_t sum, sample_t node, sample_t reference, sample_t mask, float strength) {
    return float4(sum.rgb + (node.rgb - reference.rgb) * strength * mask.r, sum.a);
}

// MARK: Маски: белое — нода действует

static float band(float value, float low, float high, float soft) {
    // Крайние положения ползунков означают «без ограничения», в том числе для значений ярче белого.
    float bottom = low <= 0.0 ? 1.0 : smoothstep(low - soft, low, value);
    float top = high >= 1.0 ? 1.0 : 1.0 - smoothstep(high, high + soft, value);
    return bottom * top;
}

// Выбор по оттенку (середина, половина ширины), насыщенности и яркости (от, до).
float4 qualify(sample_t p, float2 hue, float2 saturation, float2 luma, float softness) {
    float3 c = p.rgb;
    float high = max(max(c.r, c.g), c.b), low = min(min(c.r, c.g), c.b), range = high - low;
    float soft = max(softness, 0.001);
    float key = band(range / max(high, 0.0001), saturation.x, saturation.y, soft) * band(dot(c, luma709), luma.x, luma.y, soft);
    if (hue.y < 0.5) {
        float angle = 0.0;
        if (range > 0.0001) {
            angle = high == c.r ? (c.g - c.b) / range : high == c.g ? 2.0 + (c.b - c.r) / range : 4.0 + (c.r - c.g) / range;
        }
        float distance = abs(fract(angle / 6.0 - hue.x + 0.5) - 0.5);
        key *= 1.0 - smoothstep(hue.y, hue.y + soft * 0.5, distance);
    }
    return float4(float3(key), 1.0);
}

// Форма: 0 овал, 1 прямоугольник, 2 градиент сверху вниз. На границе формы маска равна половине.
float4 window(float2 center, float2 radius, float2 axis, float softness, float shape, destination dest) {
    float2 d = dest.coord() - center;
    d = float2(dot(d, axis), dot(d, float2(-axis.y, axis.x))) / radius;
    float key;
    if (shape > 1.5) {
        key = smoothstep(-1.0, 1.0, d.y);
    } else {
        float edge = shape > 0.5 ? max(abs(d.x), abs(d.y)) : length(d);
        float soft = clamp(softness, 0.002, 1.0);
        key = 1.0 - smoothstep(1.0 - soft, 1.0 + soft, edge);
    }
    return float4(float3(key), 1.0);
}

float4 both(sample_t a, sample_t b) { return float4(a.rgb * b.r, 1.0); }

float4 invert(sample_t a) { return float4(1.0 - a.rgb, 1.0); }

} }
