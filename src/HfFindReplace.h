// HugeFiles.macos — stream find/replace over chunks.
// Port of FindReplaceForm.cs logic (search + replace-to-new-file), UI-free.
//
// Divergence (documented in README): the regex dialect is ECMAScript
// (std::regex) instead of .NET Regex — no lookbehind, .NET-specific
// constructs unsupported. Replacement strings use ECMAScript $1/$&/$$.
// Non-regex searches escape the pattern into a literal regex, exactly as
// upstream (Regex.Escape), so case-insensitivity works the same way.

#pragma once

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

#include "HfChunker.h"

namespace hf {

// "\\r"/"\\n"/"\\t" in the pattern box become real control chars
// (upstream parity), then the pattern is optionally regex-escaped.
// Returns empty optional-style: ok=false + error on bad regex.
struct CompiledPattern;

struct ChunkMatches {
    int64_t chunkStart = 0;
    int chunkIndex = 0;
    int64_t totalMatches = 0;  // all matches in the chunk
    // first 100 matches: (offset within displayed chunk text, match text)
    std::vector<std::pair<int64_t, std::string>> shown;
};

struct SearchResult {
    bool ok = false;
    std::string error;
    std::vector<ChunkMatches> perChunk;  // only chunks with >=1 match
    int64_t totalMatchCount = 0;
    int64_t shownMatchCount = 0;
};

// Searches every chunk (chunker must already have all chunks added).
// cancel flag may be flipped from another thread.
SearchResult searchChunks(BaseChunker &chunker, const std::string &pattern,
                          bool isRegex, bool ignoreCase,
                          const std::function<bool()> &cancelled);

struct ReplaceResult {
    bool ok = false;
    std::string error;
    std::string writtenPath;  // final path written to
};

// Find/replace in every chunk, appending to a new file (O(m) per chunk).
// When overwrite is true, writes to a temp file IN THE SAME DIRECTORY as
// the original (divergence: upstream used the system temp dir, which can
// make the final rename cross volumes), then atomically renames over the
// original. targetPath is ignored when overwrite is true.
// Chunker must have all chunks added. isJson adds "," between chunks.
ReplaceResult replaceChunksToFile(BaseChunker &chunker,
                                  const std::string &pattern, bool isRegex,
                                  bool ignoreCase,
                                  const std::string &replacement,
                                  bool overwrite,
                                  const std::string &targetPath, bool isJson,
                                  const std::function<bool()> &cancelled);

}  // namespace hf
