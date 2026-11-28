#include "screen_capturer_cg_impl.h"

#include "../virtual_display/headless_display.h"

#include <AppKit/AppKit.h>
#include <ApplicationServices/ApplicationServices.h>
#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/graphics/IOGraphicsLib.h>
#include <IOSurface/IOSurface.h>
#include <dlfcn.h>

#include <algorithm>
#include <chrono>
#include <cstring>
#include <limits>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#include "display_info.h"
#include <display_stream_id.h>
#include "privacy_controller.h"
#include "rd_log.h"
#include "sdr_color.h"

using namespace crossdesk;

// Keeps the CGDisplayStream IOSurface pinned for as long as the wrapping
// CVPixelBufferRef remains alive (including async VideoToolbox encoding).
@interface CdIOSurfaceUseGuard : NSObject
- (instancetype)initWithSurface:(IOSurfaceRef)surface;
@end

@implementation CdIOSurfaceUseGuard {
  IOSurfaceRef _surface;
}

- (instancetype)initWithSurface:(IOSurfaceRef)surface {
  self = [super init];
  if (self && surface) {
    _surface = surface;
    CFRetain(_surface);
    IOSurfaceIncrementUseCount(_surface);
  }
  return self;
}

- (void)dealloc {
  if (_surface) {
    IOSurfaceDecrementUseCount(_surface);
    CFRelease(_surface);
    _surface = nullptr;
  }
}

@end

namespace {

// Resolve CGDisplayStream APIs dynamically so this file compiles against modern
// macOS 15+/26+ SDKs (where the headers mark CGDisplayStream obsoleted) while
// running natively on macOS 11.0-13.x.
struct CgDisplayStreamApi {
  static constexpr int32_t kFrameComplete = 0;
  static constexpr int32_t kFrameIdle = 1;
  static constexpr int32_t kFrameBlank = 2;
  static constexpr int32_t kStopped = 3;

  using FrameHandler = void (^)(int32_t status, uint64_t display_time,
                                IOSurfaceRef frame_surface,
                                const void* update_ref);
  using CreateWithQueueFn = CFTypeRef (*)(CGDirectDisplayID display,
                                          size_t output_width,
                                          size_t output_height,
                                          int32_t pixel_format,
                                          CFDictionaryRef properties,
                                          dispatch_queue_t queue,
                                          FrameHandler handler);
  using StartFn = CGError (*)(CFTypeRef stream);
  using StopFn = CGError (*)(CFTypeRef stream);

  CreateWithQueueFn create = nullptr;
  StartFn start = nullptr;
  StopFn stop = nullptr;

  CFStringRef key_show_cursor = nullptr;
  CFStringRef key_min_frame_time = nullptr;
  CFStringRef key_queue_depth = nullptr;
  CFStringRef key_preserve_aspect = nullptr;
  CFStringRef key_ycbcr_matrix = nullptr;
  CFStringRef key_color_space = nullptr;
  CFStringRef matrix_601_4 = nullptr;

  bool loaded = false;

  CgDisplayStreamApi() {
    void* cg = dlopen(
        "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
        RTLD_LAZY | RTLD_LOCAL);
    if (!cg) return;

    create = reinterpret_cast<CreateWithQueueFn>(
        dlsym(cg, "CGDisplayStreamCreateWithDispatchQueue"));
    start = reinterpret_cast<StartFn>(dlsym(cg, "CGDisplayStreamStart"));
    stop = reinterpret_cast<StopFn>(dlsym(cg, "CGDisplayStreamStop"));

    auto load_cfstring = [&](const char* symbol) -> CFStringRef {
      const auto* ptr = static_cast<const CFStringRef*>(dlsym(cg, symbol));
      return ptr ? *ptr : nullptr;
    };

    key_show_cursor = load_cfstring("kCGDisplayStreamShowCursor");
    key_min_frame_time = load_cfstring("kCGDisplayStreamMinimumFrameTime");
    key_queue_depth = load_cfstring("kCGDisplayStreamQueueDepth");
    key_preserve_aspect = load_cfstring("kCGDisplayStreamPreserveAspectRatio");
    key_ycbcr_matrix = load_cfstring("kCGDisplayStreamYCbCrMatrix");
    key_color_space = load_cfstring("kCGDisplayStreamColorSpace");
    matrix_601_4 = load_cfstring("kCGDisplayStreamYCbCrMatrix_ITU_R_601_4");

    loaded = create != nullptr && start != nullptr && stop != nullptr;
  }
};

const CgDisplayStreamApi& GetCgDisplayStreamApi() {
  static const CgDisplayStreamApi api;
  return api;
}

CFTypeRef CopyPixelBufferAttachmentCompat(CVBufferRef buffer, CFStringRef key) {
  if (@available(macOS 12.0, *)) {
    return CVBufferCopyAttachment(buffer, key, nullptr);
  }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  CFTypeRef borrowed = CVBufferGetAttachment(buffer, key, nullptr);
#pragma clang diagnostic pop
  return borrowed ? CFRetain(borrowed) : nullptr;
}

std::string NSStringToUtf8(NSString* value) {
  if (!value || value.length == 0) return "";
  const char* utf8 = value.UTF8String;
  return utf8 ? utf8 : "";
}

std::string GetAppKitDisplayName(CGDirectDisplayID display_id) {
  if (@available(macOS 10.15, *)) {
    @autoreleasepool {
      for (NSScreen* screen in NSScreen.screens) {
        NSNumber* screen_number = screen.deviceDescription[@"NSScreenNumber"];
        if (screen_number && screen_number.unsignedIntValue == display_id) {
          return NSStringToUtf8(screen.localizedName);
        }
      }
    }
  }
  return "";
}

constexpr auto kCgCaptureStartTimeout = std::chrono::seconds(5);

}  // namespace

