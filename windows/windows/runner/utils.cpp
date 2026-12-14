#include "utils.h"

#include <flutter_windows.h>
#include <io.h>
#include <stdio.h>
#include <windows.h>

#include <iostream>

void CreateAndAttachConsole() {
  if (::AllocConsole()) {
    FILE* unused;
    if (freopen_s(&unused, "CONOUT$", "w", stdout)) {
      _dup2(_fileno(stdout), 1);
    }
    if (freopen_s(&unused, "CONOUT$", "w", stderr)) {
      _dup2(_fileno(stdout), 2);
    }
    std::ios::sync_with_stdio();
    FlutterDesktopResyncOutputStreams();
  }
}

std::vector<std::string> GetCommandLineArguments() {
  // Convert the UTF-16 command line arguments to UTF-8 for the Engine to use.
  int argc;
  wchar_t** argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    return std::vector<std::string>();
  }

  std::vector<std::string> command_line_arguments;

  // Skip the first argument as it's the binary name.
  for (int i = 1; i < argc; i++) {
    command_line_arguments.push_back(Utf8FromUtf16(argv[i]));
  }

  ::LocalFree(argv);

  return command_line_arguments;
}

std::string Utf8FromUtf16(const wchar_t* utf16_string) {
  if (utf16_string == nullptr) {
    return std::string();
  }
  int target_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string, -1, nullptr, 0, nullptr,
      nullptr);
  std::string utf8_string;
  if (target_length <= 1 || target_length > 4096) {
    return utf8_string;
  }
  utf8_string.resize(static_cast<size_t>(target_length));
  int converted_length = ::WideCharToMultiByte(
      CP_UTF8, WC_ERR_INVALID_CHARS, utf16_string, -1, utf8_string.data(),
      target_length, nullptr, nullptr);
  if (converted_length <= 1) {
    return std::string();
  }
  utf8_string.resize(static_cast<size_t>(converted_length - 1));
  return utf8_string;
}

void LogNative(const wchar_t* message) {
  try {
    wchar_t temp_path[MAX_PATH] = {0};
    if (::GetTempPathW(MAX_PATH, temp_path) == 0) return;
    std::wstring log_path = std::wstring(temp_path) +
                            L"censhare-native-startup.log";
    HANDLE file = ::CreateFileW(log_path.c_str(), FILE_APPEND_DATA,
                                FILE_SHARE_READ, nullptr, OPEN_ALWAYS,
                                FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    SYSTEMTIME st{};
    ::GetLocalTime(&st);
    wchar_t line[512];
    ::swprintf_s(line, L"[%04d-%02d-%02d %02d:%02d:%02d] %ls\r\n", st.wYear,
                 st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond,
                 message);
    std::string utf8 = Utf8FromUtf16(line);
    DWORD written = 0;
    ::WriteFile(file, utf8.data(), static_cast<DWORD>(utf8.size()), &written,
                nullptr);
    ::CloseHandle(file);
  } catch (...) {
  }
}
