#include <metal_stdlib>
using namespace metal;

kernel void rgb_to_nv12(texture2d<float, access::read> source [[texture(0)]],
                        texture2d<float, access::write> luma [[texture(1)]],
                        texture2d<float, access::write> chroma [[texture(2)]],
                        constant uint& expected [[buffer(0)]],
                        device uint& seen [[buffer(1)]],
                        uint2 group [[thread_position_in_grid]]) {
  if (all(group == uint2(0))) {
    const uint scale = (source.get_height() - luma.get_height()) / 2;
    uint bits = 0;
    for (uint i = 0; i < 16; ++i) {
      bits |= uint(source.read(uint2((i * 4 + 2) * scale, luma.get_height() + scale / 2)).r > 0.5) << i;
    }
    seen = uint(bits == expected);
  }
  if (group.x >= chroma.get_width() || group.y >= chroma.get_height()) return;

  constexpr float3 yWeights(0.2126, 0.7152, 0.0722);
  float3 average(0);
  for (uint j = 0; j < 2; ++j) {
    for (uint i = 0; i < 2; ++i) {
      uint2 p = group * 2 + uint2(i, j);
      float3 rgb = source.read(p).rgb;
      luma.write(float4((16.0 + 219.0 * dot(rgb, yWeights)) / 255.0), p);
      average += rgb * 0.25;
    }
  }
  float y = dot(average, yWeights);
  float2 uv = (float2(average.b - y, average.r - y) / float2(1.8556, 1.5748) * 224.0 + 128.0) / 255.0;
  chroma.write(float4(uv, 0, 1), group);
}
