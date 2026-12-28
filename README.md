# HugeFiles for Nextpad++ (macOS)

Read, search and edit very large files, one chunk at a time — a native
macOS port of the [HugeFiles](https://github.com/molsonkiko/HugeFiles)
Notepad++ plugin by Mark Johnston Olson (molsonkiko), Apache-2.0.

The original is C#/WinForms; this port is a full ObjC++/AppKit rewrite
against the Nextpad++ macOS plugin API. The chunking engine
(`src/HfChunker.*`, `src/HfFindReplace.*`) is pure C++ with offline tests
that mirror the upstream test suites verbatim (`test/hf_test.cpp`, run
against byte-identical copies of the upstream testfiles).

## Features (upstream parity)

- Chunked viewing of files of any size: delimiter-bounded chunks within
  `[minChunk, maxChunk]` bytes, lazily discovered as you navigate
  (First/Previous/Next/Last chunk), rendered into one reused buffer.
- Automatic inference of the best delimiter and chunk tolerance.
- JSON mode (`.json` files, or everything if you ask): chunks are
  syntactically valid JSON windows of the top-level array/object, with
  bracket wrapping on display.
- Dockable chunk panel: file root + one row per discovered chunk with a
  byte-offset + preview label; click to open a chunk.
- Find/replace across the whole file without loading it: per-chunk regex
  or literal search (first 100 hits per chunk shown), and streaming
  replace that appends edited chunks to a new file (O(size) total) or
  atomically overwrites the original.
- Chunks to folder: write every chunk to `chunk_<start><ext>` files.

## Deliberate divergences from the Windows plugin

- **Buffer tracking**: the chunk buffer is tracked by BUFFERID and
  re-activated via `NPPM_ACTIVATEDOC`. Upstream matched the tab title
  string, which it documents as broken for renamed/untitled tabs.
- **Shortcuts**: upstream's Alt-only / Alt+Shift / Alt+arrow chords are
  either dropped by this host or collide with macOS window tiling; the
  port ships Ctrl+Option chords (F = choose file, 1/2/3/4 = first/prev/
  next/last chunk, H = chunk panel), all remappable.
- **Regex dialect**: ECMAScript (`std::regex`) instead of .NET Regex — no
  lookbehind; replacements use `$1`/`$&`/`$$`. The `\r \n \t` unescape
  hack in the pattern box is kept.
- **Overwrite temp file** is created next to the original (upstream used
  the system temp dir, which can make the final rename cross volumes).
- **quietMode** settings key (macOS addition): suppresses informational
  alerts and auto-confirms the "too many chunks" warning; used by
  automated runs.
- **"Run tests" menu entry** is replaced by the offline `hf_test` target.
- **Panel title** is "HugeFiles chunks" (upstream: "Open chunk"); the
  panel toggle never complains when no file is chosen, so panel restore
  at launch stays side-effect free.
- `Chunk.diffs` (defined but never populated upstream) is dropped.
- All offsets are byte offsets natively. The upstream JSON chunker's
  char/byte index mixing in the chunk-size trigger is replicated exactly
  (the upstream test expectations encode it); its `unicodeExtraBytes`
  bookkeeping is thereby unnecessary.

## Build

```
cmake -S . -B build-rel -DCMAKE_BUILD_TYPE=Release
cmake --build build-rel --target HugeFiles
cmake --build build-rel --target hf_test && ./build-rel/hf_test test/fixtures
```

Universal (arm64 + x86_64), minOS 11.0, version 1.0.0 stamped as the
Mach-O current_version. Installs to
`~/Library/Application Support/Nextpad++/plugins/HugeFiles/HugeFiles.dylib`;
settings in `plugins/Config/HugeFiles/HugeFiles.ini`.

## License

Apache-2.0 (same as upstream). Original plugin © Mark Johnston Olson.
macOS port: Andrew Letov.