namespace crossdesk {

void MacRetainCapturedPixelBuffer(void* owner) {
  if (owner) {
    CVPixelBufferRetain(static_cast<CVPixelBufferRef>(owner));
  }
}

void MacReleaseCapturedPixelBuffer(void* owner) {
  if (owner) {
    CVPixelBufferRelease(static_cast<CVPixelBufferRef>(owner));
  }
}

int MacCopyCapturedPixelBufferToNv12(void* owner, uint8_t* destination,
                                     size_t destination_size) {
  auto pixel_buffer = static_cast<CVPixelBufferRef>(owner);
  if (!pixel_buffer || !destination ||
      !CVPixelBufferIsPlanar(pixel_buffer) ||
      CVPixelBufferGetPlaneCount(pixel_buffer) < 2) {
    return -1;
  }
  const OSType pixel_format = CVPixelBufferGetPixelFormatType(pixel_buffer);
  if (pixel_format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
      pixel_format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
    return -1;
  }

  const size_t width = CVPixelBufferGetWidth(pixel_buffer);
  const size_t height = CVPixelBufferGetHeight(pixel_buffer);
  const size_t required_size = width * height * 3U / 2U;
  if (destination_size < required_size ||
      CVPixelBufferLockBaseAddress(pixel_buffer,
                                   kCVPixelBufferLock_ReadOnly) !=
          kCVReturnSuccess) {
    return -1;
  }

  const auto* y_plane = static_cast<const uint8_t*>(
      CVPixelBufferGetBaseAddressOfPlane(pixel_buffer, 0));
  const auto* uv_plane = static_cast<const uint8_t*>(
      CVPixelBufferGetBaseAddressOfPlane(pixel_buffer, 1));
  const size_t y_stride = CVPixelBufferGetBytesPerRowOfPlane(pixel_buffer, 0);
  const size_t uv_stride = CVPixelBufferGetBytesPerRowOfPlane(pixel_buffer, 1);
  int result = 0;
  if (!y_plane || !uv_plane || y_stride < width || uv_stride < width) {
    result = -1;
  } else {
    for (size_t row = 0; row < height; ++row) {
      std::memcpy(destination + row * width, y_plane + row * y_stride, width);
    }
    uint8_t* uv_destination = destination + width * height;
    for (size_t row = 0; row < height / 2U; ++row) {
      std::memcpy(uv_destination + row * width,
                  uv_plane + row * uv_stride, width);
    }
  }
  CVPixelBufferUnlockBaseAddress(pixel_buffer, kCVPixelBufferLock_ReadOnly);
  if (result == 0) {
    CFTypeRef matrix = CopyPixelBufferAttachmentCompat(
        pixel_buffer, kCVImageBufferYCbCrMatrixKey);
    const minirtc::SdrColor color{
        pixel_format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        matrix && CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)};
    if (matrix) CFRelease(matrix);
    color.Normalize(destination, width, height);
  }
  return result;
}

std::string MacGetDisplayName(CGDirectDisplayID display_id) {
  // WindowServer can publish the new ID before NSScreen updates its names.
  if (const char* name = MacHeadlessDisplay::NameFor(display_id)) return name;

  // IODisplayConnect is no longer exposed for some external displays on
  // modern Apple Silicon Macs. NSScreen is the system-owned source for the
  // user-visible name and maps directly to CGDirectDisplayID.
  std::string appkit_name = GetAppKitDisplayName(display_id);
  if (!appkit_name.empty()) return appkit_name;

  // Keep the IOKit path for older macOS versions and display drivers.
  // Use MACH_PORT_NULL (0), equivalent to both kIOMasterPortDefault and
  // kIOMainPortDefault, to avoid referencing the macOS 12+ kIOMainPortDefault
  // symbol on macOS 11.
  io_iterator_t iter = 0;
  io_service_t serv = 0, matched_serv = 0;

  CFMutableDictionaryRef matching = IOServiceMatching("IODisplayConnect");
  if (IOServiceGetMatchingServices(MACH_PORT_NULL, matching, &iter) != KERN_SUCCESS) {
    return "";
  }

  while ((serv = IOIteratorNext(iter)) != 0) {
    CFDictionaryRef info =
        IODisplayCreateInfoDictionary(serv, kIODisplayOnlyPreferredName);
    if (info) {
      CFNumberRef vendorID =
          (CFNumberRef)CFDictionaryGetValue(info, CFSTR(kDisplayVendorID));
      CFNumberRef productID =
          (CFNumberRef)CFDictionaryGetValue(info, CFSTR(kDisplayProductID));
      uint32_t vID = 0, pID = 0;
      if (vendorID && productID &&
          CFNumberGetValue(vendorID, kCFNumberIntType, &vID) &&
          CFNumberGetValue(productID, kCFNumberIntType, &pID) &&
          vID == CGDisplayVendorNumber(display_id) &&
          pID == CGDisplayModelNumber(display_id)) {
        matched_serv = serv;
        CFRelease(info);
        break;
      }
      CFRelease(info);
    }
    IOObjectRelease(serv);
  }
  IOObjectRelease(iter);

  if (!matched_serv) return "";

  CFDictionaryRef display_info =
      IODisplayCreateInfoDictionary(matched_serv, kIODisplayOnlyPreferredName);
  IOObjectRelease(matched_serv);
  if (!display_info) return "";

  CFDictionaryRef product_name_dict = (CFDictionaryRef)CFDictionaryGetValue(
      display_info, CFSTR(kDisplayProductName));
  std::string result;
  if (product_name_dict) {
    CFIndex count = CFDictionaryGetCount(product_name_dict);
    if (count > 0) {
      std::vector<const void*> keys(count);
      std::vector<const void*> values(count);
      CFDictionaryGetKeysAndValues(product_name_dict, keys.data(),
                                   values.data());
      CFStringRef name_ref = (CFStringRef)values[0];
      if (name_ref) {
        CFIndex maxSize = CFStringGetMaximumSizeForEncoding(
                              CFStringGetLength(name_ref),
                              kCFStringEncodingUTF8) +
                          1;
        std::vector<char> buffer(maxSize);
        if (CFStringGetCString(name_ref, buffer.data(), buffer.size(),
                               kCFStringEncodingUTF8)) {
          result = buffer.data();
        }
      }
    }
  }
  CFRelease(display_info);
  return result;
}

