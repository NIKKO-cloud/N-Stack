// Test driver for exact, full-resolution SDK sensor samples and
// metadata-preserving fixtures. stage1_fixture read input.dng plane.uint16
// stage1_fixture write template.dng plane.uint16 output.dng
#include "dng_sdk_wrapper.h"
#include <cstdio>
#include <cstdlib>
#include <cstring>

int main(int argc, char **argv) {
  if (argc < 4)
    return 2;
  const bool write = std::strcmp(argv[1], "write") == 0;
  if ((write && argc != 5) ||
      (!write && (argc != 4 || std::strcmp(argv[1], "read") != 0)))
    return 2;
  int w = 0, h = 0, cfa = 0, white = 0, black[36] = {}, areas[16] = {}, ev = 0,
      green = 0, layout = 0;
  float exposure = 0, r = 0, g = 0, b = 0, noise[12] = {};
  char captured[48] = {};
  void *pixels = nullptr;
  initialize_xmp_sdk();
  int code = read_dng_from_disk(argv[2], &pixels, &w, &h, &cfa, &white, black,
                                areas, &ev, &exposure, &r, &g, &b, noise,
                                &green, &layout, captured);
  if (code == 0 && cfa == 2) {
    const size_t n = size_t(w) * size_t(h);
    FILE *f = std::fopen(argv[3], write ? "rb" : "wb");
    if (!f)
      code = 1;
    else {
      const size_t used =
          write ? std::fread(pixels, 2, n, f) : std::fwrite(pixels, 2, n, f);
      if (used != n || (write && std::fgetc(f) != EOF))
        code = 1;
      if (std::fclose(f) != 0)
        code = 1;
    }
    if (code == 0 && write)
      code = write_dng_to_disk(argv[2], argv[4], pixels, w, h, -1);
    if (code == 0) {
      std::printf("%d %d %d", w, h, white);
      for (float x : noise)
        std::printf(" %.9g", x);
      std::puts("");
    }
  } else
    code = 1;
  std::free(pixels);
  terminate_xmp_sdk();
  return code;
}
