# HfProbe — in-app test package for HugeFiles.macos

Offline engine tests already green: `cmake --build build-rel --target
hf_test && ./build-rel/hf_test test/fixtures` → **62 checks, 0 failures**
(all 19 upstream TextChunker/JsonChunker boundary cases mirrored verbatim
against byte-identical upstream testfiles, readChunk bracket semantics,
JSON-error fallback, find/replace search/replace/overwrite, UTF-8 preview
safety, settings round trip).

## Run (orchestrator only)

1. Install the plugin: `cmake --install build-rel` (dylib only).
2. Build + install the probe: `cmake --build build-rel --target HfProbe`,
   copy `build-rel/HfProbe.dylib` to `plugins/HfProbe/HfProbe.dylib`.
3. Seed `plugins/Config/HugeFiles/HugeFiles.ini` with `quietMode=true`
   before launch (the probe re-seeds and hot-reloads it at step 0 anyway:
   delimiter \n, minChunk 1000, maxChunk 2000, previewLength 20,
   autoInfer false, parseJsonAsJson true — **quietMode suppresses every
   informational alert, so no modals**).
4. Launch with a keeper tab; wait for
   `/tmp/claude-502/g02-probe/hf-probe-done` (~10 s), read `hf-probe.log`.

Self-driving via dlsym test hooks (hfTestOpenPath/Command/State/ChunkInfo/
ReloadSettings/ChunksToFolder) plus real-window driving for find/replace
(fields found by NSUserInterfaceItemIdentifier, buttons clicked via
performClick). Creates two tabs of its own (text chunk buffer + JSON chunk
buffer) and closes both at cleanup via SCI_SETSAVEPOINT + IDM_FILE_CLOSE
(41003). The keeper tab is never touched.

## Expected PASS list — validated 2026-12-28, ALL PASS (38 pass, 0 fail)

- dylib handle + 6 test hooks resolved + clean start state (3)
- menu: submenu present, 11 named items, 3 separators (3)
- text fixture: openPath, chunker ready (2)
- first chunk: new tab, bounds in [min,max], byte-exact text, ends on
  delimiter (4)
- next×2 / previous: sel tracking, exact file window, buffer reuse (4)
- last chunk: finished, contiguous chunks, full coverage, exact tail (4)
- panel: hidden → visible → hidden (3)
- JSON: openPath, extension routing, ≥2 chunks, fresh buffer,
  bracket-wrapped first chunk + last chunk (last chunk keeps the
  document's own tail whitespace before its closing bracket) (6)
- find/replace: window + fields, "Found 1 results", replace fields,
  byte-exact output file (5)
- chunks-to-folder: files written, one per chunk, concatenation ==
  original (3)
- exit file clears chunker (1)

(Counts above group to 29 log lines; some gates subsume into waits.)

## Cleanup

Remove `plugins/HfProbe/`, `/tmp/claude-502/g02-probe/hf-*`, and
`plugins/Config/HugeFiles/` (probe-seeded settings).

## Manual checks for the visual pass

Panel layout and chunk tree (choose a big file, step with ⏮◀▶⏭), the
Settings window, find/replace results tree and click-to-jump, About,
dark/light appearance of the panel.
