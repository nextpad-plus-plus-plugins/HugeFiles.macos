// HugeFiles.macos — chunking engine implementation.
// Faithful port of TextChunker.cs / JsonChunker.cs, byte-offset native.
// Upstream scanning quirks are kept on purpose (they are encoded in the
// upstream test expectations we mirror):
//  - the delimiter state machine never resets on a partial-match miss;
//  - inferDelimiterAndTolerance drops the byte read after a lone '\r'
//    (it is neither counted in line length nor re-examined);
//  - JSON numbers treat '/' as a fraction separator that restarts
//    number parsing;
//  - a chunk's provisional end is position+maxChunk until a better
//    delimiter is found.

#include "HfChunker.h"

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>
#include <map>

namespace hf {

// ── FileHandle ──────────────────────────────────────────────────────────────

FileHandle::~FileHandle() { close(); }

bool FileHandle::open(const std::string &path, std::string &errorMessage) {
    close();
    fd_ = ::open(path.c_str(), O_RDONLY);
    if (fd_ < 0) {
        errorMessage = path + ": " + std::strerror(errno);
        return false;
    }
    struct stat st{};
    if (fstat(fd_, &st) != 0 || !S_ISREG(st.st_mode)) {
        errorMessage = path + ": not a regular file";
        close();
        return false;
    }
    length_ = (int64_t)st.st_size;
    return true;
}

void FileHandle::close() {
    if (fd_ >= 0) ::close(fd_);
    fd_ = -1;
    length_ = 0;
}

std::string FileHandle::read(int64_t offset, int64_t count) const {
    if (fd_ < 0 || count <= 0 || offset < 0 || offset >= length_) return "";
    if (offset + count > length_) count = length_ - offset;
    std::string out;
    out.resize((size_t)count);
    int64_t done = 0;
    while (done < count) {
        ssize_t n = pread(fd_, &out[(size_t)done], (size_t)(count - done),
                          (off_t)(offset + done));
        if (n <= 0) break;
        done += n;
    }
    out.resize((size_t)done);
    return out;
}

// ── helpers ─────────────────────────────────────────────────────────────────

static void replaceAllInPlace(std::string &s, const std::string &from,
                              const std::string &to) {
    if (from.empty()) return;
    size_t pos = 0;
    while ((pos = s.find(from, pos)) != std::string::npos) {
        s.replace(pos, from.size(), to);
        pos += to.size();
    }
}

std::string unescapeDelimiter(const std::string &s) {
    std::string out = s;
    replaceAllInPlace(out, "\\t", "\t");
    replaceAllInPlace(out, "\\r", "\r");
    replaceAllInPlace(out, "\\n", "\n");
    return out;
}

std::string makePreview(const std::string &raw) {
    // trim a trailing partial UTF-8 sequence so the preview stays valid
    size_t len = raw.size();
    while (len > 0 && ((unsigned char)raw[len - 1] & 0xC0) == 0x80) len--;
    if (len > 0 && (unsigned char)raw[len - 1] >= 0xC0) len--;  // lead byte
    std::string out = raw.substr(0, len);
    replaceAllInPlace(out, "\r", "\\r");
    replaceAllInPlace(out, "\n", "\\n");
    replaceAllInPlace(out, "\t", "\\t");
    return out;
}

// ── BaseChunker ─────────────────────────────────────────────────────────────

bool BaseChunker::openFile(const std::string &path,
                           std::string &errorMessage) {
    if (!fhand.open(path, errorMessage)) return false;
    fname = path;
    chunks.clear();
    finished = false;
    chunkSelected = -1;
    lastError.clear();
    return true;
}

bool BaseChunker::chooseNewFile(const std::string &path,
                                std::string &errorMessage) {
    if (!fhand.open(path, errorMessage)) return false;
    fname = path;
    reset();
    return true;
}

void BaseChunker::addPreview(Chunk &chunk, int previewLength) const {
    if (previewLength <= 0) return;
    chunk.preview = makePreview(fhand.read(chunk.start, previewLength));
}

// ── TextChunker ─────────────────────────────────────────────────────────────

// Buffered sequential byte reader over FileHandle (ReadByte parity).
namespace {
class ByteReader {
  public:
    ByteReader(const FileHandle &f, int64_t pos) : f_(f), pos_(pos) {}
    int64_t position() const { return pos_; }
    // returns -1 at EOF (position does not advance, FileStream parity)
    int next() {
        if (pos_ >= f_.length()) return -1;
        if (pos_ < bufStart_ || pos_ >= bufStart_ + (int64_t)buf_.size()) {
            bufStart_ = pos_;
            buf_ = f_.read(bufStart_, 65536);
            if (buf_.empty()) return -1;
        }
        unsigned char c = (unsigned char)buf_[(size_t)(pos_ - bufStart_)];
        pos_++;
        return c;
    }

