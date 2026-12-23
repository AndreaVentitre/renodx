#include "./shared.h"

Texture2D    t0 : register(t0);
SamplerState s0 : register(s0);

float4 main(float4 vpos : SV_Position, float2 uv : TEXCOORD0) : SV_Target {
  float4 src = t0.Sample(s0, uv);
  float3 g = max(src.rgb + STALKER_BLACK_FLOOR_TRIM, 0.0f);

  // A/B Vanilla SDR comparison mode
  if (RENODX_TONE_MAP_TYPE < 0.5f) {
    g = saturate(g);
  }

  float3 lin = pow(g, max(STALKER_DECODE_GAMMA, 1.0f));
  float3 nits = lin * RENODX_DIFFUSE_WHITE_NITS;

  // Soft peak protection
  float y = renodx::color::y::from::BT709(nits);
  float knee = RENODX_PEAK_WHITE_NITS * 0.90f;
  if (y > knee && y > 1e-5f) {
    float d = max(RENODX_PEAK_WHITE_NITS - knee, 1.0f);
    float yNew = knee + d * ((y - knee) / ((y - knee) + d));
    nits *= (yNew / y);
  }

  nits = renodx::color::bt709::clamp::BT2020(nits);
  return float4(nits / 80.0f, 1.0f);
}
