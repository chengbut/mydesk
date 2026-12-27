#include "input_injector_plugin.h"

// NOMINMAX is defined by the runner CMakeLists, but guard anyway so that
// std::min/std::max below are never replaced by the Windows macros.
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace {

using flutter::EncodableMap;
using flutter::EncodableValue;

// ---------------------------------------------------------------------------
// EncodableMap accessors. Dart numbers may arrive as int32/int64/double
// depending on the value, so accept all three.
// ---------------------------------------------------------------------------

const EncodableValue* Find(const EncodableMap& map, const char* key) {
  auto it = map.find(EncodableValue(std::string(key)));
  if (it == map.end()) {
    return nullptr;
  }
  return &it->second;
}

bool GetString(const EncodableMap& map, const char* key, std::string* out) {
  const EncodableValue* value = Find(map, key);
  if (value == nullptr) {
    return false;
  }
  const std::string* str = std::get_if<std::string>(value);
  if (str == nullptr) {
    return false;
  }
  *out = *str;
  return true;
}

bool GetDouble(const EncodableMap& map, const char* key, double* out) {
  const EncodableValue* value = Find(map, key);
  if (value == nullptr) {
    return false;
  }
  if (const double* d = std::get_if<double>(value)) {
    *out = *d;
    return true;
  }
  if (const int32_t* i = std::get_if<int32_t>(value)) {
    *out = static_cast<double>(*i);
    return true;
  }
  if (const int64_t* i = std::get_if<int64_t>(value)) {
    *out = static_cast<double>(*i);
    return true;
  }
  return false;
}

std::string ToLower(std::string s) {
  std::transform(s.begin(), s.end(), s.begin(),
                 [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
  return s;
}

// ---------------------------------------------------------------------------
// SendInput helpers
// ---------------------------------------------------------------------------

bool SendInputs(std::vector<INPUT>* inputs) {
  if (inputs->empty()) {
    return false;
  }
  UINT sent = ::SendInput(static_cast<UINT>(inputs->size()), inputs->data(),
                          static_cast<int>(sizeof(INPUT)));
  return sent == inputs->size();
}

INPUT MouseInput(DWORD flags, LONG dx, LONG dy, DWORD mouse_data) {
  INPUT input{};
  input.type = INPUT_MOUSE;
  input.mi.dx = dx;
  input.mi.dy = dy;
  input.mi.mouseData = mouse_data;
  input.mi.dwFlags = flags;
  input.mi.time = 0;
  input.mi.dwExtraInfo = 0;
  return input;
}

// Absolute move in 0..1 normalized coordinates. Without
// MOUSEEVENTF_VIRTUALDESK this maps onto the primary monitor, which is
// what getDisplayMedia shares by default.
INPUT AbsoluteMove(double x, double y) {
  double cx = std::min(1.0, std::max(0.0, x));
  double cy = std::min(1.0, std::max(0.0, y));
  LONG dx = static_cast<LONG>(std::lround(cx * 65535.0));
  LONG dy = static_cast<LONG>(std::lround(cy * 65535.0));
  return MouseInput(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, dx, dy, 0);
}

bool ButtonFlags(const EncodableMap& event, DWORD* down_flag, DWORD* up_flag) {
  std::string button = "left";
  double button_index = -1;
  if (!GetString(event, "button", &button) &&
      GetDouble(event, "button", &button_index)) {
    if (button_index == 1) {
      button = "middle";
    } else if (button_index == 2) {
      button = "right";
    } else {
      button = "left";
    }
  }
  button = ToLower(button);
  if (button == "left" || button == "primary") {
    *down_flag = MOUSEEVENTF_LEFTDOWN;
    *up_flag = MOUSEEVENTF_LEFTUP;
  } else if (button == "right" || button == "secondary") {
    *down_flag = MOUSEEVENTF_RIGHTDOWN;
    *up_flag = MOUSEEVENTF_RIGHTUP;
  } else if (button == "middle") {
    *down_flag = MOUSEEVENTF_MIDDLEDOWN;
    *up_flag = MOUSEEVENTF_MIDDLEUP;
  } else {
    return false;
  }
  return true;
}

bool InjectMouse(const EncodableMap& event, const std::string& type) {
  double x = 0;
  double y = 0;
  bool has_pos = GetDouble(event, "x", &x) && GetDouble(event, "y", &y);

  std::vector<INPUT> inputs;
  if (type == "move") {
    if (!has_pos) {
      return false;
    }
    inputs.push_back(AbsoluteMove(x, y));
  } else if (type == "down" || type == "up" || type == "click") {
    DWORD down_flag = 0;
    DWORD up_flag = 0;
    if (!ButtonFlags(event, &down_flag, &up_flag)) {
      return false;
    }
    if (has_pos) {
      inputs.push_back(AbsoluteMove(x, y));
    }
    if (type == "down" || type == "click") {
      inputs.push_back(MouseInput(down_flag, 0, 0, 0));
    }
    if (type == "up" || type == "click") {
      inputs.push_back(MouseInput(up_flag, 0, 0, 0));
    }
  } else if (type == "wheel" || type == "scroll") {
    // deltaY/deltaX are in wheel notches (1 notch = WHEEL_DELTA).
    // Positive deltaY scrolls up (away from the user), matching the
    // Windows convention; senders using browser-style deltas must negate.
    double delta_y = 0;
    double delta_x = 0;
    if (!GetDouble(event, "deltaY", &delta_y)) {
      GetDouble(event, "delta", &delta_y);
    }
    GetDouble(event, "deltaX", &delta_x);
    if (delta_y == 0 && delta_x == 0) {
      return false;
    }
    if (has_pos) {
      inputs.push_back(AbsoluteMove(x, y));
    }
    if (delta_y != 0) {
      LONG amount = static_cast<LONG>(std::lround(delta_y * WHEEL_DELTA));
      inputs.push_back(MouseInput(MOUSEEVENTF_WHEEL, 0, 0,
                                  static_cast<DWORD>(amount)));
    }
    if (delta_x != 0) {
      LONG amount = static_cast<LONG>(std::lround(delta_x * WHEEL_DELTA));
      inputs.push_back(MouseInput(MOUSEEVENTF_HWHEEL, 0, 0,
                                  static_cast<DWORD>(amount)));
    }
  } else {
    return false;
  }
  return SendInputs(&inputs);
}

// ---------------------------------------------------------------------------
// Keyboard
// ---------------------------------------------------------------------------

bool IsExtendedKey(WORD vk) {
  switch (vk) {
    case VK_RCONTROL:
    case VK_RMENU:
    case VK_INSERT:
    case VK_DELETE:
    case VK_HOME:
    case VK_END:
    case VK_PRIOR:  // PageUp
    case VK_NEXT:   // PageDown
    case VK_LEFT:
    case VK_RIGHT:
    case VK_UP:
    case VK_DOWN:
    case VK_NUMLOCK:
    case VK_DIVIDE:
    case VK_LWIN:
    case VK_RWIN:
    case VK_APPS:
      return true;
    default:
      return false;
  }
}

// Resolves a key name ("Enter", "ArrowLeft", "F5", "a", "7", ...) to a
// virtual-key code. Returns 0 when unknown.
WORD VirtualKeyForName(const std::string& raw_name) {
  if (raw_name.size() == 1) {
    unsigned char c = static_cast<unsigned char>(raw_name[0]);
    if (std::isalpha(c)) {
      return static_cast<WORD>(std::toupper(c));
    }
    if (std::isdigit(c)) {
      return static_cast<WORD>(c);
    }
    if (c == ' ') {
      return static_cast<WORD>(VK_SPACE);
    }
    SHORT scan = ::VkKeyScanW(static_cast<WCHAR>(c));
    if (scan != -1) {
      // Low byte is the VK; shift state in the high byte is ignored, so
      // punctuation that needs Shift on the local layout may come out
      // unshifted. Senders that need exact characters should use "text".
      return static_cast<WORD>(scan & 0xFF);
    }
    return 0;
  }

  std::string name = ToLower(raw_name);
  // F1..F24
  if (name.size() >= 2 && name.size() <= 3 && name[0] == 'f' &&
      std::isdigit(static_cast<unsigned char>(name[1])) &&
      (name.size() == 2 ||
       std::isdigit(static_cast<unsigned char>(name[2])))) {
    int n = std::stoi(name.substr(1));
    if (n >= 1 && n <= 24) {
      return static_cast<WORD>(VK_F1 + n - 1);
    }
    return 0;
  }

  static const std::unordered_map<std::string, WORD> kNamedKeys = {
      {"enter", static_cast<WORD>(VK_RETURN)},     {"return", static_cast<WORD>(VK_RETURN)},
      {"escape", static_cast<WORD>(VK_ESCAPE)},    {"esc", static_cast<WORD>(VK_ESCAPE)},
      {"backspace", static_cast<WORD>(VK_BACK)},   {"tab", static_cast<WORD>(VK_TAB)},
      {"space", static_cast<WORD>(VK_SPACE)},      {"shift", static_cast<WORD>(VK_SHIFT)},
      {"shiftleft", static_cast<WORD>(VK_LSHIFT)}, {"shiftright", static_cast<WORD>(VK_RSHIFT)},
      {"control", static_cast<WORD>(VK_CONTROL)},  {"ctrl", static_cast<WORD>(VK_CONTROL)},
      {"controlleft", static_cast<WORD>(VK_LCONTROL)}, {"controlright", static_cast<WORD>(VK_RCONTROL)},
      {"alt", static_cast<WORD>(VK_MENU)},         {"altleft", static_cast<WORD>(VK_LMENU)},
      {"altright", static_cast<WORD>(VK_RMENU)},   {"meta", static_cast<WORD>(VK_LWIN)},
      {"win", static_cast<WORD>(VK_LWIN)},         {"super", static_cast<WORD>(VK_LWIN)},
      {"capslock", static_cast<WORD>(VK_CAPITAL)}, {"insert", static_cast<WORD>(VK_INSERT)},
      {"delete", static_cast<WORD>(VK_DELETE)},    {"del", static_cast<WORD>(VK_DELETE)},
      {"home", static_cast<WORD>(VK_HOME)},        {"end", static_cast<WORD>(VK_END)},
      {"pageup", static_cast<WORD>(VK_PRIOR)},     {"pagedown", static_cast<WORD>(VK_NEXT)},
      {"arrowleft", static_cast<WORD>(VK_LEFT)},   {"left", static_cast<WORD>(VK_LEFT)},
      {"arrowright", static_cast<WORD>(VK_RIGHT)}, {"right", static_cast<WORD>(VK_RIGHT)},
      {"arrowup", static_cast<WORD>(VK_UP)},       {"up", static_cast<WORD>(VK_UP)},
      {"arrowdown", static_cast<WORD>(VK_DOWN)},   {"down", static_cast<WORD>(VK_DOWN)},
      {"numlock", static_cast<WORD>(VK_NUMLOCK)},  {"printscreen", static_cast<WORD>(VK_SNAPSHOT)},
      {"pause", static_cast<WORD>(VK_PAUSE)},      {"contextmenu", static_cast<WORD>(VK_APPS)},
  };
  auto it = kNamedKeys.find(name);
  if (it != kNamedKeys.end()) {
    return it->second;
  }
  return 0;
}

INPUT KeyInput(WORD vk, bool down) {
  INPUT input{};
  input.type = INPUT_KEYBOARD;
  input.ki.wVk = vk;
  input.ki.wScan = 0;
  input.ki.dwFlags = (down ? 0 : KEYEVENTF_KEYUP) |
                     (IsExtendedKey(vk) ? KEYEVENTF_EXTENDEDKEY : 0);
  input.ki.time = 0;
  input.ki.dwExtraInfo = 0;
  return input;
}

// Types a UTF-8 string via KEYEVENTF_UNICODE, bypassing keyboard layout.
// The string is converted to UTF-16 first; surrogate pairs are sent as
// two code units, which Windows reassembles.
bool InjectText(const std::string& utf8) {
  if (utf8.empty()) {
    return false;
  }
  int wide_len = ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                                       static_cast<int>(utf8.size()),
                                       nullptr, 0);
  if (wide_len <= 0) {
    return false;
  }
  std::wstring wide(static_cast<size_t>(wide_len), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(),
                        static_cast<int>(utf8.size()), wide.data(), wide_len);

  std::vector<INPUT> inputs;
  inputs.reserve(wide.size() * 2);
  for (wchar_t unit : wide) {
    for (bool down : {true, false}) {
      INPUT input{};
      input.type = INPUT_KEYBOARD;
      input.ki.wVk = 0;
      input.ki.wScan = static_cast<WORD>(unit);
      input.ki.dwFlags = KEYEVENTF_UNICODE | (down ? 0 : KEYEVENTF_KEYUP);
      input.ki.time = 0;
      input.ki.dwExtraInfo = 0;
      inputs.push_back(input);
    }
  }
  return SendInputs(&inputs);
}

// Parses the optional "modifiers" list (["ctrl","alt","shift","meta"])
// into virtual-key codes, in caller-given order.
std::vector<WORD> ModifierVks(const EncodableMap& event) {
  std::vector<WORD> mods;
  const EncodableValue* value = Find(event, "modifiers");
  if (value == nullptr) {
    return mods;
  }
  const flutter::EncodableList* list =
      std::get_if<flutter::EncodableList>(value);
  if (list == nullptr) {
    return mods;
  }
  for (const EncodableValue& item : *list) {
    const std::string* name = std::get_if<std::string>(&item);
    if (name == nullptr) {
      continue;
    }
    std::string lower = ToLower(*name);
    if (lower == "ctrl" || lower == "control") {
      mods.push_back(VK_CONTROL);
    } else if (lower == "alt") {
      mods.push_back(VK_MENU);
    } else if (lower == "shift") {
      mods.push_back(VK_SHIFT);
    } else if (lower == "meta" || lower == "win" || lower == "super") {
      mods.push_back(VK_LWIN);
    }
  }
  return mods;
}

bool InjectKey(const EncodableMap& event, const std::string& type) {
  std::string text;
  if (GetString(event, "text", &text) && !text.empty()) {
    return InjectText(text);
  }

  WORD vk = 0;
  double vk_value = 0;
  std::string key_name;
  if (GetDouble(event, "vk", &vk_value) && vk_value > 0 && vk_value <= 0xFF) {
    vk = static_cast<WORD>(vk_value);
  } else if (GetString(event, "key", &key_name)) {
    vk = VirtualKeyForName(key_name);
  }
  if (vk == 0) {
    return false;
  }

  // Combination keys: modifiers go down before the main key and come
  // back up after it (reverse order), all in one SendInput batch so the
  // target app sees a genuine chord (Ctrl+C, Alt+Tab, Win+D, ...).
  const std::vector<WORD> mods = ModifierVks(event);
  std::vector<INPUT> inputs;
  if (type == "down" || type == "press") {
    for (WORD mod : mods) {
      inputs.push_back(KeyInput(mod, true));
    }
    inputs.push_back(KeyInput(vk, true));
  }
  if (type == "up" || type == "press") {
    inputs.push_back(KeyInput(vk, false));
    for (auto it = mods.rbegin(); it != mods.rend(); ++it) {
      inputs.push_back(KeyInput(*it, false));
    }
  }
  if (inputs.empty()) {
    return false;
  }
  return SendInputs(&inputs);
}

bool InjectEvent(const EncodableMap& event) {
  std::string kind;
  std::string type;
  if (!GetString(event, "kind", &kind)) {
    return false;
  }
  GetString(event, "type", &type);
  kind = ToLower(kind);
  type = ToLower(type);

  if (kind == "mouse") {
    return InjectMouse(event, type);
  }
  if (kind == "key" || kind == "keyboard") {
    if (type.empty()) {
      type = "press";
    }
    return InjectKey(event, type);
  }
  if (kind == "text") {
    std::string text;
    return GetString(event, "text", &text) && InjectText(text);
  }
  return false;
}

// ---------------------------------------------------------------------------
// Native screen capture (GDI)
//
// 2026-12-11 真机：Windows 被控走 flutter_webrtc getDisplayMedia /
// captureFrame 时进程原生崩溃（ucrtbase 0xc0000409），中继帧流一帧
// 都发不出。GDI BitBlt 抓主屏绕开 WebRTC 采集，返回缩放后的 BGRA
// 原始像素，Dart 侧 isolate 编 JPEG。主屏与输入注入的绝对坐标
// 映射一致（无 VIRTUALDESK）。
// ---------------------------------------------------------------------------

bool CaptureScreen(int max_width, EncodableMap* out, std::string* error) {
  // 被控显示器息屏时 GDI BitBlt 抓到纯黑帧，帧流在发、主控全黑
  // （老问题反复根源之一）。抓帧前要求系统保持显示器亮着；
  // 已息屏时再广播 SC_MONITORPOWER -1 唤醒（锁屏唤不醒，
  // Dart 侧黑帧检测会明说给主控）。
  ::SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED |
                            ES_SYSTEM_REQUIRED);
  HDC screen_dc = ::GetDC(nullptr);
  if (screen_dc == nullptr) {
    *error = "GetDC failed";
    return false;
  }
  const int src_w = ::GetSystemMetrics(SM_CXSCREEN);
  const int src_h = ::GetSystemMetrics(SM_CYSCREEN);
  if (src_w <= 0 || src_h <= 0) {
    ::ReleaseDC(nullptr, screen_dc);
    *error = "bad screen size";
    return false;
  }
  int dst_w = src_w;
  int dst_h = src_h;
  if (max_width > 0 && src_w > max_width) {
    dst_w = max_width;
    dst_h = static_cast<int>(
        std::lround(static_cast<double>(src_h) * max_width / src_w));
    if (dst_h < 1) dst_h = 1;
  }
  HDC mem_dc = ::CreateCompatibleDC(screen_dc);
  HBITMAP bitmap = mem_dc == nullptr
                       ? nullptr
                       : ::CreateCompatibleBitmap(screen_dc, dst_w, dst_h);
  if (mem_dc == nullptr || bitmap == nullptr) {
    if (bitmap != nullptr) ::DeleteObject(bitmap);
    if (mem_dc != nullptr) ::DeleteDC(mem_dc);
    ::ReleaseDC(nullptr, screen_dc);
    *error = "CreateCompatibleBitmap failed";
    return false;
  }
  HGDIOBJ old = ::SelectObject(mem_dc, bitmap);
  ::SetStretchBltMode(mem_dc, HALFTONE);
  ::SetBrushOrgEx(mem_dc, 0, 0, nullptr);
  std::vector<uint8_t> pixels;
  auto capture_once = [&]() -> bool {
    const BOOL blt_ok = ::StretchBlt(mem_dc, 0, 0, dst_w, dst_h, screen_dc, 0,
                                     0, src_w, src_h, SRCCOPY | CAPTUREBLT);
    if (!blt_ok) {
      *error = "StretchBlt failed, GetLastError=" +
               std::to_string(::GetLastError());
      return false;
    }
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = dst_w;
    info.bmiHeader.biHeight = -dst_h;  // top-down
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    pixels.resize(static_cast<size_t>(dst_w) * dst_h * 4);
    const int lines = ::GetDIBits(mem_dc, bitmap, 0, static_cast<UINT>(dst_h),
                                  pixels.data(), &info, DIB_RGB_COLORS);
    if (lines != dst_h) *error = "GetDIBits failed";
    return lines == dst_h;
  };
  bool ok = capture_once();
  if (ok) {
    // 抽样判黑：近乎全黑多半息屏，广播唤醒显示器后重抓一次。
    long long sum = 0;
    long long count = 0;
    for (size_t i = 0; i + 2 < pixels.size(); i += 4 * 64) {
      sum += pixels[i] + pixels[i + 1] + pixels[i + 2];
      ++count;
    }
    if (count > 0 && sum / count < 6) {
      DWORD_PTR ignored = 0;
      ::SendMessageTimeoutW(HWND_BROADCAST, WM_SYSCOMMAND, SC_MONITORPOWER,
                            static_cast<LPARAM>(-1), SMTO_ABORTIFHUNG, 200,
                            &ignored);
      ::Sleep(350);
      ok = capture_once();
    }
  }
  ::SelectObject(mem_dc, old);
  ::DeleteObject(bitmap);
  ::DeleteDC(mem_dc);
  ::ReleaseDC(nullptr, screen_dc);
  if (!ok) return false;
  // GDI 32bpp BI_RGB 的 alpha 字节恒为 0。Dart 侧 image 包按
  // BGRA 四通道编码 JPEG 时会把 alpha=0 当全透明乘黑，帧流
  // 8fps 在发、手机全黑（2026-12-12 真机：1600x900 帧恒定
  // 23411 字节 = 纯黑 JPEG 大小，台式机屏幕本身不黑）。
  // 这里把 alpha 全部置 255，帧才是真画面。
  for (size_t i = 3; i < pixels.size(); i += 4) pixels[i] = 255;
  (*out)[EncodableValue("width")] = EncodableValue(dst_w);
  (*out)[EncodableValue("height")] = EncodableValue(dst_h);
  (*out)[EncodableValue("bgra")] = EncodableValue(std::move(pixels));
  return true;
}

std::unique_ptr<flutter::MethodChannel<EncodableValue>> g_channel;

}  // namespace