bool MacGetOnlineCaptureDisplays(std::vector<CGDirectDisplayID>& displays) {
  uint32_t count = 0;
  if (CGGetOnlineDisplayList(0, nullptr, &count) != kCGErrorSuccess)
    return false;
  displays.resize(count);
  if (!count) return true;
  if (CGGetOnlineDisplayList(count, displays.data(), &count) !=
      kCGErrorSuccess) {
    displays.clear();
    return false;
  }
  displays.resize(count);
  displays.erase(std::remove_if(displays.begin(), displays.end(),
                                [](CGDirectDisplayID id) {
                                  return CGDisplayMirrorsDisplay(id) !=
                                         kCGNullDirectDisplay;
                                }),
                 displays.end());
  return true;
}

}  // namespace crossdesk

class ScreenCapturerCgImpl;

@interface CgDisplayStreamHelper : NSObject
- (instancetype)initWithCapturer:(ScreenCapturerCgImpl*)capturer;
- (void)releaseCapturer;
- (void)scheduleHealthCheck:(uint64_t)session;
- (void)handleFrameWithGeneration:(uint64_t)generation
                           status:(int32_t)status
                          surface:(IOSurfaceRef)surface;
@end

class ScreenCapturerCgImpl : public ScreenCapturer {
 public:
  ScreenCapturerCgImpl();
  ScreenCapturerCgImpl(const ScreenCapturerCgImpl&) = delete;
  ScreenCapturerCgImpl& operator=(const ScreenCapturerCgImpl&) = delete;
  ~ScreenCapturerCgImpl() override;

  int Init(const int fps, cb_desktop_data cb) override;
  void SetCaptureFrameRate(int fps) override;
  void SetPrivacyController(PrivacyController* privacy) override {
    privacy_ = privacy;
  }
  int Start(bool show_cursor) override;
  int SwitchTo(int monitor_index) override;
  int Destroy() override;
  int Stop() override;
  int Pause(int monitor_index) override {
    (void)monitor_index;
    return 0;
  }
  int Resume(int monitor_index) override {
    (void)monitor_index;
    return 0;
  }

  std::vector<DisplayInfo> GetDisplayInfoList() override {
    std::lock_guard<std::mutex> lock(lock_);
    auto displays = display_info_list_;
    if (capture_requested_ && !stream_running_ && !displays.empty()) {
      auto& target = displays[current_monitor_index_];
      target = DisplayInfo(nullptr, target.name, false, 0, 0, 0, 0);
    }
    return displays;
  }

  int ResetToInitialMonitor() override;
  bool RefreshIdleDisplays(const std::function<bool(size_t)>& accept) override;

  void ScreenParametersChanged();
  bool CheckCaptureHealth(uint64_t session);
  void OnDisplayStreamFrame(uint64_t generation, int32_t status,
                            IOSurfaceRef surface);

 private:
  using Clock = std::chrono::steady_clock;

  void SetCaptureDisplays(const std::vector<CGDirectDisplayID>& display_ids);
  void StartOrReconfigureCapturer();
  void RecoverCapture(uint64_t generation, const std::string& reason);
  void StopStreamObject(CFTypeRef stream);

  std::vector<DisplayInfo> display_info_list_;
  std::map<int, CGDirectDisplayID> display_id_map_;
  int fps_ = 60;
  bool show_cursor_ = false;
  bool capture_requested_ = false;
  bool stream_running_ = false;
  bool received_frame_ = false;
  bool recovery_pending_ = false;
  unsigned recovery_attempt_ = 0;
  uint64_t capture_session_ = 0;
  uint64_t configuration_generation_ = 0;
  Clock::time_point capture_attempt_started_{};
  Clock::time_point suspended_since_{};
  Clock::time_point next_recovery_{};
  Clock::time_point refresh_displays_after_{};

  bool invalid_stream_id_logged_ = false;
  bool native_output_logged_ = false;
  PrivacyController* privacy_ = nullptr;

  CgDisplayStreamHelper* __strong helper_ = nil;
  dispatch_queue_t frame_queue_ = nil;
  CFTypeRef stream_ = nullptr;
  cb_desktop_data on_data_ = nullptr;
  std::mutex lock_;

