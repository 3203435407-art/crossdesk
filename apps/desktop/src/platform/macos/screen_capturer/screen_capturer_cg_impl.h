#ifndef _SCREEN_CAPTURER_CG_IMPL_H_
#define _SCREEN_CAPTURER_CG_IMPL_H_

#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "screen_capturer.h"

namespace crossdesk {

void MacRetainCapturedPixelBuffer(void* owner);
void MacReleaseCapturedPixelBuffer(void* owner);
int MacCopyCapturedPixelBufferToNv12(void* owner, uint8_t* destination,
                                     size_t destination_size);
std::string MacGetDisplayName(CGDirectDisplayID display_id);
bool MacGetOnlineCaptureDisplays(std::vector<CGDirectDisplayID>& displays);

std::unique_ptr<ScreenCapturer> CreateScreenCapturerCg();

}  // namespace crossdesk

#endif
