#ifndef RUNNER_UTILS_H_
#define RUNNER_UTILS_H_

#include <filesystem>
#include <string>
#include <vector>

// Creates a console for the process, and redirects stdout and stderr to
// it for both the runner and the Flutter library.
void CreateAndAttachConsole();

// Takes a null-terminated wchar_t* encoded in UTF-16 and returns a std::string
// encoded in UTF-8. Returns an empty std::string on failure.
std::string Utf8FromUtf16(const wchar_t* utf16_string);

// Gets the command line arguments passed in as a std::vector<std::string>,
// encoded in UTF-8. Returns an empty std::vector<std::string> on failure.
std::vector<std::string> GetCommandLineArguments();

// Shared by instance coordination and native diagnostics.
std::filesystem::path ResolveVelaDataDir();

// Appends a timestamped line under the current Vela data directory.
// Used by the native runner to trace Plan B video-host geometry on machines
// where the embedded Vulkan surface misbehaves after startup.
void PlanBLog(const wchar_t* format, ...);

// Terminates direct child processes (the bundled danmu_api sidecar) on normal
// shutdown so the node process does not keep port 9321 or lock the install dir.
void TerminateChildProcesses();

#endif  // RUNNER_UTILS_H_
