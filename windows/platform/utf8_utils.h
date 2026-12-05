#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_UTF8_UTILS_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_UTF8_UTILS_H_

#include <flutter/encodable_value.h>

#include <map>
#include <string>

namespace xue_hua_navite_video_player {

/// Windows 平台 UTF-8/UTF-16 编码转换、默认封面目录与 HTTP 请求头归一化工具集。
///
/// Windows utility helpers for UTF-8/UTF-16 string conversion, default cover output
/// directory creation, and Pigeon `EncodableMap` HTTP header normalization.
class Utf8Utils {
 public:
  /// 将 UTF-16 `std::wstring` 转换为 UTF-8 `std::string`。
  ///
  /// Converts a UTF-16 `std::wstring` to a UTF-8 `std::string`.
  ///
  /// - Parameter wide: 输入 UTF-16 字符串。Input UTF-16 wide string.
  /// - Returns: 对应的 UTF-8 字符串。Converted UTF-8 string.
  static std::string WideToUtf8(const std::wstring& wide);

  /// 将 UTF-8 `std::string` 转换为 UTF-16 `std::wstring`。
  ///
  /// Converts a UTF-8 `std::string` to a UTF-16 `std::wstring`.
  ///
  /// - Parameter utf8: 输入 UTF-8 字符串。Input UTF-8 string.
  /// - Returns: 对应的 UTF-16 宽字符串。Converted UTF-16 wide string.
  static std::wstring Utf8ToWide(const std::string& utf8);

  /// 获取并确保存在默认的临时封面帧输出目录路径（UTF-8）。
  ///
  /// Returns and ensures the default temporary cover frame output directory path (UTF-8).
  ///
  /// - Returns: 封面输出目录绝对路径。Absolute cover output directory path.
  static std::string DefaultCoverDir();

  /// 将 Pigeon 传入的 `EncodableMap` 归一化为去除空白键的 `std::map<std::string, std::string>`。
  ///
  /// Normalizes a nullable Pigeon `EncodableMap` into a clean string header map.
  ///
  /// - Parameter raw: 可选原始请求头映射。Optional raw Pigeon header map.
  /// - Returns: 归一化后的 HTTP 请求头键值表。Normalized HTTP header key-value map.
  static std::map<std::string, std::string> NormalizeHeaders(
      const ::flutter::EncodableMap* raw);
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_UTF8_UTILS_H_
