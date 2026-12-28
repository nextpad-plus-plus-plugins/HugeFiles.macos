// HugeFiles.macos — engine unit tests.
// Build: cmake --build build-rel --target hf_test && ./build-rel/hf_test <fixturedir>
// The TextChunker and JsonChunker expectations are copied verbatim from the
// upstream test suites (Tests/TextChunkerTests.cs, Tests/JsonChunkerTests.cs),
// run against byte-identical copies of the upstream testfiles.

#include "HfChunker.h"
#include "HfFindReplace.h"
#include "HfSettings.h"

#include <unistd.h>

#include <cstdio>
#include <cstring>
#include <fstream>
#include <vector>

using namespace hf;

static int g_pass = 0, g_fail = 0;
#define CHECK(cond, what)                               \
    do {                                                \
        if (cond) { g_pass++; }                         \
        else { g_fail++; printf("[FAIL] %s\n", what); } \
    } while (0)

static std::string g_dir;

struct ExpChunk { int64_t start, end; };

static bool chunksEqual(const std::vector<Chunk> &got,
                        const std::vector<ExpChunk> &want, const char *label) {
    if (got.size() != want.size()) {
        printf("  %s: expected %zu chunks, got %zu\n", label, want.size(),
               got.size());
        for (auto &c : got) printf("    (%lld,%lld)\n", (long long)c.start, (long long)c.end);
        return false;
    }
    for (size_t i = 0; i < got.size(); i++) {
        if (got[i].start != want[i].start || got[i].end != want[i].end) {
            printf("  %s: chunk %zu expected (%lld,%lld) got (%lld,%lld)\n",
                   label, i, (long long)want[i].start, (long long)want[i].end,
                   (long long)got[i].start, (long long)got[i].end);
            return false;
        }
    }
    return true;
}

static void textChunkerCase(const char *fname, const char *delim,
                            int64_t minC, int64_t maxC, bool autoInfer,
                            const std::vector<ExpChunk> &want,
                            const char *label) {
    TextChunker tc(delim, minC, maxC);
    tc.autoInferBestDelimiterAndTolerance = autoInfer;
    tc.previewLength = 20;
    std::string err;
    if (!tc.openFile(g_dir + "/" + fname, err)) {
        CHECK(false, (std::string(label) + " open: " + err).c_str());
        return;
    }
    tc.addAllChunks();
    CHECK(chunksEqual(tc.chunks, want, label), label);
}

static void jsonChunkerCase(const char *fname, int64_t minC, int64_t maxC,
                            const std::vector<ExpChunk> &want,
                            const char *label) {
    JsonChunker jc(minC, maxC);
    std::string err;
    if (!jc.openFile(g_dir + "/" + fname, err)) {
        CHECK(false, (std::string(label) + " open: " + err).c_str());
        return;
    }
    try {
        jc.parse();
    } catch (const std::exception &e) {
        printf("  %s: parse error: %s\n", label, e.what());
        CHECK(false, label);
        return;
    }
    CHECK(chunksEqual(jc.chunks, want, label), label);
}

static std::string slurp(const std::string &path) {
    std::ifstream in(path, std::ios::binary);
    return std::string((std::istreambuf_iterator<char>(in)),
                       std::istreambuf_iterator<char>());
}

static void writeFile(const std::string &path, const std::string &content) {
    std::ofstream out(path, std::ios::binary);
    out << content;
}