void RegisterInputInjectorPlugin(flutter::BinaryMessenger* messenger) {
  if (messenger == nullptr || g_channel != nullptr) {
    return;
  }
  g_channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "mydesk/input",
      &flutter::StandardMethodCodec::GetInstance());
  g_channel->SetMethodCallHandler(
      [](const flutter::MethodCall<EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        if (call.method_name() == "captureScreen") {
          int max_width = 1280;
          const EncodableValue* arguments = call.arguments();
          const EncodableMap* args =
              arguments == nullptr
                  ? nullptr
                  : std::get_if<EncodableMap>(arguments);
          double requested = 0;
          if (args != nullptr && GetDouble(*args, "maxWidth", &requested) &&
              requested > 0) {
            max_width = static_cast<int>(requested);
          }
          if (max_width < 320) max_width = 320;
          if (max_width > 1920) max_width = 1920;
          EncodableMap frame;
          std::string error;
          if (CaptureScreen(max_width, &frame, &error)) {
            result->Success(EncodableValue(std::move(frame)));
          } else {
            result->Error("capture_failed", error);
          }
          return;
        }
        if (call.method_name() != "inject") {
          result->NotImplemented();
          return;
        }
        const EncodableValue* arguments = call.arguments();
        const EncodableMap* event =
            arguments == nullptr
                ? nullptr
                : std::get_if<EncodableMap>(arguments);
        if (event == nullptr) {
          result->Error("bad_arguments", "inject expects a map event");
          return;
        }
        if (InjectEvent(*event)) {
          result->Success(EncodableValue(true));
        } else {
          // Also reached when SendInput is blocked, e.g. the foreground
          // window runs elevated (UIPI) or a secure desktop is showing.
          result->Error("inject_failed",
                        "event not injected, GetLastError=" +
                            std::to_string(::GetLastError()));
        }
      });
}
