# Reading Open3DPC on iOS

`Open3DPCKit` is a Swift package with no dependencies beyond Apple frameworks (Core Image, Vision,
Core Video). iOS 15 and macOS 12 or later.

## 1. Add the package

In Xcode: File, Add Package Dependencies, `https://github.com/Open3DPC/open3dpc`, up to the next
major version from 3.1.1, product `Open3DPCKit`. Or in `Package.swift`:

```swift
dependencies: [.package(url: "https://github.com/Open3DPC/open3dpc", from: "3.1.1")],
targets: [.target(name: "App", dependencies: [.product(name: "Open3DPCKit", package: "open3dpc")])]
```

Add `NSCameraUsageDescription` to the app's `Info.plist`.

## 2. Show the scanner

Copy [examples/ios/Open3DPCScannerView.swift](../examples/ios/Open3DPCScannerView.swift) into the app
and use it:

```swift
Open3DPCScannerView(
    options: .init(payloadLengths: [14], geometries: [.init(height: 4, width: 6)])
) { code in
    print(code.bits, code.value ?? 0)   // 10011100001111 9999
}
```

## 3. Or put the reader into a camera you already have

The reader takes frames from an `AVCaptureVideoDataOutput`. It can run beside an
`AVCaptureMetadataOutput` in the same session, so adding it does not change your QR scanning.

```swift
let reader = Open3DPCReader(options: .init(payloadLengths: [14]))
var stabilizer = Open3DPCStabilizer()

func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
    guard let pixels = CMSampleBufferGetImageBuffer(buffer) else { return }
    if let code = stabilizer.observe(reader.read(pixels, regionOfInterest: region)) {
        // confirmed: seen in two frames, alone in the viewfinder
    }
}
```

What has to be right:

| Setting | Why |
|---|---|
| `videoSettings` = `420YpCbCr8BiPlanarFullRange` | The reader takes luma from plane 0. Other formats read as nothing |
| `alwaysDiscardsLateVideoFrames = true` | A read can take longer than a frame interval |
| One serial queue for the reader and the stabilizer | Both follow codes from frame to frame |
| `regionOfInterest` = the viewfinder | Less work, and no reading of a neighbouring code |
| Continuous focus and exposure, point of interest in the centre | Codes are small and held close |
| A virtual device (triple or dual wide), zoomed to its first switch-over factor | It can focus closer by switching lenses; at zoom 1 it is the ultra-wide lens |
| `LowLightTorchPolicy` | In the dark there is no contrast. Light the torch below full power |

`Options` decides what this session reads: `payloadLengths` (lengths in bits) and `geometries`
(`.init(height:width:)`, rows by columns). Both default to any; set them to the codes you print
([why](../README.md#the-contract-the-length-and-the-shape-you-print)). When each shape has its own lengths, give
them together; a 9-bit 4 × 6 is then refused:

```swift
Open3DPCReader(options: .init(payloadLengthsByGeometry: [
    .init(height: 3, width: 5): [9],
    .init(height: 4, width: 6): Set(14...18),
]))
```

A code with the two-sided frame of [v3](../spec/v3.md) reads from the front and from behind; the reading says
which in `isTwoSided` and `isMirrored`, and the value is the right one either way. `requireTwoSided: true` in
the options accepts only such codes: set it when people can see your codes from behind, since the mirror image
of an ordinary code now and then passes for another code.

`regionOfInterest` and `corners` are normalised with the origin at the **lower left**, as in Vision.
From a preview layer:

```swift
let captured = previewLayer.metadataOutputRectConverted(fromLayerRect: viewfinder)
let region = CGRect(x: captured.minX, y: 1 - captured.maxY, width: captured.width, height: captured.height)
```

The frame does not have to be turned upright: the code carries its own orientation.

### Why a code is refused

For a debug screen, call `analyze` instead of `read`: it does the same work and also returns what was refused.

```swift
let seen = reader.analyze(pixels, regionOfInterest: region)
for item in seen { print(item.stage.debugLabel, item.rejection.debugLabel, item.detail) }
let code = stabilizer.observe(seen.compactMap(\.reading))
```

`stage` is how far the candidate got ([the stages](reader-pipeline.md)) and `rejection` the gate that stopped it;
at `crc` and the other stages after sampling the stage itself is the reason. `code` is also there for a valid
code that this session does not accept, with `isAccepted` false.

## 4. Still images

`Open3DPCReader().read(cgImage)` reads a photo. It uses the same path as a frame and needs macOS or iOS.

## 5. Without a camera

`Open3DPC.encode(payload:geometry:)` and `Open3DPC.validate(_:)` are the format itself, for tests and
for your own generator.

## What to expect

A single frame may be refused even when the code is plain to see; a moving hand gives the reader the
next one. Some payloads are refused much more often: see
[Known limits of the readers](reader-pipeline.md#known-limits-of-the-readers). Distance, time to read
and success rate on real prints have not been measured.