  CGDirectDisplayID current_display_ = kCGNullDirectDisplay;
  int initial_monitor_index_ = 0;
  int current_monitor_index_ = 0;
  std::string current_stream_id_;
};

@implementation CgDisplayStreamHelper {
  std::mutex _capturer_lock;
  ScreenCapturerCgImpl* _capturer;
  dispatch_queue_t _completion_queue;
}

- (instancetype)initWithCapturer:(ScreenCapturerCgImpl*)capturer {
  self = [super init];
  if (self) {
    _capturer = capturer;
    _completion_queue = dispatch_queue_create(
        "CrossDesk.CGDisplayStream.Completions", DISPATCH_QUEUE_SERIAL);
    [NSNotificationCenter.defaultCenter
        addObserver:self
           selector:@selector(screenParametersChanged:)
               name:NSApplicationDidChangeScreenParametersNotification
             object:nil];
  }
  return self;
}

- (void)scheduleHealthCheck:(uint64_t)session {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                 _completion_queue, ^{
                   std::lock_guard<std::mutex> lock(self->_capturer_lock);
                   if (self->_capturer &&
                       self->_capturer->CheckCaptureHealth(session)) {
                     [self scheduleHealthCheck:session];
                   }
                 });
}

- (void)screenParametersChanged:(NSNotification*)notification {
  (void)notification;
  dispatch_async(_completion_queue, ^{
    std::lock_guard<std::mutex> lock(self->_capturer_lock);
    if (self->_capturer) self->_capturer->ScreenParametersChanged();
  });
}

- (void)handleFrameWithGeneration:(uint64_t)generation
                           status:(int32_t)status
                          surface:(IOSurfaceRef)surface {
  std::lock_guard<std::mutex> lock(_capturer_lock);
  if (_capturer) {
    _capturer->OnDisplayStreamFrame(generation, status, surface);
  }
}

- (void)releaseCapturer {
  [NSNotificationCenter.defaultCenter removeObserver:self];
  std::lock_guard<std::mutex> lock(_capturer_lock);
  _capturer = nullptr;
}

@end

ScreenCapturerCgImpl::ScreenCapturerCgImpl() {
  helper_ = [[CgDisplayStreamHelper alloc] initWithCapturer:this];
  frame_queue_ = dispatch_queue_create("CrossDesk.CGDisplayStream.Frames",
                                       DISPATCH_QUEUE_SERIAL);
}

ScreenCapturerCgImpl::~ScreenCapturerCgImpl() { Destroy(); }

void ScreenCapturerCgImpl::StopStreamObject(CFTypeRef stream) {
  if (!stream) return;
  // CGDisplayStreamStop may wait for an in-flight frame handler on
  // frame_queue_, while callers such as ScreenParametersChanged/CheckCaptureHealth
  // hold helper_._capturer_lock. Dispatch teardown asynchronously after the
  // caller has already bumped configuration_generation_ to avoid lock inversion.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    const auto& api = GetCgDisplayStreamApi();
    if (api.stop) {
      api.stop(stream);
    }
    CFRelease(stream);
  });
}

int ScreenCapturerCgImpl::Init(const int fps, cb_desktop_data cb) {
  if (!cb) {
    LOG_ERROR("Screen capturer callback is null");
    return -1;
  }

  if (!GetCgDisplayStreamApi().loaded) {
    LOG_ERROR("CGDisplayStream API is unavailable on this macOS version");
    return -1;
  }

  on_data_ = cb;
  fps_ = fps > 0 ? fps : 60;
  native_output_logged_ = false;

  if (@available(macOS 10.15, *)) {
    if (!CGPreflightScreenCaptureAccess()) {
      LOG_ERROR("Screen recording permission not granted");
      return -1;
    }
  }

  std::vector<CGDirectDisplayID> display_ids;
  if (!MacGetOnlineCaptureDisplays(display_ids)) {
    LOG_WARN("CoreGraphics online display enumeration failed");
  } else {
    const CGDirectDisplayID primary = CGMainDisplayID();
    if (CGDisplayIsBuiltin(primary) == 1 && CGDisplayIsOnline(primary) == 1 &&
        CGDisplayMirrorsDisplay(primary) == kCGNullDirectDisplay &&
        std::find(display_ids.begin(), display_ids.end(), primary) ==
            display_ids.end()) {
      display_ids.insert(display_ids.begin(), primary);
    }
  }

  std::lock_guard<std::mutex> lock(lock_);
  SetCaptureDisplays(display_ids);
  return 0;
}

void ScreenCapturerCgImpl::SetCaptureDisplays(
    const std::vector<CGDirectDisplayID>& display_ids) {
  display_info_list_.clear();
  display_id_map_.clear();
  if (display_ids.empty()) {
    display_id_map_[0] = kCGNullDirectDisplay;
    display_info_list_.emplace_back(nullptr, MakeDisplayStreamId(0), true, 0, 0,
                                    0, 0);
  }
  for (CGDirectDisplayID display_id : display_ids) {
    CGRect bounds = CGDisplayBounds(display_id);
    bool is_primary = CGDisplayIsMain(display_id);

    std::string name = MacGetDisplayName(display_id);
    if (name.empty()) {
      name = MakeDisplayStreamId(display_info_list_.size());
    }

    LOG_INFO("macOS display discovered (CGDisplayStream): index={}, "
             "display_id={}, name='{}'",
             display_info_list_.size(), display_id, name);

    DisplayInfo info((void*)(uintptr_t)display_id, name, is_primary,
                     static_cast<int>(bounds.origin.x),
                     static_cast<int>(bounds.origin.y),
                     static_cast<int>(bounds.origin.x + bounds.size.width),
                     static_cast<int>(bounds.origin.y + bounds.size.height));

    display_info_list_.push_back(info);
    display_id_map_[display_info_list_.size() - 1] = display_id;
  }

  initial_monitor_index_ = 0;
  current_monitor_index_ = initial_monitor_index_;
  current_display_ = display_id_map_[current_monitor_index_];
  current_stream_id_ = MakeDisplayStreamId(current_monitor_index_);
}

