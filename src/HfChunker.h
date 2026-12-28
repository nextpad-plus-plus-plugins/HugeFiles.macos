// HugeFiles.macos — chunking engine.
// Pure C++ port of HugeFiles/BaseChunker.cs, TextChunker.cs and
// JsonChunker.cs (original Windows plugin by Mark Johnston Olson
// (molsonkiko), Apache-2.0), testable without AppKit.
//
// Deliberate divergences from the Windows plugin (documented in README):
//  - All offsets are BYTE offsets natively. The C# JsonChunker parsed the
//    decoded string and kept a running "unicodeExtraBytes" correction to
//    map char offsets back to bytes; parsing the raw UTF-8 bytes directly
//    produces the same byte offsets without the bookkeeping (and without
//    the upstream edge case where unicode after the last boundary skews
//    the final chunk's start).
//  - No UI anywhere: the "too many chunks" warning becomes
//    estimatedChunkCount() for the caller to gate on, and the JSON
//    parse-failure fallback records lastError instead of a MessageBox.
//  - Chunk.diffs is dropped: upstream defines it but never populates it.

#pragma once

#include <cstdint>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

namespace hf {

struct Chunk {
    int64_t start = 0;
    int64_t end = 0;
    std::string preview;  // escaped preview text ("\r" -> "\\r", etc.)
    Chunk() = default;
    Chunk(int64_t s, int64_t e) : start(s), end(e) {}
};

// Thrown by JsonChunker::parse on syntactically invalid JSON
// (JsonChunkerException parity).
struct JsonError : std::runtime_error {
    char curChar;
    int64_t pos;
    JsonError(const std::string &msg, char c, int64_t p)
        : std::runtime_error(msg + " at position " + std::to_string(p) +
                             " (char '" + std::string(1, c) + "')"),
          curChar(c),
          pos(p) {}
    explicit JsonError(const std::string &msg)
        : std::runtime_error(msg), curChar('\0'), pos(0) {}
};

// Read-only random-access file (pread, 64-bit offsets).
class FileHandle {
  public:
    FileHandle() = default;
    ~FileHandle();
    FileHandle(const FileHandle &) = delete;
    FileHandle &operator=(const FileHandle &) = delete;

    // Returns false (and sets errorMessage) if the file can't be opened.
    bool open(const std::string &path, std::string &errorMessage);
    void close();
    bool isOpen() const { return fd_ >= 0; }
    int64_t length() const { return length_; }
    // Reads [offset, offset+count) — short reads past EOF are truncated.
    std::string read(int64_t offset, int64_t count) const;

  private:
    int fd_ = -1;
    int64_t length_ = 0;
};

// "\\r" -> '\r', "\\n" -> '\n', "\\t" -> '\t' (the Settings-box hack).
std::string unescapeDelimiter(const std::string &s);

// preview with \r,\n,\t escaped, truncated to a valid UTF-8 boundary.
std::string makePreview(const std::string &raw);

class BaseChunker {
  public:
    std::vector<Chunk> chunks;
    std::string fname;
    int chunkSelected = -1;
    bool finished = false;
    // JSON parse-failure note (upstream showed a MessageBox); empty = none.
    std::string lastError;

    virtual ~BaseChunker() = default;

    // false + errorMessage when the file can't be opened.
    bool openFile(const std::string &path, std::string &errorMessage);
    // choose a new file and clear all chunks, but keep settings
    bool chooseNewFile(const std::string &path, std::string &errorMessage);

    virtual void addAllChunks() = 0;
    // Get all text of chunk chunkNum and set chunkSelected (lazily extends
    // for TextChunker; throws std::out_of_range for JSON past the end).
    virtual std::string readChunk(int chunkNum) = 0;
    virtual void reset() = 0;
    virtual void reset(const std::string &delimiter, int64_t minChunk,
                       int64_t maxChunk) = 0;

    int64_t fileLength() const { return fhand.length(); }
    // WarnTooManyChunks parity: caller warns when this exceeds 5000.
    int64_t estimatedChunkCount(int64_t chunkSize) const {
        return chunkSize > 0 ? fhand.length() / chunkSize : 0;
    }
    static constexpr int64_t kLargeChunkNumber = 5000;

    // raw chunk bytes (no JSON bracket wrapping) — find/replace reads this
    std::string readChunkRaw(const Chunk &c) const {
        return fhand.read(c.start, c.end - c.start);
    }

    void addPreview(Chunk &chunk, int previewLength) const;

  protected:
    FileHandle fhand;
};

class TextChunker : public BaseChunker {
  public:
    std::string delimiter;  // already unescaped
    int64_t minChunk;
    int64_t maxChunk;
    int64_t position = 0;
    // Main.settings in upstream; injected here so the engine stays pure.
    bool autoInferBestDelimiterAndTolerance = false;
    int previewLength = 0;

    TextChunker(const std::string &delimiterEscaped = "\\r\\n",
                int64_t minChunk = 180000, int64_t maxChunk = 220000)
        : delimiter(unescapeDelimiter(delimiterEscaped)),
          minChunk(minChunk),
          maxChunk(maxChunk) {}

    // find the best location for the next chunk end, append it, advance
    void addChunk();
    void addAllChunks() override;
    std::string readChunk(int chunkNum) override;
    void reset() override;
    void reset(const std::string &delimiterEscaped, int64_t minChunk,
               int64_t maxChunk) override;
    // TextChunker.InferDelimiterAndTolerance parity (quirks included)
    void inferDelimiterAndTolerance();
};

class JsonChunker : public BaseChunker {
  public:
    int64_t chunkSize;
    bool isObject = false;
    bool isArray = false;
    int previewLength = 0;

    JsonChunker(int64_t minChunk, int64_t maxChunk)
        : chunkSize((minChunk + maxChunk) / 2) {}

    // throws JsonError on invalid JSON
    void parse();
    // parse(); on failure records lastError and falls back to same-size
    // chunks (upstream parity, minus the MessageBox)
    void addAllChunks() override;
    std::string readChunk(int chunkNum) override;
    void reset() override;
    void reset(const std::string &delimiterEscaped, int64_t minChunk,
               int64_t maxChunk) override;

  private:
    static constexpr int kMaxRecursionDepth = 512;
    int64_t lastBoundary = 0;  // byte offset (C# lastBoundary is bytes too)
    bool chunkJustEnded = false;
    // Running (UTF-8 bytes − UTF-16 units) over string contents, mirroring
    // C# unicodeExtraBytes. Needed because the upstream chunk-size trigger
    // compares a CHAR index against the byte-based lastBoundary — the
    // published chunk boundaries depend on that mixing, so we keep it.
    int64_t extraSoFar = 0;
    int64_t parseSomething(const std::string &inp, int recursionDepth,
                           int64_t ii);
};

}  // namespace hf
