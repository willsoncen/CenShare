#ifndef RUNNER_UTILS_H_
#define RUNNER_UTILS_H_

#include <string>
#include <vector>

// Creates a console for the process, and redirects stdout and stderr to
// it for both the runner and the Flutter library.
void CreateAndAttachConsole();

// Takes a null-terminated wchar_t* encoded with the current system code page
// and returns a UTF-8 encoded std::string.
std::string Utf8FromUtf16(const wchar_t* utf16_string);

// Gets the command line arguments passed in as a std::vector<std::string>,
// encoded in UTF-8. Returns an empty vector if the command line is empty.
std::vector<std::string> GetCommandLineArguments();

// Appends a line to %TEMP%\censhare-native-startup.log (UTF-8, with
// timestamp). Used to diagnose silent release-mode startup failures
// where the Dart startup log never appears because Dart never runs.
// Never throws.
void LogNative(const wchar_t* message);

#endif  // RUNNER_UTILS_H_
