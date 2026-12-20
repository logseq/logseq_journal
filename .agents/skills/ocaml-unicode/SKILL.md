---
name: ocaml-unicode
description: Use when writing or reviewing OCaml text handling, UTF-8 or UTF-16 offsets, Unicode casing, escaping, hashing, truncation, or native bridges.
---

# OCaml Unicode

## Trace the representation

1. Follow one value from the producer through the first conversion to the consumer. Label each boundary as raw bytes, UTF-8 text, or JavaScript text. Name offset units explicitly, for example `start_utf16` or `max_bytes`.
2. Native OCaml strings index bytes. Melange text indexes UTF-16 code units. A packed byte string on Melange is valid only when the producer explicitly supplies bytes. Decode once at that boundary. Guessing from character values can turn `Â£中` into `£-`.
3. Choose the unit required by the consumer. For `A😀é` (e plus U+0301), expect 8 UTF-8 bytes, 5 UTF-16 units, 4 scalars and 3 grapheme clusters. The caret after the emoji is at byte 5 or UTF-16 offset 3. Convert both endpoints against the same text revision.

## Implement and review

- Search for an existing platform helper before adding a conversion. Inspect `String.sub`, `String.length`, `s.[i]`, `Char.code` and `Buffer.add_utf_8_uchar` in context. Use a checked decoder on byte input. Follow the caller's malformed-input policy and ensure every iteration advances.
- For byte budgets, stop before the first scalar that exceeds the limit. For initials and cursor movement, use the platform grapheme or caret operation. For a JavaScript-compatible hash, consume each UTF-16 unit in order, including both halves of an astral scalar.
- Prefer the existing parser. When reading escaped text, combine a high surrogate with its validated low surrogate before emitting a scalar. Check the cursor with a following ASCII character. Preserve field-leading U+FEFF and embedded NUL when the format treats them as data.
- Apply normalization and casing only where the contract requires them. Check context-sensitive mappings such as `ΟΣ` → `ος` and expansions such as `ß` → `SS`. Compare persisted keys with existing data before changing lookup behavior.

## Verify

Reproduce through the affected entry point. Compare exact bytes, units, offsets or stored values against an independent reference on each affected runtime. Include a boundary case and a normal input. For example, compare literal `中😀x` with JSON `"\u4e2d\ud83d\ude00x"`, or split and rejoin `A😀BC` with a limit. Report the runtime, input, expected and observed result, and any untested path.

## Journal

- Trace `start_utf16` and `end_utf16` through capture, detail and the host editor. Check insertion and deletion adjacent to an emoji and a combining mark.
- For snapshot checksums, inspect `logseq_overlay_db/lib/authoritative_checksum.ml`. Use `Uutf.String.fold_utf_8` on individual fields. A stream decoder can consume the first U+FEFF as a BOM. Compare the persisted checksum after activation with a JavaScript reference, including encrypted-field exclusions and invalid UTF-8 rejection.
- Use the pinned switch and CI Python environment. Run `dune build @all app/native_embed.exe.o` and `dune runtest --force` for final validation.