  private:
    const FileHandle &f_;
    int64_t pos_;
    int64_t bufStart_ = 0;
    std::string buf_;
};
}  // namespace

void TextChunker::addChunk() {
    if (finished) return;
    if (position == 0 && autoInferBestDelimiterAndTolerance &&
        !(delimiter.empty() || maxChunk - minChunk == 0)) {
        inferDelimiterAndTolerance();
    }
    int64_t flen = fhand.length();
    int64_t begin = position + minChunk;
    int64_t end = position + maxChunk;
    int64_t desired = (end + begin) / 2;
    int64_t closestToDesired = end;
    int64_t shortestDistance = end - desired;
    chunks.emplace_back(position, end);
    Chunk &chunk = chunks.back();
    if (previewLength > 0) addPreview(chunk, previewLength);
    if (desired >= flen) {
        chunk.end = flen;
        position = flen;
        finished = true;
        return;
    }
    if (minChunk == maxChunk || delimiter.empty()) {
        chunk.end = desired;
        position = desired;
        return;
    }
    ByteReader reader(fhand, begin);
    char curDelimChar = delimiter[0];
    size_t positionInDelimiter = 0;
    if (end > flen) {
        end = flen;
        closestToDesired = flen;
    }
    while (reader.position() < end) {
        int ci = reader.next();
        if (ci < 0) break;
        char c = (char)ci;
        if (c == curDelimChar) {
            if (positionInDelimiter == delimiter.size() - 1) {
                positionInDelimiter = 0;
                curDelimChar = delimiter[0];
                int64_t pos = reader.position();
                int64_t distance = pos >= desired ? pos - desired : desired - pos;
                if (distance < shortestDistance) {
                    shortestDistance = distance;
                    closestToDesired = pos;
                } else if (pos > desired) {
                    break;
                }
                continue;
            }
            positionInDelimiter++;
            curDelimChar = delimiter[positionInDelimiter];
        }
        // upstream parity: no state reset on mismatch
    }
    position = closestToDesired;
    chunk.end = closestToDesired;
    if (position >= flen) finished = true;
}

void TextChunker::addAllChunks() {
    while (!finished) addChunk();
}

std::string TextChunker::readChunk(int chunkNum) {
    chunkSelected = chunkNum;
    while ((int)chunks.size() - 1 < chunkNum) addChunk();
    const Chunk &c = chunks[(size_t)chunkNum];
    return fhand.read(c.start, c.end - c.start);
}

void TextChunker::reset() {
    chunks.clear();
    chunkSelected = -1;
    finished = false;
    position = 0;
}

void TextChunker::reset(const std::string &delimiterEscaped, int64_t minC,
                        int64_t maxC) {
    delimiter = unescapeDelimiter(delimiterEscaped);
    minChunk = minC;
    maxChunk = maxC;
    reset();
}

void TextChunker::inferDelimiterAndTolerance() {
    int64_t maxLineLength = 0;
    std::map<std::string, int64_t> delimCount{
        {"\r\n", 0}, {"\r", 0}, {"\n", 0}};
    int64_t lineLength = 0;
    int64_t lineCount = 0;
    int64_t checkTo = fhand.length() < 8192 ? fhand.length() : 8192;
    ByteReader reader(fhand, 0);
    while (reader.position() < checkTo) {
        int ci = reader.next();
        if (ci < 0) break;
        char c = (char)ci;
        if (c == '\r') {
            int c2 = reader.next();  // consumed either way (upstream parity)
            if (c2 == '\n')
                delimCount["\r\n"]++;
            else
                delimCount["\r"]++;
            if (lineLength > maxLineLength) maxLineLength = lineLength;
            lineLength = -1;
            lineCount++;
        } else if (c == '\n') {
            delimCount["\n"]++;
            if (lineLength > maxLineLength) maxLineLength = lineLength;
            lineLength = -1;
            lineCount++;
        }
        lineLength++;
    }
    if (lineCount >= 3) {
        int64_t avgChunk = (minChunk + maxChunk) / 2;
        if (32 * maxLineLength < maxChunk - minChunk) {
            minChunk = avgChunk - 16 * maxLineLength;
            maxChunk = avgChunk + 16 * maxLineLength;
        }
        int64_t mostPopularCount = 0;
        std::string mostPopular;
        // upstream iterates Dictionary keys in insertion order: \r\n, \r, \n
        for (const char *key : {"\r\n", "\r", "\n"}) {
            int64_t ct = delimCount[key];
            if (ct > mostPopularCount) {
                mostPopularCount = ct;
                mostPopular = key;
            }
        }
        delimiter = mostPopular;
    }
}

// ── JsonChunker ─────────────────────────────────────────────────────────────

static bool isHex(char c) {
    return ('0' <= c && c <= '9') || ('a' <= c && c <= 'f') ||
           ('A' <= c && c <= 'F');
}

// checked access: past-the-end reads become "Unexpected end of JSON"
// (upstream caught IndexOutOfRangeException and rethrew with that message)
static char at(const std::string &inp, int64_t ii) {
    if (ii < 0 || ii >= (int64_t)inp.size())
        throw JsonError("Unexpected end of JSON",
                        inp.empty() ? '\0' : inp.back(),
                        (int64_t)inp.size() - 1);
    return inp[(size_t)ii];
}

static int64_t consumeWhiteSpace(const std::string &inp, int64_t ii) {
    while (ii < (int64_t)inp.size()) {
        char c = inp[(size_t)ii];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n')
            ii++;
        else
            break;
    }
    return ii;
}

static int64_t parseHexadecimal(const std::string &inp, int length,
                                int64_t ii) {
    int64_t end = ii + length > (int64_t)inp.size() ? (int64_t)inp.size()
                                                    : ii + length;
    for (; ii < end; ii++) {
        char c = inp[(size_t)ii];
        if (!isHex(c))
            throw JsonError("Could not find valid hexadecimal of length " +
                                std::to_string(length),
                            c, ii);
    }
    return ii;
}

static bool isEscapeMapped(char c) {
    switch (c) {
        case '\\':
        case 'n':
        case 'r':
        case 'b':
        case 't':
        case 'f':
            return true;
        default:
            return false;
    }
}

int64_t JsonChunker::parseSomething(const std::string &inp,
                                    int recursionDepth, int64_t ii) {
    int64_t inpLen = (int64_t)inp.size();
    while (ii < inpLen) {
        char c = inp[(size_t)ii];
        bool alreadySeenComma;
        int64_t elementCount;
        bool recDepth1;
        switch (c) {
            case '"': {  // STRING
                int64_t start = ii++;
                while (true) {
                    if (ii == inpLen)
                        throw JsonError(
                            "Unterminated string literal starting at position " +
                                std::to_string(start),
                            inp[(size_t)(ii - 1)], ii - 1);
                    c = inp[(size_t)ii];
                    if (c == '\n')
                        throw JsonError(
                            "Unterminated string literal starting at position " +
                                std::to_string(start),
                            c, ii);
                    if (c == '"') break;
                    if (c == '\\') {
                        if (ii >= inpLen - 2)
                            throw JsonError(
                                "Unterminated string literal starting at position " +
                                    std::to_string(start),
                                c, ii);
                        char nextChar = inp[(size_t)(ii + 1)];
                        if (nextChar == '"' || isEscapeMapped(nextChar)) {
                            ii += 2;
                            continue;
                        }
                        if (nextChar == 'u') {
                            ii = parseHexadecimal(inp, 4, ii + 2) - 1;
                        } else {
                            throw JsonError("Invalidly escaped char", nextChar,
                                            ii + 1);
                        }
                    } else {
                        // unicodeExtraBytes parity, counted on lead bytes:
                        // 2-byte seq → +1, 3-byte → +2, 4-byte → +2
                        unsigned char uc = (unsigned char)c;
                        if ((uc & 0xE0) == 0xC0)
                            extraSoFar += 1;
                        else if ((uc & 0xF0) == 0xE0)
                            extraSoFar += 2;
                        else if ((uc & 0xF8) == 0xF0)
                            extraSoFar += 2;
                    }
                    ii++;
                }
                return ii + 1;
            }
            case '-':
            case '0':
            case '1':
            case '2':
            case '3':
            case '4':
            case '5':
            case '6':
            case '7':
            case '8':
            case '9': {  // NUMBER
                int parsed = 1;
                if (c == '-') ii++;
                while (ii < inpLen) {
                    c = inp[(size_t)ii];
                    if (c >= '0' && c <= '9') {
                        ii++;
                    } else if (c == '.') {
                        if (parsed != 1)
                            throw JsonError("Number with two decimal points", c,
                                            ii);
                        parsed = 3;
                        ii++;
                    } else if (c == 'e' || c == 'E') {
                        if ((parsed & 4) != 0) break;
                        parsed += 4;
                        if (ii < inpLen - 1) {
                            c = inp[(size_t)++ii];
                            if (c == '+' || c == '-') ii++;
                        }
                    } else if (c == '/') {
                        // upstream parity: fraction resets number parsing
                        parsed = 1;
                        ii++;
                    } else {
                        break;
                    }
                }
                return ii;
            }
            case '[': {  // ARRAY
                recursionDepth++;
                alreadySeenComma = false;
                recDepth1 = recursionDepth == 1;
                c = at(inp, ++ii);
                if (recursionDepth == kMaxRecursionDepth)
                    throw JsonError("Maximum recursion depth (512) reached", c,
                                    ii);
                elementCount = 0;
                while (ii < inpLen) {
                    ii = consumeWhiteSpace(inp, ii);
                    c = at(inp, ii);
                    if (c == ',') {
                        if (alreadySeenComma)
                            throw JsonError(
                                "Two consecutive commas after element " +
                                    std::to_string(elementCount - 1) +
                                    " of array",
                                c, ii);
                        alreadySeenComma = true;
                        if (elementCount == 0)
                            throw JsonError("Comma before first value in array",
                                            c, ii);
                        ii++;
                        continue;
                    } else if (c == ']') {
                        if (alreadySeenComma)
                            throw JsonError("Comma after last element of array",
                                            c, ii);
                        return ii + 1;
                    } else {
                        if (elementCount > 0 && !alreadySeenComma)
                            throw JsonError("No comma between array members", c,
                                            ii);
                        if (recDepth1 && chunkJustEnded) {
                            lastBoundary = ii;
                            chunkJustEnded = false;
                        }
                        ii = parseSomething(inp, recursionDepth, ii);
                        elementCount++;
                        alreadySeenComma = false;
                        // upstream compares the CHAR index (= byte − extra)
                        // against the byte-based boundary + chunkSize
                        if (recDepth1 &&
                            ii - extraSoFar >= lastBoundary + chunkSize) {
                            chunkJustEnded = true;
                            isArray = true;
                            chunks.emplace_back(lastBoundary, ii);
                        }
                    }
                }
                throw JsonError("Unterminated array", c, ii);
            }
            case '{': {  // OBJECT
                recursionDepth++;
                alreadySeenComma = false;
                recDepth1 = recursionDepth == 1;
                c = at(inp, ++ii);
                if (recursionDepth == kMaxRecursionDepth)
                    throw JsonError("Maximum recursion depth (512) reached", c,
                                    ii);
                elementCount = 0;
                while (ii < inpLen) {
                    ii = consumeWhiteSpace(inp, ii);
                    c = at(inp, ii);
                    if (c == ',') {
                        if (alreadySeenComma)
                            throw JsonError(
                                "Two consecutive commas after key-value pair " +
                                    std::to_string(elementCount - 1) +
                                    " of object",
                                c, ii);
                        alreadySeenComma = true;
                        if (elementCount == 0)
                            throw JsonError(
                                "Comma before first value in object", c, ii);
                        ii++;
                        continue;
                    } else if (c == '}') {
                        if (alreadySeenComma)
                            throw JsonError(
                                "Comma after last key-value pair of object", c,
                                ii);
                        return ii + 1;
                    } else if (c == '"') {
                        if (elementCount > 0 && !alreadySeenComma)
                            throw JsonError(
                                "No comma after key-value pair " +
                                    std::to_string(elementCount - 1) +
                                    " in object",
                                c, ii);
                        if (recDepth1 && chunkJustEnded) {
                            lastBoundary = ii;
                            chunkJustEnded = false;
                        }
                        ii = parseSomething(inp, recursionDepth, ii);
                        if (at(inp, ii) != ':') ii = consumeWhiteSpace(inp, ii);
                        if (at(inp, ii) != ':')
                            throw JsonError(
                                "No ':' between key " +
                                    std::to_string(elementCount) +
                                    " and value " +
                                    std::to_string(elementCount) + " of object",
                                c, ii);
                        ii = consumeWhiteSpace(inp, ii + 1);
                        ii = parseSomething(inp, recursionDepth, ii);
                        elementCount++;
                        alreadySeenComma = false;
                        if (recDepth1 &&
                            ii - extraSoFar >= lastBoundary + chunkSize) {
                            chunkJustEnded = true;
                            isObject = true;
                            chunks.emplace_back(lastBoundary, ii);
                        }
                    } else {
                        throw JsonError("Key in object (would be key " +
                                            std::to_string(elementCount) +
                                            ") must be string",
                                        c, ii);
                    }
                }
                throw JsonError("Unterminated object", c, ii);
            }
            case 'n':  // null
                if (inp.compare((size_t)ii + 1, 3, "ull") == 0 &&
                    ii + 4 <= inpLen)
                    return ii + 4;
                throw JsonError("Expected literal starting with 'n' to be 'null'",
                                at(inp, ii + 1), ii + 1);
            case 't':  // true
                if (inp.compare((size_t)ii + 1, 3, "rue") == 0 &&
                    ii + 4 <= inpLen)
                    return ii + 4;
                throw JsonError("Expected literal starting with 't' to be 'true'",
                                at(inp, ii + 1), ii + 1);
            case 'f':  // false
                if (inp.compare((size_t)ii + 1, 4, "alse") == 0 &&
                    ii + 5 <= inpLen)
                    return ii + 5;
                throw JsonError(
                    "Expected literal starting with 'f' to be 'false'",
                    at(inp, ii + 1), ii + 1);
            default:
                throw JsonError("Badly located character", c, ii);
        }
    }
    return ii;
}

void JsonChunker::parse() {
    if (finished) return;
    isObject = false;
    isArray = false;
    chunkJustEnded = false;
    lastBoundary = 0;
    extraSoFar = 0;
    std::string inp = fhand.read(0, fhand.length());
    int64_t length = (int64_t)inp.size();
    if (length == 0) throw JsonError("no input");
    int64_t ii = consumeWhiteSpace(inp, 0);
    if (ii >= length) throw JsonError("Json string is only whitespace");
    ii = parseSomething(inp, 0, ii);
    ii = consumeWhiteSpace(inp, ii);
    if (ii < length) {
        char lastC = inp[(size_t)(length - 1)];
        throw JsonError(std::string("At end of valid JSON document, got ") +
                            lastC + " instead of EOF",
                        lastC, length - 1);
    }
    // add one more chunk after the last chunk that was added normally.
    // Upstream does this scan in CHAR indices and converts back to bytes
    // with the TOTAL extra-byte count; replicate exactly.
    auto isElementStart = [](unsigned char c) {
        return c == '[' || c == '{' || c == '"' || c == 't' || c == 'f' ||
               c == 'n' || c == '-' || ('0' <= c && c <= '9');
    };
    int64_t startOfLastChunk = 0;
    if (!chunks.empty()) {
        if (extraSoFar == 0) {
            // pure ASCII: chars == bytes
            startOfLastChunk = chunks.back().end;
            for (int64_t start = startOfLastChunk; start < length; start++) {
                if (isElementStart((unsigned char)inp[(size_t)start])) {
                    startOfLastChunk = start;
                    break;
                }
            }
        } else {
            int64_t startChar = chunks.back().end - extraSoFar;
            // walk to the byte position of UTF-16 unit index startChar
            int64_t charIdx = 0, byteIdx = 0;
            auto step = [&](void) {
                unsigned char c = (unsigned char)inp[(size_t)byteIdx];
                if (c < 0x80) { byteIdx += 1; charIdx += 1; }
                else if ((c & 0xE0) == 0xC0) { byteIdx += 2; charIdx += 1; }
                else if ((c & 0xF0) == 0xE0) { byteIdx += 3; charIdx += 1; }
                else { byteIdx += 4; charIdx += 2; }  // surrogate pair
            };
            while (byteIdx < length && charIdx < startChar) step();
            int64_t foundChar = startChar;
            while (byteIdx < length) {
                unsigned char c = (unsigned char)inp[(size_t)byteIdx];
                if (c < 0x80 && isElementStart(c)) {
                    foundChar = charIdx;
                    break;
                }
                step();
            }
            startOfLastChunk = foundChar + extraSoFar;
        }
    }
    chunks.emplace_back(startOfLastChunk, length);
    finished = true;
}

void JsonChunker::addAllChunks() {
    if (finished) return;
    try {
        parse();
    } catch (const std::exception &e) {
        lastError = std::string("Error while parsing JSON. Defaulting to "
                                "same-size chunks.\nError message:\n") +
                    e.what();
        chunks.clear();
        isObject = false;
        isArray = false;
        for (int64_t chunkBegin = 0; chunkBegin < fhand.length();
             chunkBegin += chunkSize) {
            int64_t chunkEnd = chunkBegin + chunkSize;
            if (chunkEnd > fhand.length()) chunkEnd = fhand.length();
            chunks.emplace_back(chunkBegin, chunkEnd);
        }
        finished = true;
    }
    if (previewLength > 0)
        for (Chunk &chunk : chunks) addPreview(chunk, previewLength);
}

std::string JsonChunker::readChunk(int chunkNum) {
    chunkSelected = chunkNum;
    if (chunkNum > (int)chunks.size() - 1)
        throw std::out_of_range("This JSON file has only " +
                                std::to_string(chunks.size()) +
                                " chunks, can't go to chunk " +
                                std::to_string(chunkNum + 1));
    const Chunk &chunk = chunks[(size_t)chunkNum];
    std::string openBracket, closeBracket;
    if (isObject) {
        if (chunkNum != 0) openBracket = "{";
        if (chunkNum != (int)chunks.size() - 1) closeBracket = "}";
    } else if (isArray) {
        if (chunkNum != 0) openBracket = "[";
        if (chunkNum != (int)chunks.size() - 1) closeBracket = "]";
    }
    return openBracket + fhand.read(chunk.start, chunk.end - chunk.start) +
           closeBracket;
}

void JsonChunker::reset() {
    chunks.clear();
    finished = false;
    chunkSelected = -1;
    lastBoundary = 0;
    chunkJustEnded = false;
    extraSoFar = 0;
    isObject = false;
    isArray = false;
    lastError.clear();
}

void JsonChunker::reset(const std::string & /*delimiterEscaped*/,
                        int64_t minC, int64_t maxC) {
    chunkSize = (minC + maxC) / 2;
    reset();
}

}  // namespace hf