bool ScreenCapturerCgImpl::RefreshIdleDisplays(
    const std::function<bool(size_t)>& accept) {
  std::lock_guard<std::mutex> lock(lock_);
  const auto now = Clock::now();
  if (capture_requested_ || refresh_displays_after_ == Clock::time_point{} ||
      now < refresh_displays_after_) {
    return false;
  }

  refresh_displays_after_ = now + std::chrono::seconds(1);
  std::vector<CGDirectDisplayID> ids;
  if (!MacGetOnlineCaptureDisplays(ids) ||
      !accept(std::max<size_t>(1, ids.size()))) {
    return false;
  }
  for (size_t slot = 0; slot < ids.size() && slot < display_info_list_.size();
       ++slot) {
    const auto previous = display_id_map_.at(slot);
    const auto found = std::find(ids.begin(), ids.end(), previous);
    if (found != ids.end()) std::iter_swap(ids.begin() + slot, found);
  }
  SetCaptureDisplays(ids);
  refresh_displays_after_ = {};
  return true;
}

int ScreenCapturerCgImpl::Start(bool show_cursor) {
  CgDisplayStreamHelper* helper = nil;
  uint64_t session = 0;
  {
    std::lock_guard<std::mutex> lock(lock_);
    if (display_info_list_.empty() || !helper_) {
      LOG_ERROR("Cannot start CGDisplayStream capturer: display info not "
                "initialized");
      return -1;
    }
    if (capture_requested_) return 0;
    show_cursor_ = show_cursor;
    capture_requested_ = true;
    stream_running_ = false;
    received_frame_ = false;
    recovery_pending_ = false;
    recovery_attempt_ = 0;
    suspended_since_ = {};
    capture_attempt_started_ = Clock::now();
    session = ++capture_session_;
    helper = helper_;
    invalid_stream_id_logged_ = false;
    native_output_logged_ = false;
  }
  [helper scheduleHealthCheck:session];
  StartOrReconfigureCapturer();
  return 0;
}

int ScreenCapturerCgImpl::SwitchTo(int monitor_index) {
  bool should_reconfigure = false;
  {
    std::lock_guard<std::mutex> lock(lock_);
    auto display_it = display_id_map_.find(monitor_index);
    if (display_it == display_id_map_.end() || monitor_index < 0 ||
        monitor_index >= static_cast<int>(display_info_list_.size())) {
      LOG_WARN("SwitchTo skipped, invalid monitor_index={}, displays={}",
               monitor_index, display_id_map_.size());
      return -1;
    }
    current_monitor_index_ = monitor_index;
    current_display_ = display_it->second;
    current_stream_id_ = MakeDisplayStreamId(monitor_index);
    should_reconfigure = capture_requested_;
  }
  if (should_reconfigure) {
    StartOrReconfigureCapturer();
  }
  return 0;
}

int ScreenCapturerCgImpl::ResetToInitialMonitor() {
  const int target = initial_monitor_index_;
  bool should_reconfigure = false;
  {
    std::lock_guard<std::mutex> lock(lock_);
    if (display_info_list_.empty()) return -1;
    auto display_it = display_id_map_.find(target);
    if (display_it == display_id_map_.end()) {
      LOG_WARN("ResetToInitialMonitor skipped, invalid monitor_index={}",
               target);
      return -1;
    }
    const CGDirectDisplayID target_display = display_it->second;
    if (current_display_ == target_display &&
        current_monitor_index_ == target) {
      return 0;
    }
    current_monitor_index_ = target;
    current_display_ = target_display;
    current_stream_id_ = MakeDisplayStreamId(target);
    should_reconfigure = capture_requested_ && stream_ != nullptr;
  }
  if (should_reconfigure) {
    StartOrReconfigureCapturer();
  }
  return 0;
}

void ScreenCapturerCgImpl::SetCaptureFrameRate(int fps) {
  bool should_reconfigure = false;
  {
    std::lock_guard<std::mutex> lock(lock_);
    if (fps <= 0 || fps_ == fps) return;
    fps_ = fps;
    should_reconfigure = capture_requested_;
  }
  if (should_reconfigure) {
    StartOrReconfigureCapturer();
  }
}

int ScreenCapturerCgImpl::Stop() {
  CFTypeRef old_stream = nullptr;
  PrivacyController* privacy = nullptr;
  {
    std::lock_guard<std::mutex> lock(lock_);
    capture_requested_ = false;
    stream_running_ = false;
    received_frame_ = false;
    recovery_pending_ = false;
    recovery_attempt_ = 0;
    suspended_since_ = {};
    ++capture_session_;
    ++configuration_generation_;
    old_stream = stream_;
    stream_ = nullptr;
    privacy = privacy_;
  }
  if (old_stream) {
    LOG_INFO("Stopping CGDisplayStream");
    StopStreamObject(old_stream);
  }
  if (privacy) privacy->CaptureChanged(false);
  return 0;
}

