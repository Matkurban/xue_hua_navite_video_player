#include "platform/utf8_utils.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <filesystem>

namespace xue_hua_navite_video_player {

namespace {

std::string TrimWhitespace(const std::string& s) {
  const auto first = s.find_first_not_of(" \t\r\n");
  if (first == std::string::npos) return {};
  const auto last = s.find_last_not_of(" \t\r\n");
  return s.substr(first, last - first + 1);
}

}  // namespace

std::string Utf8Utils::WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  const int sz = WideCharToMultiByte(
      CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
  if (sz <= 0) return {};
  std::string out(static_cast<size_t>(sz), '\0');
  WideCharToMultiByte(
      CP_UTF8, 0, wide.c_str(), static_cast<int>(wide.size()), out.data(), sz, nullptr, nullptr);
  return out;
}

std::wstring Utf8Utils::Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int sz = MultiByteToWideChar(
      CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()), nullptr, 0);
  if (sz <= 0) return {};
  std::wstring out(static_cast<size_t>(sz), L'\0');
  MultiByteToWideChar(
      CP_UTF8, 0, utf8.c_str(), static_cast<int>(utf8.size()), out.data(), sz);
  return out;
}

std::string Utf8Utils::DefaultCoverDir() {
  wchar_t tmp[MAX_PATH] = {0};
  GetTempPathW(MAX_PATH, tmp);
  const std::wstring dir = std::wstring(tmp) + L"xue_hua_navite_video_player\\covers";
  std::error_code ec;
  std::filesystem::create_directories(dir, ec);
  return WideToUtf8(dir);
}

std::map<std::string, std::string> Utf8Utils::NormalizeHeaders(
    const ::flutter::EncodableMap* raw) {
  std::map<std::string, std::string> out;
  if (!raw || raw->empty()) return out;
  for (const auto& kv : *raw) {
    const auto* key_ptr = std::get_if<std::string>(&kv.first);
    const auto* val_ptr = std::get_if<std::string>(&kv.second);
    if (!key_ptr || !val_ptr) continue;
    const std::string key = TrimWhitespace(*key_ptr);
    if (!key.empty()) {
      out[key] = *val_ptr;
    }
  }
  return out;
}

}  // namespace xue_hua_navite_video_player
