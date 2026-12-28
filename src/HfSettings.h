// HugeFiles.macos — settings (flat key=value ini).
// Keys mirror Settings.cs property names. Extra macOS key: quietMode
// (suppresses informational/warning alerts — the in-app probe needs a
// modal-free run; documented divergence).

#pragma once

#include <cstdint>
#include <map>
#include <string>

namespace hf {

struct Settings {
    std::string delimiter = "\\r\\n";  // escaped form, as typed/stored
    int64_t minChunk = 180000;
    int64_t maxChunk = 220000;
    int previewLength = 20;
    bool autoInferBestDelimiterAndTolerance = true;
    bool parseNonJsonAsJson = false;
    bool parseJsonAsJson = true;
    bool quietMode = false;  // macOS addition

    void load(const std::string &path);
    bool save() const;  // writes back to the path given to load()

    std::string path;
};

}  // namespace hf