int ScreenCapturerCgImpl::Destroy() {
  Stop();
  CgDisplayStreamHelper* helper_to_release = nil;
  {
    std::lock_guard<std::mutex> lock(lock_);
    current_display_ = kCGNullDirectDisplay;
    current_stream_id_.clear();
    on_data_ = nullptr;
    helper_to_release = helper_;
    helper_ = nil;
  }
  [helper_to_release releaseCapturer];
  return 0;
}

void ScreenCapturerCgImpl::ScreenParametersChanged() {
  {
    std::lock_guard<std::mutex> lock(lock_);
    refresh_displays_after_ = Clock::now() + std::chrono::seconds(2);
  }
  StartOrReconfigureCapturer();
}

void ScreenCapturerCgImpl::StartOrReconfigureCapturer() {
  const auto& api = GetCgDisplayStreamApi();
  if (!api.loaded) return;

  CFTypeRef old_stream = nullptr;
  CgDisplayStreamHelper* local_helper = nil;
  dispatch_queue_t queue = nil;
  uint64_t generation = 0;
  CGDirectDisplayID target_display = kCGNullDirectDisplay;
  bool show_cursor = false;
  int fps = 60;

  std::vector<CGDirectDisplayID> online_displays;
  MacGetOnlineCaptureDisplays(online_displays);

  {
    std::lock_guard<std::mutex> lock(lock_);
    if (!capture_requested_ || recovery_pending_ || !helper_) return;

    generation = ++configuration_generation_;
    old_stream = stream_;
    stream_ = nullptr;
    stream_running_ = false;
    received_frame_ = false;
    suspended_since_ = {};
    capture_attempt_started_ = Clock::now();
    local_helper = helper_;
    queue = frame_queue_;
    show_cursor = show_cursor_;
    fps = fps_;

    int logical_index = current_monitor_index_;
    if (logical_index < 0 ||
        logical_index >= static_cast<int>(display_info_list_.size())) {
      logical_index = 0;
    }

    const bool current_online =
        current_display_ && CGDisplayIsOnline(current_display_) == 1;
    const CGDirectDisplayID mirror_source = current_online
        ? CGDisplayMirrorsDisplay(current_display_)
        : kCGNullDirectDisplay;

    for (CGDirectDisplayID id : online_displays) {
      if (mirror_source != kCGNullDirectDisplay && mirror_source == id) {
        target_display = id;
        break;
      }
      if (current_display_ != kCGNullDirectDisplay && current_display_ == id) {
        target_display = id;
      }
    }
    if (target_display == kCGNullDirectDisplay &&
        mirror_source == kCGNullDirectDisplay && !online_displays.empty()) {
      const bool waking_panel =
          current_online && CGDisplayIsBuiltin(current_display_) == 1;
      if (!waking_panel) {
        const size_t slot = static_cast<size_t>(logical_index);
        target_display = slot < online_displays.size() ? online_displays[slot]
                                                       : online_displays.front();
      }
    }

    if (target_display != kCGNullDirectDisplay) {
      auto& info = display_info_list_[logical_index];
      const std::string stable_stream_id = ResolveDisplayStreamId(
          current_stream_id_.c_str(), display_info_list_.size(), logical_index);
      if (stable_stream_id.empty()) {
        target_display = kCGNullDirectDisplay;
      } else {
        current_monitor_index_ = logical_index;
        if (target_display != mirror_source) current_display_ = target_display;
        current_stream_id_ = stable_stream_id;

        CGRect bounds = CGDisplayBounds(target_display);
        info.handle = (void*)(uintptr_t)target_display;
        info.is_primary = CGDisplayIsMain(target_display);
        info.left = static_cast<int>(bounds.origin.x);
        info.top = static_cast<int>(bounds.origin.y);
        info.right = static_cast<int>(bounds.origin.x + bounds.size.width);
        info.bottom = static_cast<int>(bounds.origin.y + bounds.size.height);
        info.width = info.right - info.left;
        info.height = info.bottom - info.top;
        const std::string refreshed_name = MacGetDisplayName(target_display);
        if (!refreshed_name.empty()) {
          info.name = refreshed_name;
        }
      }
    }
  }

  if (old_stream) {
    StopStreamObject(old_stream);
  }

  if (@available(macOS 10.15, *)) {
    if (!CGPreflightScreenCaptureAccess()) {
      RecoverCapture(generation, "Screen recording permission not granted");
      return;
    }
  }

  if (target_display == kCGNullDirectDisplay) {
    RecoverCapture(generation, "Failed to find valid display");
    return;
  }

  size_t pixel_width = 0;
  size_t pixel_height = 0;
  CGDisplayModeRef mode = CGDisplayCopyDisplayMode(target_display);
  if (mode) {
    pixel_width = CGDisplayModeGetPixelWidth(mode);
    pixel_height = CGDisplayModeGetPixelHeight(mode);
    CGDisplayModeRelease(mode);
  }
  if (pixel_width == 0 || pixel_height == 0) {
    CGRect bounds = CGDisplayBounds(target_display);
    pixel_width = static_cast<size_t>(std::max<CGFloat>(0, bounds.size.width));
    pixel_height = static_cast<size_t>(std::max<CGFloat>(0, bounds.size.height));
  }
  // NV12 (420v) requires even dimensions.
  pixel_width &= ~size_t(1);
  pixel_height &= ~size_t(1);
  if (pixel_width < 2 || pixel_height < 2) {
    RecoverCapture(generation, "Display has invalid capture dimensions");
    return;
  }

  CFMutableDictionaryRef properties = CFDictionaryCreateMutable(
      kCFAllocatorDefault, 8, &kCFTypeDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks);
  if (!properties) {
    RecoverCapture(generation, "Failed to allocate CGDisplayStream properties");
    return;
  }

  if (api.key_show_cursor) {
    CFDictionarySetValue(properties, api.key_show_cursor,
                         show_cursor ? kCFBooleanTrue : kCFBooleanFalse);
  }
  if (api.key_preserve_aspect) {
    CFDictionarySetValue(properties, api.key_preserve_aspect, kCFBooleanTrue);
  }
  if (api.key_min_frame_time && fps > 0) {
    double min_frame_time = 1.0 / static_cast<double>(fps);
    CFNumberRef frame_time =
        CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &min_frame_time);
    if (frame_time) {
      CFDictionarySetValue(properties, api.key_min_frame_time, frame_time);
      CFRelease(frame_time);
    }
  }
  if (api.key_queue_depth) {
    int queue_depth = 4;
    CFNumberRef depth_num =
        CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &queue_depth);
    if (depth_num) {
      CFDictionarySetValue(properties, api.key_queue_depth, depth_num);
      CFRelease(depth_num);
    }
  }
  if (api.key_ycbcr_matrix && api.matrix_601_4) {
    CFDictionarySetValue(properties, api.key_ycbcr_matrix, api.matrix_601_4);
  }
  if (api.key_color_space) {
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (srgb) {
      CFDictionarySetValue(properties, api.key_color_space, srgb);
      CGColorSpaceRelease(srgb);
    }
  }

  CFTypeRef new_stream = api.create(
      target_display, pixel_width, pixel_height,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, properties, queue,
      ^(int32_t status, uint64_t display_time, IOSurfaceRef frame_surface,
        const void* update_ref) {
        (void)display_time;
        (void)update_ref;
        [local_helper handleFrameWithGeneration:generation
                                         status:status
                                        surface:frame_surface];
      });
  CFRelease(properties);

  if (!new_stream) {
    RecoverCapture(generation, "CGDisplayStreamCreateWithDispatchQueue failed");
    return;
  }

  const CGError start_err = api.start(new_stream);
  if (start_err != kCGErrorSuccess) {
    CFRelease(new_stream);
    RecoverCapture(generation, "CGDisplayStreamStart failed: " +
                                   std::to_string(start_err));
    return;
  }

  bool discard = false;
  PrivacyController* privacy = nullptr;
  {
    std::lock_guard<std::mutex> lock(lock_);
    if (!capture_requested_ || generation != configuration_generation_) {
      discard = true;
    } else {
      stream_ = new_stream;
      stream_running_ = true;
      privacy = privacy_;
    }
  }

  if (discard) {
    StopStreamObject(new_stream);
    return;
  }
  if (privacy) privacy->CaptureChanged(true);
  LOG_INFO("CGDisplayStream started: display_id={}, size={}x{}, fps={}",
           target_display, pixel_width, pixel_height, fps);
}

