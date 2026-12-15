# Changelog

One version number for the npm packages `open3dpc` and `open3dpc-cli`, the Kotlin library `org.open3dpc:open3dpc` and the Swift package. Each tag `vX.Y.Z` is a release on GitHub and stages the packages; the maintainer approves them on npmjs.com and central.sonatype.com.

## Unreleased

- The generator page makes payloads up to 256 bits, up from 99. The format and the library had no such limit; only the page did.
- The generator page takes a payload as Decimal (formerly Number), Hex or Bits; switching keeps the payload.
- The length is automatic until one is typed: 14 bits, or as many as the number needs; the field shows it, and ✕ clears a typed one.

## 0.1.4 — 2026-11-28

- The Kotlin library is on Maven Central as `org.open3dpc:open3dpc`. A tag uploads it to the Central Portal, signed, where the maintainer presses Publish, the way the npm packages are staged. `docs/android.md` points at Maven Central.
- CI: the Swift tests run on macOS only when Swift, the package or `spec/` changes.

## 0.1.3 — 2026-11-26

- The accepted shapes give the reader its module. With geometries set, the sampler tries only those shapes, each also turned a quarter. Each shape's module comes from its own frame, which glare does not move, and a shape one row too many is never forced on a code. The same in JavaScript, Swift and Kotlin. On the glare sweep of 624 frames, 523 read with the shape against 480 without, and none wrongly.
- README: a project starts by choosing the capacity and the shape, and gives the reader the same pair.

## 0.1.2 — 2026-11-26

- The module comes from two edges of one kind, so glare cannot make a code read longer: 2 × 11 no longer reads as 2 × 13, nor 3 × 7 as 3 × 9. On the glare sweep the JavaScript reader went from 19 wrong reads to none; a test keeps it so.
- Kotlin: the group and package are `org.open3dpc`. The GitHub Pages workflow is gone; the pages live on open3dpc.org.
- cli: the bin path as npm writes it.

## 0.1.1 — 2026-11-26

The first published release: `open3dpc` and `open3dpc-cli` on npm, staged by the tag and approved on npmjs.com.

- The specification v2, the test vectors and the licences.
- The generator: a static page and a dependency-free library that make codes as SVG, PNG and STL, payloads up to 99 bits.
- Three readers with tests: JavaScript (the browser scanner and `open3dpc/reader`), Swift (Open3DPCKit) and Kotlin.
- The command `open3dpc`: scan photos and folders, make STL, SVG and PNG, list the shapes that fit.
- README, the concept, the reader pipeline, and guides for the web, iOS and Android.
