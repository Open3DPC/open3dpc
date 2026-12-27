# Changelog

One version number for the npm packages `open3dpc` and `open3dpc-cli`, the Kotlin library `org.open3dpc:open3dpc` and the Swift package. Each tag `vX.Y.Z` is a release on GitHub and stages the packages; the maintainer approves them on npmjs.com and central.sonatype.com.

## 3.1.1 — 2026-12-27

The readers of 3.1.0, faster. No interface changed, and they read the same codes.

- **The Swift reader takes about half the time**, and reads exactly what 3.1.0 reads. Pixels are read in place, a check stops as soon as its outcome is certain, and a rectangle proposed twice in a frame is straightened once.
- **A valid code that a Swift session does not accept is read once**, as in Kotlin and JavaScript. It was read again from its inner contour, so naming the lengths made every other code in view cost more.
- **Swift debug builds are usable**: without optimisation a frame took about 17 times as long in 3.1.0.
- The Kotlin and JavaScript readers stop the same checks early.
- 3.1.0 is a tag and a Swift release only: its npm and Maven packages were not published, and 3.1.1 takes their place.

## 3.1.0 — 2026-12-27

What an app needs to put the library in place of a reader of its own. The interfaces only gained things: an app on 3.0.0 updates without edits.

- **Why a code is refused.** `analyze` in Swift and Kotlin returns everything that looked like a code, with its `stage`, the `rejection` that stopped it, a `detail` in words, its corners and track, and the code when it is valid but not accepted. `read` returns the accepted codes of the same work. JavaScript had `analyze` before.
- **Lengths per shape.** `payloadLengthsByGeometry` in all three readers: the shapes a session accepts, each with its own payload lengths.
- **Android frames without allocation.** `Open3DPCFrameBuffer.fill` copies the camera's planes into the same arrays every time. `fromYuv420` works as before and gives a frame to keep.
- **Naming the shapes no longer loses a code.** When no accepted shape fits its own frame, the reader tries the accepted shapes near the measured size as a session that names none does, under the same gates.
- V3 vectors and pictures for 4 × 6 and 5 × 5, with 14 and 18 bits, from the front and from behind.
- 3.0.0 is a tag and a Swift release only: its npm and Maven packages were not published, and 3.1.0 takes their place.

## 3.0.0 — 2026-12-27

Open3DPC v3. From here on the first number of a release is the version of the format it reads and makes, so this one follows 0.1.4 directly. The interfaces only gained things: an app on 0.1.4 updates without edits.

- **V3, a mirror-resistant code** ([spec/v3.md](spec/v3.md)). Its frame is two-sided: the left and right sides are twice as thick, so a reader knows whether it sees the code from the front or from behind, and reads the same payload from both. The code is one module wider; cells, checksum and everything else are as in V2, and V2 codes read as before. Readers up to 0.1.4 read V3 codes badly: update them before you print one.
- All three readers read both versions. A reading says `twoSided` and `mirrored` (Swift: `isTwoSided`, `isMirrored`); the option `requireTwoSided` accepts V3 codes only.
- The library: `encode(…, { twoSided: true })`, `isValidTwoSidedGeometry`, and `mirrorPayload`, what a reader takes from a code seen from behind.
- The generator page has a V2 / V3 switch, and says what a scanner makes of the code from behind. Flip turns the picture over and Rotate turns it by 90°, to scan it on the screen every way; V3 opens flipped. The command has `--v3`; the scan page says when a code was seen from behind.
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