void ScreenCapturerCgImpl::RecoverCapture(uint64_t generation,
                                          const std::string& reason) {
  CFTypeRef old_stream = nullptr;
  PrivacyController* privacy = nullptr;
  {
    std::lock_guard<std::mutex> lock(lock_);
    if (!capture_requested_ || generation != configuration_generation_) return;
    old_stream = stream_;
    stream_ = nullptr;
    stream_running_ = false;
    received_frame_ = false;
    suspended_since_ = {};
    ++configuration_generation_;
    recovery_pending_ = true;
    const auto delay = std::chrono::seconds(
        std::min(1u << std::min(recovery_attempt_, 3u), 5u));
    recovery_attempt_ = std::min(recovery_attempt_ + 1, 4u);
    next_recovery_ = Clock::now() + delay;
    privacy = privacy_;
    LOG_WARN("CGDisplayStream recovery: {}; retry in {} s", reason,
             delay.count());
  }
  if (old_stream) {
    StopStreamObject(old_stream);
  }
  if (privacy) {
    privacy->Fail(reason);
    privacy->CaptureChanged(false);
  }
}

bool ScreenCapturerCgImpl::CheckCaptureHealth(uint64_t session) {
  uint64_t generation = 0;
  bool retry = false;
  const char* failure = nullptr;
  {
    std::lock_guard<std::mutex> lock(lock_);
    if (!capture_requested_ || session != capture_session_) return false;
    generation = configuration_generation_;
    const auto now = Clock::now();
    if (recovery_pending_) {
      if (now >= next_recovery_) {
        recovery_pending_ = false;
        capture_attempt_started_ = now;
        retry = true;
      }
    } else if ((!stream_running_ || !received_frame_) &&
               now - capture_attempt_started_ >= kCgCaptureStartTimeout) {
      failure = "CGDisplayStream did not deliver its first frame";
    } else if (suspended_since_ != Clock::time_point{} &&
               now - suspended_since_ >= kCgCaptureStartTimeout) {
      failure = "CGDisplayStream frame updates remained blank";
    }
  }
  if (failure) RecoverCapture(generation, failure);
  if (retry) StartOrReconfigureCapturer();
  return true;
}

