// HugeFiles.macos — stream find/replace implementation.

#include "HfFindReplace.h"

#include <unistd.h>

#include <cstdio>
#include <regex>

namespace hf {

static std::string regexEscape(const std::string &s) {
    // Regex.Escape parity: escape ECMAScript metacharacters
    static const std::string meta = R"(\^$.|?*+()[]{})";
    std::string out;
    out.reserve(s.size() * 2);
    for (char c : s) {
        if (meta.find(c) != std::string::npos) out.push_back('\\');
        out.push_back(c);
    }
    return out;
}

static bool compilePattern(const std::string &patternRaw, bool isRegex,
                           bool ignoreCase, std::regex &out,
                           std::string &error) {
    std::string pattern = unescapeDelimiter(patternRaw);  // \r \n \t hack
    if (!isRegex) pattern = regexEscape(pattern);
    auto flags = std::regex::ECMAScript | std::regex::optimize;
    if (ignoreCase) flags |= std::regex::icase;
    try {
        out.assign(pattern, flags);
    } catch (const std::regex_error &e) {
        error = std::string("Invalid regular expression: ") + e.what();
        return false;
    }
    return true;
}

SearchResult searchChunks(BaseChunker &chunker, const std::string &pattern,
                          bool isRegex, bool ignoreCase,
                          const std::function<bool()> &cancelled) {
    SearchResult result;
    std::regex regex;
    if (!compilePattern(pattern, isRegex, ignoreCase, regex, result.error))
        return result;
    try {
        for (int ii = 0; ii < (int)chunker.chunks.size(); ii++) {
            if (cancelled && cancelled()) {
                result.error = "cancelled";
                return result;
            }
            const Chunk &chunk = chunker.chunks[(size_t)ii];
            std::string text = chunker.readChunkRaw(chunk);
            ChunkMatches cm;
            cm.chunkStart = chunk.start;
            cm.chunkIndex = ii;
            auto begin = std::sregex_iterator(text.begin(), text.end(), regex);
            auto end = std::sregex_iterator();
            for (auto it = begin; it != end; ++it) {
                cm.totalMatches++;
                if ((int64_t)cm.shown.size() < 100)
                    cm.shown.emplace_back((int64_t)it->position(), it->str());
                // guard against zero-length match infinite loops is built
                // into sregex_iterator (it advances past empty matches)
            }
            if (cm.totalMatches == 0) continue;
            result.totalMatchCount += cm.totalMatches;
            result.shownMatchCount += (int64_t)cm.shown.size();
            result.perChunk.push_back(std::move(cm));
        }
    } catch (const std::exception &e) {
        result.error =
            std::string("While trying to find/replace in a chunk, got the "
                        "following error:\n") +
            e.what();
        return result;
    }
    result.ok = true;
    return result;
}

ReplaceResult replaceChunksToFile(BaseChunker &chunker,
                                  const std::string &pattern, bool isRegex,
                                  bool ignoreCase,
                                  const std::string &replacement,
                                  bool overwrite,
                                  const std::string &targetPath, bool isJson,
                                  const std::function<bool()> &cancelled) {
    ReplaceResult result;
    std::regex regex;
    if (!compilePattern(pattern, isRegex, ignoreCase, regex, result.error))
        return result;

    std::string originalName = chunker.fname;
    std::string outPath;
    FILE *out = nullptr;
    if (overwrite) {
        // temp file next to the original so the final rename stays on-volume
        std::string tmpl = originalName + ".hfreplace.XXXXXX";
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        int fd = mkstemp(buf.data());
        if (fd < 0) {
            result.error = "Could not create a temporary file next to " +
                           originalName;
            return result;
        }
        outPath = buf.data();
        out = fdopen(fd, "wb");
    } else {
        if (targetPath.empty()) {
            result.error =
                "Either the original file must be overwritten or you must "
                "enter a valid file name to write to";
            return result;
        }
        if (access(targetPath.c_str(), F_OK) == 0) {
            result.error = "Can't replace to filename " + targetPath +
                           ", because a file with that name already exists.";
            return result;
        }
        outPath = targetPath;
        out = fopen(outPath.c_str(), "wbx");
    }
    if (!out) {
        result.error = "Could not open " + outPath + " for writing";
        if (overwrite && !outPath.empty()) unlink(outPath.c_str());
        return result;
    }

    bool failed = false;
    try {
        int chunkCount = (int)chunker.chunks.size();
        for (int ii = 0; ii < chunkCount; ii++) {
            if (cancelled && cancelled()) {
                result.error = "cancelled";
                failed = true;
                break;
            }
            std::string text =
                chunker.readChunkRaw(chunker.chunks[(size_t)ii]);
            // upstream parity: the \r\n\t unescape hack applies to the
            // pattern box only, not the replacement box
            std::string replaced =
                std::regex_replace(text, regex, replacement);
            if (fwrite(replaced.data(), 1, replaced.size(), out) !=
                replaced.size()) {
                result.error = "Write failed on " + outPath;
                failed = true;
                break;
            }
            if (isJson && ii < chunkCount - 1) fputc(',', out);
        }
    } catch (const std::exception &e) {
        result.error =
            std::string("While trying to find/replace in a chunk, got the "
                        "following error:\n") +
            e.what();
        failed = true;
    }
    fclose(out);
    if (failed) {
        unlink(outPath.c_str());
        return result;
    }

    if (overwrite) {
        if (rename(outPath.c_str(), originalName.c_str()) != 0) {
            unlink(outPath.c_str());
            result.error =
                "Could not overwrite the original file. Make sure it's not "
                "being used by another process.";
            return result;
        }
        // re-open the (replaced) original so the chunker stays usable
        std::string err;
        chunker.chooseNewFile(originalName, err);
        result.writtenPath = originalName;
    } else {
        result.writtenPath = outPath;
    }
    result.ok = true;
    return result;
}

}  // namespace hf
