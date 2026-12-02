// Only in the research build. Re-score the original proposal on separate sites.
// Both disjoint checkerboard halves must prefer it in the unmodified anchor.
if (s.rows == 1 && any(picked != coarse)) {
    float2 baseSum = 0, pickedSum = 0;
    int2 support = 0;
    int radius = max(3, s.step / 2);
    for (int y = 0; y < 6; ++y) {
        for (int x = 0; x < 6; ++x) {
            int2 offset = ((2 * int2(x, y) + 1 - 6) * (s.step - 1)) / 6;
            if (max(abs(offset.x), abs(offset.y)) == radius)
                continue;
            int2 p = center + offset;
            if (!inFrame(p, s) || !inFrame(p + coarse, s) || !inFrame(p + picked, s))
                continue;
            float4 a = readCell(referenceRaw, p, meta[s.anchor]);
            float4 b = readCell(raw, p + coarse, meta[f]);
            float4 c = readCell(raw, p + picked, meta[f]);
            if (!valid(a) || !valid(b) || !valid(c))
                continue;
            float4 sa = sigmaAt(a, meta[s.anchor]), sf = sigmaAt(a, meta[f]);
            float sd = max(0.00001f, 0.25f * sqrt(dot(sa, sa) + dot(sf, sf)));
            int fold = (x + y) % 2;
            baseSum[fold] += min(6.0f, abs(light(a - b)) / sd);
            pickedSum[fold] += min(6.0f, abs(light(a - c)) / sd);
            ++support[fold];
        }
    }
    if (any(support < 8) || any(pickedSum + 0.05f * float2(support) >= 0.90f * baseSum))
        picked = coarse;
}
