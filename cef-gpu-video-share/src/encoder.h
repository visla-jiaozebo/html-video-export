#pragma once
#include <IOSurface/IOSurface.h>
class Encoder {
 public:
  Encoder(const char* output, int width, int height, int fps);
  ~Encoder();
  bool ok() const;
  bool append(IOSurfaceRef surface, int index);
  bool finish();
 private:
  struct Impl; Impl* p_;
};