void ScreenCapturerCgImpl::OnDisplayStreamFrame(uint64_t generation,
                                                int32_t status,
                                                IOSurfaceRef surface) {
  if (status == CgDisplayStreamApi::kStopped) {
    RecoverCapture(generation, "CGDisplayStream stopped unexpectedly");
    return;
  }
  if (status == CgDisplayStreamApi::kFrameBlank) {
    std::lock_guard<std::mutex> lock(lock_);
    if (capture_requested_ && generation == configuration_generation_ &&
        suspended_since_ == Clock::time_point{}) {
      suspended_since_ = Clock::now();
    }
    return;
  }
  if (status != CgDisplayStreamApi::kFrameComplete || !surface) {
    return;
  }

  @autoreleasepool {
    CdIOSurfaceUseGuard* use_guard =
        [[CdIOSurfaceUseGuard alloc] initWithSurface:surface];
    CVPixelBufferRef pixel_buffer = nullptr;
    const CVReturn cv_status = CVPixelBufferCreateWithIOSurface(
        kCFAllocatorDefault, surface, nullptr, &pixel_buffer);
    if (cv_status != kCVReturnSuccess || !pixel_buffer) {
      LOG_ERROR("CVPixelBufferCreateWithIOSurface failed: {}", cv_status);
      return;
    }

    // Bind the IOSurface use-count guard to the CVPixelBuffer lifetime so the
    // surface is never recycled by CGDisplayStream while VideoToolbox holds it.
    CVBufferSetAttachment(pixel_buffer, CFSTR("CrossDeskIOSurfaceUseGuard"),
                          (__bridge CFTypeRef)use_guard,
                          kCVAttachmentMode_ShouldNotPropagate);
    CFTypeRef existing_matrix = CopyPixelBufferAttachmentCompat(
        pixel_buffer, kCVImageBufferYCbCrMatrixKey);
    if (existing_matrix) {
      CFRelease(existing_matrix);
    } else {
      CVBufferSetAttachment(pixel_buffer, kCVImageBufferYCbCrMatrixKey,
                            kCVImageBufferYCbCrMatrix_ITU_R_601_4,
                            kCVAttachmentMode_ShouldPropagate);
    }

    const size_t width = CVPixelBufferGetWidth(pixel_buffer);
    const size_t height = CVPixelBufferGetHeight(pixel_buffer);
    const OSType pixel_format = CVPixelBufferGetPixelFormatType(pixel_buffer);
    if (width == 0 || height == 0 || (width & 1U) != 0 || (height & 1U) != 0 ||
        !CVPixelBufferIsPlanar(pixel_buffer) ||
        CVPixelBufferGetPlaneCount(pixel_buffer) < 2 ||
        (pixel_format != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange &&
         pixel_format != kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)) {
      LOG_ERROR("Invalid CGDisplayStream CVPixelBuffer: width={}, height={}, "
                "format={}, planes={}",
                width, height, pixel_format,
                CVPixelBufferGetPlaneCount(pixel_buffer));
      CVPixelBufferRelease(pixel_buffer);
      return;
    }

    const size_t required_size = width * height * 3U / 2U;
    if (required_size >
        static_cast<size_t>((std::numeric_limits<int>::max)())) {
      LOG_ERROR("Captured frame is too large: {} bytes", required_size);
      CVPixelBufferRelease(pixel_buffer);
      return;
    }

    cb_desktop_data callback;
    std::string stream_id;
    bool log_native_output = false;
    {
      std::lock_guard<std::mutex> lock(lock_);
      if (!on_data_ || !capture_requested_ ||
          generation != configuration_generation_) {
        CVPixelBufferRelease(pixel_buffer);
        return;
      }
      stream_id = ResolveDisplayStreamId(current_stream_id_.c_str(),
                                         display_info_list_.size(),
                                         current_monitor_index_);
      if (stream_id.empty()) {
        if (!invalid_stream_id_logged_) {
          LOG_ERROR("Dropping macOS frames without a registered stream id, "
                    "display_id={}",
                    current_display_);
          invalid_stream_id_logged_ = true;
        }
        CVPixelBufferRelease(pixel_buffer);
        return;
      }
      invalid_stream_id_logged_ = false;
      received_frame_ = true;
      suspended_since_ = {};
      recovery_attempt_ = 0;
      callback = on_data_;
      if (!native_output_logged_) {
        native_output_logged_ = true;
        log_native_output = true;
      }
    }

    MiniRtcNativeVideoFrame native_frame{};
    native_frame.struct_size = sizeof(native_frame);
    native_frame.type = MiniRtcNativeVideoFrameCVPixelBuffer;
    native_frame.width = static_cast<uint32_t>(width);
    native_frame.height = static_cast<uint32_t>(height);
    native_frame.payload.cv_pixel_buffer = pixel_buffer;
    native_frame.owner = pixel_buffer;
    native_frame.retain = &MacRetainCapturedPixelBuffer;
    native_frame.release = &MacReleaseCapturedPixelBuffer;
    native_frame.copy_to_nv12 = &MacCopyCapturedPixelBufferToNv12;
    if (log_native_output) {
      LOG_INFO("macOS CGDisplayStream native CVPixelBuffer output enabled");
    }
    callback(nullptr, static_cast<int>(required_size), static_cast<int>(width),
             static_cast<int>(height), stream_id.c_str(), &native_frame);
    CVPixelBufferRelease(pixel_buffer);
  }
}

namespace crossdesk {

std::unique_ptr<ScreenCapturer> CreateScreenCapturerCg() {
  return std::make_unique<ScreenCapturerCgImpl>();
}

}  // namespace crossdesk