int main(int argc, char **argv) {
    g_dir = argc > 1 ? argv[1] : "test/fixtures";

    // ── TextChunker: upstream TextChunkerTests.cs cases ─────────────────────
    textChunkerCase("bad_json.json", "\\r\\n", 80, 120, false,
                    {{0, 96}, {96, 192}, {192, 297}, {297, 401}, {401, 493},
                     {493, 589}, {589, 599}},
                    "text: standard small chunks, no inference");
    textChunkerCase("bad_json.json", "`", 80, 120, true,
                    {{0, 96}, {96, 192}, {192, 297}, {297, 401}, {401, 493},
                     {493, 589}, {589, 599}},
                    "text: auto-inference finds \\r\\n");
    textChunkerCase("bad_json.json", "\\r\\n", 150, 150, false,
                    {{0, 150}, {150, 300}, {300, 450}, {450, 599}},
                    "text: exact 150-byte chunks");
    textChunkerCase("bad_json.json", "\\r\\n", 150, 150, true,
                    {{0, 150}, {150, 300}, {300, 450}, {450, 599}},
                    "text: exact 150 even with inference on");
    textChunkerCase("bad_json.json", "", 160, 240, false,
                    {{0, 200}, {200, 400}, {400, 599}},
                    "text: empty delim forces 200");
    textChunkerCase("bad_json.json", "", 190, 210, true,
                    {{0, 200}, {200, 400}, {400, 599}},
                    "text: empty delim 200 with inference on");
    textChunkerCase("bad_json.json", "`", 80, 120, false,
                    {{0, 120}, {120, 240}, {240, 360}, {360, 480}, {480, 599}},
                    "text: delim not found in file");
    textChunkerCase("num_array.json", "\\r\\n", 8, 32, false,
                    {{0, 32}, {32, 64}, {64, 96}, {96, 101}},
                    "text: \\r\\n delim on \\n file");
    textChunkerCase("num_array.json", "\\r\\n", 8, 32, true,
                    {{0, 18}, {18, 38}, {38, 63}, {63, 81}, {81, 101}},
                    "text: inference switches to \\n");
    textChunkerCase("num_array.json", "\\n", 8, 32, false,
                    {{0, 18}, {18, 38}, {38, 63}, {63, 81}, {81, 101}},
                    "text: \\n delim on \\n file");
    textChunkerCase("unicode.json", "\\r", 8, 32, false,
                    {{0, 23}, {23, 45}, {45, 68}, {68, 82}, {82, 96},
                     {96, 110}, {110, 124}, {124, 138}, {138, 158}},
                    "text: \\r delim on \\r unicode file");

    // ── JsonChunker: upstream JsonChunkerTests.cs cases ─────────────────────
    jsonChunkerCase("bad_json.json", 80, 120,
                    {{0, 450}, {453, 596}, {596, 599}},
                    "json: nested object incl. unicode");
    jsonChunkerCase("num_array.json", 8, 32,
                    {{0, 25}, {31, 61}, {67, 89}, {95, 101}},
                    "json: array of ints and floats");
    jsonChunkerCase("unicode.json", 18, 38,
                    {{0, 43}, {49, 94}, {100, 156}, {156, 158}},
                    "json: array of unicode strings");
    jsonChunkerCase("simple_object.json", 8, 32,
                    {{0, 38}, {45, 83}, {90, 110}, {117, 128}},
                    "json: object with non-iterable values");
    jsonChunkerCase("baseball2.json", 70, 110,
                    {{0, 200}, {204, 402}, {402, 407}},
                    "json: array of objects mapping to arrays");
    jsonChunkerCase("array_of_arrays.json", 8, 32,
                    {{0, 54}, {61, 111}, {118, 170}, {170, 173}},
                    "json: array of arrays of scalars");
    jsonChunkerCase("num_array compressed.json", 6, 20,
                    {{0, 14}, {15, 34}, {35, 50}, {51, 61}},
                    "json: numbers, no whitespace");
    jsonChunkerCase("bad_json compressed.json", 8, 32,
                    {{0, 29}, {30, 145}, {146, 226}, {226, 227}},
                    "json: bad_json with no whitespace");

    // upstream: chunker chunks correctly after switching between files
    {
        JsonChunker jc(80, 120);
        std::string err;
        jc.openFile(g_dir + "/bad_json.json", err);
        jc.parse();
        std::vector<ExpChunk> want1 = {{0, 450}, {453, 596}, {596, 599}};
        CHECK(chunksEqual(jc.chunks, want1, "json switch 1"), "json: first file before switch");
        jc.reset(",", 8, 32);
        jc.chooseNewFile(g_dir + "/num_array.json", err);
        jc.parse();
        std::vector<ExpChunk> want2 = {{0, 25}, {31, 61}, {67, 89}, {95, 101}};
        CHECK(chunksEqual(jc.chunks, want2, "json switch 2"), "json: chunks right after file switch");
    }

    // ── readChunk semantics ─────────────────────────────────────────────────
    {
        // JSON array: non-first chunks get "[", non-last get "]"
        JsonChunker jc(8, 32);
        std::string err;
        jc.openFile(g_dir + "/num_array.json", err);
        jc.addAllChunks();
        CHECK(jc.lastError.empty(), "json addAllChunks clean");
        std::string c0 = jc.readChunk(0);
        std::string c1 = jc.readChunk(1);
        std::string cLast = jc.readChunk((int)jc.chunks.size() - 1);
        CHECK(c0.front() == '[' && c0.back() == ']',
              "json chunk 0: natural [ + appended ]");
        CHECK(c1.front() == '[' && c1.back() == ']' && c1[1] != '[',
              "json middle chunk: bracket-wrapped");
        CHECK(cLast.front() == '[' && cLast.back() == ']',
              "json last chunk: prepended [ + natural ]");
        CHECK(jc.chunkSelected == (int)jc.chunks.size() - 1,
              "readChunk sets chunkSelected");
        bool threw = false;
        try { jc.readChunk(99); } catch (const std::out_of_range &) { threw = true; }
        CHECK(threw, "json readChunk out of range throws");

        // regression (probe finding): a file with a trailing newline after
        // the closing bracket keeps that tail in the LAST chunk — no
        // close-bracket is appended, so the text ends with the document's
        // own whitespace (upstream parity: final chunk end = file length)
        std::string tailPath = g_dir + "/tail_tmp.json";
        writeFile(tailPath, "[\n  1,\n  2,\n  3,\n  4,\n  5\n]\n");
        JsonChunker jtail(6, 10);  // chunkSize 8 -> several chunks
        jtail.openFile(tailPath, err);
        jtail.addAllChunks();
        CHECK(jtail.chunks.size() >= 2, "tail fixture multi-chunk");
        std::string tailChunk = jtail.readChunk((int)jtail.chunks.size() - 1);
        CHECK(tailChunk.size() >= 2 && tailChunk.front() == '[' &&
                  tailChunk.back() == '\n' &&
                  tailChunk[tailChunk.size() - 2] == ']',
              "last chunk keeps document tail incl. trailing newline");
        CHECK(jtail.chunks.back().end == (int64_t)jtail.fileLength(),
              "last chunk end == file length");
        unlink(tailPath.c_str());
    }
    {
        // TextChunker readChunk lazily extends; bytes match file windows
        TextChunker tc("\\n", 8, 32);
        tc.previewLength = 20;
        std::string err;
        tc.openFile(g_dir + "/num_array.json", err);
        std::string whole = slurp(g_dir + "/num_array.json");
        std::string c2 = tc.readChunk(2);  // forces lazy AddChunk x3
        CHECK(tc.chunks.size() >= 3, "lazy extension reached chunk 2");
        CHECK(c2 == whole.substr((size_t)tc.chunks[2].start,
                                 (size_t)(tc.chunks[2].end - tc.chunks[2].start)),
              "readChunk returns exact file window");
        CHECK(!tc.chunks[0].preview.empty(), "preview populated");
        CHECK(tc.chunks[0].preview.find("\\n") != std::string::npos ||
                  tc.chunks[0].preview.find('\n') == std::string::npos,
              "preview escapes newlines");
    }

    // ── JSON fallback on invalid JSON ───────────────────────────────────────
    {
        std::string bad = g_dir + "/invalid_tmp.json";
        writeFile(bad, "{\"a\": [1, 2,, 3]}");
        JsonChunker jc(4, 8);
        std::string err;
        jc.openFile(bad, err);
        jc.addAllChunks();
        CHECK(!jc.lastError.empty(), "invalid JSON records lastError");
        CHECK(jc.finished && !jc.chunks.empty(), "fallback same-size chunks");
        int64_t expectChunks = (17 + 5) / 6;  // ceil(len/chunkSize), chunkSize=(4+8)/2=6
        CHECK((int64_t)jc.chunks.size() == expectChunks,
              "fallback chunk count = ceil(len/chunkSize)");
        unlink(bad.c_str());
    }

    // ── estimatedChunkCount ─────────────────────────────────────────────────
    {
        TextChunker tc("\\n", 10, 10);
        std::string err;
        tc.openFile(g_dir + "/bad_json.json", err);  // 599 bytes
        CHECK(tc.estimatedChunkCount(10) == 59, "estimatedChunkCount");
    }

    // ── find/replace engine ─────────────────────────────────────────────────
    {
        std::string path = g_dir + "/fr_tmp.txt";
        std::string content;
        for (int i = 0; i < 200; i++)
            content += "line " + std::to_string(i) + " cat and CAT dog\n";
        writeFile(path, content);
        TextChunker tc("\\n", 400, 600);
        std::string err;
        tc.openFile(path, err);
        tc.addAllChunks();
        CHECK(tc.chunks.size() > 3, "multi-chunk find/replace fixture");

        SearchResult sr = searchChunks(tc, "cat", false, false, nullptr);
        CHECK(sr.ok, "literal search ok");
        CHECK(sr.totalMatchCount == 200, "literal case-sensitive count");

        SearchResult sri = searchChunks(tc, "cat", false, true, nullptr);
        CHECK(sri.ok && sri.totalMatchCount == 400, "ignore-case count");

        SearchResult srx = searchChunks(tc, "line \\d+", true, false, nullptr);
        CHECK(srx.ok && srx.totalMatchCount == 200, "regex count");
        CHECK(!srx.perChunk.empty() &&
                  srx.perChunk[0].shown.size() ==
                      (size_t)std::min<int64_t>(srx.perChunk[0].totalMatches, 100),
              "shown capped at 100 per chunk");
        // offsets are within-chunk; verify first match of first chunk
        CHECK(srx.perChunk[0].shown[0].first == 0 &&
                  srx.perChunk[0].shown[0].second == "line 0",
              "regex match offset+text");

        SearchResult bad = searchChunks(tc, "([", true, false, nullptr);
        CHECK(!bad.ok && !bad.error.empty(), "invalid regex reports error");

        // replace to a NEW file
        std::string target = g_dir + "/fr_out_tmp.txt";
        unlink(target.c_str());
        ReplaceResult rr = replaceChunksToFile(tc, "cat", false, false,
                                               "ferret", false, target, false,
                                               nullptr);
        CHECK(rr.ok, "replace-to-file ok");
        std::string replaced = slurp(target);
        std::string expected = content;
        size_t pos = 0;
        while ((pos = expected.find("cat", pos)) != std::string::npos) {
            expected.replace(pos, 3, "ferret");
            pos += 6;
        }
        CHECK(replaced == expected, "replace-to-file content exact");
        // existing target refused
        ReplaceResult rr2 = replaceChunksToFile(tc, "cat", false, false, "x",
                                                false, target, false, nullptr);
        CHECK(!rr2.ok && rr2.error.find("already exists") != std::string::npos,
              "existing target refused");
        unlink(target.c_str());

        // overwrite-in-place via same-dir temp + rename
        ReplaceResult rr3 = replaceChunksToFile(tc, "dog", false, false,
                                                "DOG!", true, "", false,
                                                nullptr);
        CHECK(rr3.ok && rr3.writtenPath == path, "overwrite ok");
        std::string after = slurp(path);
        CHECK(after.find("dog") == std::string::npos &&
                  after.find("DOG!") != std::string::npos,
              "overwrite replaced content");
        CHECK(tc.fname == path && tc.fileLength() == (int64_t)after.size(),
              "chunker rebound to replaced file");
        unlink(path.c_str());
    }

    // ── JSON replace keeps commas between chunks ────────────────────────────
    {
        JsonChunker jc(8, 32);
        std::string err;
        jc.openFile(g_dir + "/num_array.json", err);
        jc.addAllChunks();
        std::string target = g_dir + "/json_out_tmp.json";
        unlink(target.c_str());
        ReplaceResult rr = replaceChunksToFile(jc, "2\\.5", true, false,
                                               "9.9", false, target, true,
                                               nullptr);
        CHECK(rr.ok, "json replace ok");
        std::string out = slurp(target);
        // result must still be valid JSON: re-chunk it
        JsonChunker verify(1000, 2000);
        verify.openFile(target, err);
        bool valid = true;
        try { verify.parse(); } catch (...) { valid = false; }
        CHECK(valid, "json replace output is valid JSON");
        CHECK(out.find("9.9") != std::string::npos, "json replacement applied");
        unlink(target.c_str());
    }

    // ── preview UTF-8 boundary safety ───────────────────────────────────────
    {
        std::string p = g_dir + "/utf8_tmp.txt";
        writeFile(p, "ab\xC3\xA9\xC3\xA9xyz");  // "abééxyz"
        TextChunker tc("\\n", 100, 200);
        tc.previewLength = 4;  // cuts into the middle of the second é
        std::string err;
        tc.openFile(p, err);
        tc.addChunk();
        // preview must not end with a dangling UTF-8 lead/continuation byte
        const std::string &pv = tc.chunks[0].preview;
        CHECK(pv == "ab\xC3\xA9" || pv == "ab",
              "preview truncated at UTF-8 boundary");
        unlink(p.c_str());
    }

    // ── delimiter unescape + settings round trip ────────────────────────────
    {
        CHECK(unescapeDelimiter("\\r\\n") == "\r\n", "unescape \\r\\n");
        CHECK(unescapeDelimiter("abc") == "abc", "unescape passthrough");

        char tmpl[] = "/tmp/hf_test_XXXXXX";
        std::string dir = mkdtemp(tmpl);
        std::string ini = dir + "/HugeFiles.ini";
        Settings s;
        s.load(ini);  // creates with defaults
        CHECK(s.minChunk == 180000 && s.maxChunk == 220000 &&
                  s.delimiter == "\\r\\n" && s.parseJsonAsJson &&
                  !s.parseNonJsonAsJson && !s.quietMode,
              "settings defaults");
        s.minChunk = 1000;
        s.maxChunk = 2000;
        s.quietMode = true;
        s.delimiter = "\\n";
        CHECK(s.save(), "settings save");
        Settings s2;
        s2.load(ini);
        CHECK(s2.minChunk == 1000 && s2.maxChunk == 2000 && s2.quietMode &&
                  s2.delimiter == "\\n",
              "settings persist");
        // validation fix: minChunk > maxChunk collapses to maxChunk
        writeFile(ini, "minChunk=500\nmaxChunk=100\n");
        Settings s3;
        s3.load(ini);
        CHECK(s3.minChunk == 100 && s3.maxChunk == 100,
              "minChunk>maxChunk fixed on load");
        unlink(ini.c_str());
        rmdir(dir.c_str());
    }

    printf("RESULT: %s (%d pass, %d fail)\n", g_fail ? "FAILURES" : "ALL PASS",
           g_pass, g_fail);
    return g_fail ? 1 : 0;
}
