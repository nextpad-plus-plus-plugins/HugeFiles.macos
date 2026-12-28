// HugeFiles.macos — settings implementation.

#include "HfSettings.h"

#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>

namespace hf {

static std::string trim(const std::string &s) {
    size_t a = s.find_first_not_of(" \t\r\n");
    if (a == std::string::npos) return "";
    size_t b = s.find_last_not_of(" \t\r\n");
    return s.substr(a, b - a + 1);
}

static bool parseBool(const std::string &v, bool fallback) {
    if (v == "true" || v == "True" || v == "1") return true;
    if (v == "false" || v == "False" || v == "0") return false;
    return fallback;
}

void Settings::load(const std::string &p) {
    path = p;
    std::ifstream in(p);
    if (!in.is_open()) {
        save();  // create with defaults
        return;
    }
    std::string line;
    while (std::getline(in, line)) {
        size_t eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string key = trim(line.substr(0, eq));
        std::string val = line.substr(eq + 1);
        if (!val.empty() && val.back() == '\r') val.pop_back();
        if (key == "delimiter")
            delimiter = val;  // keep exactly as stored (may hold spaces)
        else if (key == "minChunk")
            minChunk = atoll(val.c_str());
        else if (key == "maxChunk")
            maxChunk = atoll(val.c_str());
        else if (key == "previewLength")
            previewLength = atoi(val.c_str());
        else if (key == "autoInferBestDelimiterAndTolerance")
            autoInferBestDelimiterAndTolerance =
                parseBool(trim(val), autoInferBestDelimiterAndTolerance);
        else if (key == "parseNonJsonAsJson")
            parseNonJsonAsJson = parseBool(trim(val), parseNonJsonAsJson);
        else if (key == "parseJsonAsJson")
            parseJsonAsJson = parseBool(trim(val), parseJsonAsJson);
        else if (key == "quietMode")
            quietMode = parseBool(trim(val), quietMode);
    }
    // upstream Main.cs parity: fix the most common validation problem
    if (minChunk > maxChunk) minChunk = maxChunk;
    if (minChunk < 1) minChunk = 1;
    if (maxChunk < 1) maxChunk = 1;
}

bool Settings::save() const {
    if (path.empty()) return false;
    std::ostringstream out;
    out << "delimiter=" << delimiter << "\n"
        << "minChunk=" << minChunk << "\n"
        << "maxChunk=" << maxChunk << "\n"
        << "previewLength=" << previewLength << "\n"
        << "autoInferBestDelimiterAndTolerance="
        << (autoInferBestDelimiterAndTolerance ? "true" : "false") << "\n"
        << "parseNonJsonAsJson=" << (parseNonJsonAsJson ? "true" : "false")
        << "\n"
        << "parseJsonAsJson=" << (parseJsonAsJson ? "true" : "false") << "\n"
        << "quietMode=" << (quietMode ? "true" : "false") << "\n";
    FILE *f = fopen(path.c_str(), "wb");
    if (!f) return false;
    std::string s = out.str();
    size_t n = fwrite(s.data(), 1, s.size(), f);
    fclose(f);
    return n == s.size();
}

}  // namespace hf
