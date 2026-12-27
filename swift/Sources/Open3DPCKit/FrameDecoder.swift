// Copyright 2026 Roman Simonov. Licensed under the Apache License, Version 2.0.

import CoreVideo
import CoreGraphics
import CoreImage
import Foundation
import Vision


/// Structural gates. A reader uses `.strict`; the rest exist for experiments.
struct Open3DPCValidationGates: Sendable, Equatable {
    var requireConsistentFrameThickness: Bool = true
    var requireSquareModules: Bool = false
    var requireOuterFrameContinuity: Bool = true
    var requireMarkerQuietBand: Bool = true
    var requireModuleQuietBands: Bool = true
    var requireUniqueCornerStep: Bool = true
    /// The shapes a session accepts, each also turned a quarter; nil for any. Each is tried at the
    /// module its own frame gives (see `hintedGeometries` in the JavaScript reader).
    var shapes: [Open3DPC.Geometry]? = nil

    static let strict = Self()
}

/// How a frame can be built, spec/v3.md §3: the thickness of its left and right sides (`x`) and of its top
/// and bottom (`y`), in modules. A two-sided code shows its thick pair left and right, or, turned a quarter,
/// at the ends.
enum FrameKind: Sendable {
    case thin, thickSides, thickEnds

    var x: Double { self == .thickSides ? 1 : 0.5 }
    var y: Double { self == .thickEnds ? 1 : 0.5 }

    /// A two-sided frame is tried from this ratio of the two thicknesses on; perspective alone reaches it too.
    private static let thickRatio = 1.2

    static func possible(horizontal: Double, vertical: Double) -> [FrameKind] {
        [.thin] + (horizontal >= vertical * thickRatio ? [.thickSides] : []) + (vertical >= horizontal * thickRatio ? [.thickEnds] : [])
    }

    /// Whether a grid seen in this frame can be a code: thick sides say which way the rows run.
    func fits(_ geometry: Open3DPC.Geometry) -> Bool {
        switch self {
        case .thin: return geometry.isValidInSomeOrientation
        case .thickSides: return geometry.isValidTwoSided
        case .thickEnds: return Open3DPC.Geometry(height: geometry.width, width: geometry.height).isValidTwoSided
        }
    }
}

/// One way in from a corner, with the lead the orientation square must have over the runner-up.
private struct CornerPath {
    let u: Double
    let v: Double
    let lead: Double

    /// A straight diagonal leaves the corner of a thick side at M and the orientation square at 1.5M, too close
    /// to tell; one that goes twice as fast across the thick side tells them apart, 0.5M against M.
    static let straight = [CornerPath(u: 1, v: 1, lead: 1.6)]
    static let skewed = [CornerPath(u: 1, v: 0.5, lead: 1.4), CornerPath(u: 0.5, v: 1, lead: 1.4)]
    static let all = straight + skewed
}

/// Extracts a profile-independent Open3D Print Code grid from live camera frames. The decoder
/// reports the deepest stage reached for every plausible physical frame; completion policy stays
/// in the scanner so a valid generic code never becomes an application action by itself.
final class Open3DPCFrameDecoder {
    private struct Proposal {
        let topLeft: CGPoint
        let topRight: CGPoint
        let bottomRight: CGPoint
        let bottomLeft: CGPoint

        init(_ rectangle: VNRectangleObservation) {
            topLeft = rectangle.topLeft
            topRight = rectangle.topRight
            bottomRight = rectangle.bottomRight
            bottomLeft = rectangle.bottomLeft
        }

        init(_ corners: [CGPoint]) {
            topLeft = corners[0]
            topRight = corners[1]
            bottomRight = corners[2]
            bottomLeft = corners[3]
        }

        var corners: [CGPoint] { [topLeft, topRight, bottomRight, bottomLeft] }

    }

    typealias Stage = Open3DPCStage

    struct Observation {
        let stage: Stage
        /// Protocol-valid geometry and data, before an optional application-profile decision.
        let physical: Open3DPC.Validated?
        let payload: String?
        /// A unique corner marker and grid have been found, not merely a generic rectangle.
        let hasPhysicalSignature: Bool
        /// Vision-normalized corners (origin at lower-left) of the physical outer frame.
        let corners: [CGPoint]
        /// Compact measurements from the last structurally captured frame, for debug UI only.
        let detail: String
        let result: Open3DPCVisualResult
    }

    /// Two ways to find rectangles. Neither finds everything the other does: on 292 lab captures contours
    /// read 37 codes Vision missed, mostly small ones, and missed 28 that Vision read. Contours cost less
    /// than a Vision request, so a frame takes one search, and a frame that read nothing hands over to the
    /// other: a code that only one of them finds is still read twice in a row.
    enum Search {
        case contours, vision
        var other: Search { self == .contours ? .vision : .contours }
    }
    private(set) var search = Search.contours
    /// Which codes end the hand-over; a reader sets its own options here.
    var accepts: (Open3DPC.Validated) -> Bool = { _ in true }
    /// How many proposals the last frame looked into.
    private(set) var examined = 0
    private let coarseQuads = ContourQuads.coarse()
    private let secondQuads = ContourQuads.second()
    private static let clusterOverlap: CGFloat = 0.45

    private let context = CIContext(options: [.cacheIntermediates: false])
    private var nextSourceFrameID: UInt64 = 0
    private var nextTrackID: UInt64 = 0
    private var tracks: [PhysicalTrack] = []

    private struct PhysicalTrack {
        let id: UInt64
        var bounds: CGRect
        var lastSourceFrameID: UInt64
    }

    func analyze(
        pixelBuffer: CVPixelBuffer,
        regionOfInterest: CGRect? = nil,
        validationGates: Open3DPCValidationGates = .strict
    ) -> [Observation] {
        nextSourceFrameID &+= 1
        let sourceFrameID = nextSourceFrameID
        let startedAt = CFAbsoluteTimeGetCurrent()
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let region = (regionOfInterest ?? unit).intersection(unit)
        guard !region.isNull, region.width > 0, region.height > 0 else { return [] }

        let source = CIImage(cvPixelBuffer: pixelBuffer)
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) > 0,
              let planeBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return [] }
        let luma = LumaPlane(
            base: UnsafeRawPointer(planeBase),
            width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 0),
            height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 0),
            bytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0),
            chroma: CVPixelBufferGetPlaneCount(pixelBuffer) > 1 ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1).map { UnsafeRawPointer($0) } : nil,
            chromaBytesPerRow: CVPixelBufferGetPlaneCount(pixelBuffer) > 1 ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) : 0
        )
        let roiSize = CGSize(
            width: source.extent.width * (regionOfInterest?.width ?? 1),
            height: source.extent.height * (regionOfInterest?.height ?? 1)
        )
        guard let proposals = search == .vision
            ? visionProposals(in: pixelBuffer, region: region) : contourProposals(in: luma, region: region) else { return [] }
        var raw: [Observation] = []
        var registrations: [Registration] = []
        examined = 0
        for proposal in proposals {
            // A code's outer contour and its inner opening are one code: once it validated, the
            // clustering below would discard the other reading anyway, and it costs a frame. That holds for
            // a code the session does not accept too.
            if search == .contours, raw.contains(where: {
                $0.physical != nil && overlap(bounds(of: $0.corners), bounds(of: proposal.corners)) >= Self.clusterOverlap
            }) { continue }
            examined += 1
            let observation = analyze(
                proposal: proposal,
                source: source,
                luma: luma,
                sourceFrameID: sourceFrameID,
                coarseProposalCount: proposals.count,
                roiSize: roiSize,
                startedAt: startedAt,
                validationGates: validationGates,
                registrations: &registrations
            )
            if let observation { raw.append(observation) }
        }
        if !raw.contains(where: { $0.physical.map(accepts) == true }) { search = search.other }
        return cluster(raw, sourceFrameID: sourceFrameID)
    }

    private func contourProposals(in luma: LumaPlane, region: CGRect) -> [Proposal]? {
        let width = CGFloat(luma.width), height = CGFloat(luma.height)
        return coarseQuads.proposals(
            luma: luma.base.assumingMemoryBound(to: UInt8.self),
            width: luma.width, height: luma.height, bytesPerRow: luma.bytesPerRow,
            region: CGRect(x: region.minX * width, y: (1 - region.maxY) * height, width: region.width * width, height: region.height * height)
        ).map { quad in Proposal(quad.map { CGPoint(x: ($0.x + 0.5) / width, y: 1 - ($0.y + 0.5) / height) }) }
    }

    private func visionProposals(in pixelBuffer: CVPixelBuffer, region: CGRect) -> [Proposal]? {
        let request = VNDetectRectanglesRequest()
        // Geometry is inferred later. Vision only supplies coarse, profile-independent quads.
        request.minimumAspectRatio = 0.08
        request.maximumAspectRatio = 1.0
        request.minimumSize = 0.045
        // A print page contains many rectangles (browser chrome, QR codes, page edges).
        // Keep searching past those so a qualifying physical frame reaches structural validation.
        request.maximumObservations = 48
        // Vision is only a broad proposal generator. The rectified image verifies a real
        // continuous frame, attached marker and module lattice before it becomes a code frame.
        // This permits an oblique physical tray without accepting a generic rectangle.
        request.quadratureTolerance = 35
        request.regionOfInterest = region
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        guard (try? handler.perform([request])) != nil, let results = request.results else { return nil }
        return results.map { Proposal($0) }
    }

    /// Vision often returns nested versions of the same printed frame. Keep only one physical
    /// candidate per overlap cluster before any result reaches confirmation, while retaining
    /// genuinely distinct complete codes as separate candidates.
    private func cluster(_ observations: [Observation], sourceFrameID: UInt64) -> [Observation] {
        var clusters: [[Observation]] = []
        for observation in observations {
            if let index = clusters.firstIndex(where: { cluster in
                cluster.contains { overlap(observation.corners, $0.corners) >= Self.clusterOverlap || isSameCode(observation, $0) }
            }) {
                clusters[index].append(observation)
            } else {
                clusters.append([observation])
            }
        }
        return clusters.compactMap { cluster in
            guard let selected = cluster.max(by: { lhs, rhs in
                if lhs.stage.diagnosticPriority != rhs.stage.diagnosticPriority {
                    return lhs.stage.diagnosticPriority < rhs.stage.diagnosticPriority
                }
                return (lhs.result.metrics.outerFrameScore ?? 0) < (rhs.result.metrics.outerFrameScore ?? 0)
            }) else { return nil }
            return assigningTrack(to: selected, sourceFrameID: sourceFrameID, clusteredTrackCount: clusters.count)
        }
    }

    /// One code read from its frame and again from a wider rectangle around it. Their boxes overlap too
    /// little to cluster, and two readings in a frame confirm nothing.
    private func isSameCode(_ lhs: Observation, _ rhs: Observation) -> Bool {
        guard let a = lhs.physical, let b = rhs.physical, a.payload == b.payload, a.geometry == b.geometry else { return false }
        let boxA = bounds(of: lhs.corners), boxB = bounds(of: rhs.corners)
        return boxA.contains(CGPoint(x: boxB.midX, y: boxB.midY)) || boxB.contains(CGPoint(x: boxA.midX, y: boxA.midY))
    }

    private func assigningTrack(
        to observation: Observation,
        sourceFrameID: UInt64,
        clusteredTrackCount: Int
    ) -> Observation {
        let bounds = bounds(of: observation.corners)
        tracks.removeAll { sourceFrameID > $0.lastSourceFrameID + 12 }
        let trackID: UInt64
        if let index = tracks.firstIndex(where: { overlap(bounds, $0.bounds) >= 0.35 }) {
            trackID = tracks[index].id
            tracks[index].bounds = bounds
            tracks[index].lastSourceFrameID = sourceFrameID
        } else {
            nextTrackID &+= 1
            trackID = nextTrackID
            tracks.append(.init(id: trackID, bounds: bounds, lastSourceFrameID: sourceFrameID))
        }
        let old = observation.result.metrics
        let metrics = Open3DPCVisualMetrics(
            roiSize: old.roiSize,
            coarseProposalCount: old.coarseProposalCount,
            clusteredTrackCount: clusteredTrackCount,
            registrationAttempts: old.registrationAttempts,
            geometryHypotheses: old.geometryHypotheses,
            outerFrameScore: old.outerFrameScore,
            markerScore: old.markerScore,
            quietBandScore: old.quietBandScore,
            interiorBackgroundScore: old.interiorBackgroundScore,
            horizontalFrameThickness: old.horizontalFrameThickness,
            verticalFrameThickness: old.verticalFrameThickness,
            moduleAspectRatio: old.moduleAspectRatio,
            markerCornerScore: old.markerCornerScore,
            attachedMarker: old.attachedMarker,
            cellConfidences: old.cellConfidences,
            samplingGrid: old.samplingGrid,
            coarsePreflight: old.coarsePreflight,
            decodeMilliseconds: old.decodeMilliseconds,
            stageTimings: old.stageTimings
        )
        let result = Open3DPCVisualResult(
            sourceFrameID: observation.result.sourceFrameID,
            candidateTrackID: trackID,
            canonicalCorners: observation.result.canonicalCorners,
            stage: observation.result.stage,
            geometry: observation.result.geometry,
            validated: observation.result.validated,
            metrics: metrics,
            rejection: observation.result.rejection,
            detail: observation.result.detail
        )
        return Observation(
            stage: observation.stage,
            physical: observation.physical,
            payload: observation.payload,
            hasPhysicalSignature: observation.hasPhysicalSignature,
            corners: observation.corners,
            detail: observation.detail,
            result: result
        )
    }

    private func bounds(of corners: [CGPoint]) -> CGRect {
        guard let first = corners.first else { return .null }
        return corners.dropFirst().reduce(CGRect(origin: first, size: .zero)) { partial, point in
            partial.union(CGRect(origin: point, size: .zero))
        }
    }

    private func overlap(_ lhs: [CGPoint], _ rhs: [CGPoint]) -> CGFloat {
        overlap(bounds(of: lhs), bounds(of: rhs))
    }

    private func overlap(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        let union = lhs.width * lhs.height + rhs.width * rhs.height - intersection.width * intersection.height
        return union > 0 ? intersection.width * intersection.height / union : 0
    }

    private func analyze(
        proposal: Proposal,
        source: CIImage,
        luma: LumaPlane,
        sourceFrameID: UInt64,
        coarseProposalCount: Int,
        roiSize: CGSize,
        startedAt: CFAbsoluteTime,
        validationGates: Open3DPCValidationGates,
        registrations: inout [Registration]
    ) -> Observation? {
        let corners = proposal.corners
        let extent = source.extent
        func point(_ normalized: CGPoint) -> CGPoint {
            CGPoint(x: extent.minX + normalized.x * extent.width, y: extent.minY + normalized.y * extent.height)
        }
        let topLeft = point(proposal.topLeft)
        let topRight = point(proposal.topRight)
        let bottomLeft = point(proposal.bottomLeft)
        let bottomRight = point(proposal.bottomRight)

        // The first Vision quadrilateral is deliberately not rectified. It can be a skewed
        // page edge or a partial contour; its sole job is to define a wide, unwarped crop in
        // which a second detector can find the actual outer frame.
        let coarseCorners = [topLeft, topRight, bottomRight, bottomLeft]

        // Stage timings are accumulated as the candidate walks the pipeline and reported on every
        // exit, including the early ones — a proposal rejected cheaply is exactly the case that
        // proves the cheap gates are worth what they cost.
        var preflightMilliseconds = 0.0
        var preflightRecord: Open3DPCVisualMetrics.CoarsePreflight?
        var secondPassMilliseconds = 0.0
        var rectifyMilliseconds = 0.0
        var sampleMilliseconds = 0.0
        var rectifiedCandidates = 0
        func elapsed(since mark: CFAbsoluteTime) -> Double { (CFAbsoluteTimeGetCurrent() - mark) * 1_000 }
        var timings: Open3DPCVisualMetrics.StageTimings {
            .init(
                preflightMilliseconds: preflightMilliseconds,
                secondPassMilliseconds: secondPassMilliseconds,
                rectifyMilliseconds: rectifyMilliseconds,
                sampleMilliseconds: sampleMilliseconds,
                rectifiedCandidates: rectifiedCandidates
            )
        }

        // Two cheap, scale-free checks before anything expensive runs. Everything below this point
        // costs a second Vision pass and perspective renders per candidate, and it used to run for
        // every proposal Vision returned — which is where the frame budget went.
        let preflightMark = CFAbsoluteTimeGetCurrent()
        let coarsePreflight = oppositeInteriorMaterial(
            in: luma,
            topLeft: topLeft, topRight: topRight, bottomRight: bottomRight, bottomLeft: bottomLeft
        )
        guard coarsePreflight.hasOppositeMaterial else {
            preflightMilliseconds = elapsed(since: preflightMark)
            // No runs: the corner walk never ran. The span and the fraction that rejected it do.
            preflightRecord = Open3DPCVisualMetrics.CoarsePreflight(
                contrastSpan: coarsePreflight.contrastSpan,
                threshold: coarsePreflight.threshold,
                frameIsLight: coarsePreflight.frameIsLight,
                interiorOppositeFraction: coarsePreflight.oppositeMaterialScore,
                cornerRuns: []
            )
            return observation(
                stage: .frame, physical: nil, corners: corners,
                sourceFrameID: sourceFrameID, coarseProposalCount: coarseProposalCount,
                roiSize: roiSize, startedAt: startedAt, timings: timings,
                preflight: preflightRecord,
                rejection: .coarseProposalLacksOppositeMaterial,
                detail: "proposal interior is a single colour"
            )
        }
        let cornerStep = hasSingleCornerStep(
            in: luma, corners: coarseCorners,
            threshold: coarsePreflight.threshold, frameIsLight: coarsePreflight.frameIsLight
        )
        preflightRecord = Open3DPCVisualMetrics.CoarsePreflight(
            contrastSpan: coarsePreflight.contrastSpan,
            threshold: coarsePreflight.threshold,
            frameIsLight: coarsePreflight.frameIsLight,
            interiorOppositeFraction: coarsePreflight.oppositeMaterialScore,
            cornerRuns: cornerStep.runs
        )
        preflightMilliseconds = elapsed(since: preflightMark)
        guard cornerStep.passes || !validationGates.requireUniqueCornerStep else {
            return observation(
                stage: .frame, physical: nil, corners: corners,
                sourceFrameID: sourceFrameID, coarseProposalCount: coarseProposalCount,
                roiSize: roiSize, startedAt: startedAt, timings: timings,
                preflight: preflightRecord,
                rejection: .noCornerStep,
                detail: "no unique inward corner step"
            )
        }

        let secondPassMark = CFAbsoluteTimeGetCurrent()
        guard let wideCrop = wideCrop(in: source, around: coarseCorners) else { return nil }
        let secondary = search == .vision ? secondaryQuadrilaterals(in: wideCrop) : contourQuadrilaterals(in: wideCrop.extent, of: luma)
        secondPassMilliseconds = elapsed(since: secondPassMark)
        guard !secondary.isEmpty else {
            return observation(
                stage: .frame, physical: nil, corners: corners,
                sourceFrameID: sourceFrameID, coarseProposalCount: coarseProposalCount,
                roiSize: roiSize, startedAt: startedAt, timings: timings,
                preflight: preflightRecord,
                rejection: .noSecondPassRectangle,
                detail: "wide crop has no second-pass rectangle"
            )
        }

        let registered = secondary.compactMap { candidate -> (corners: [CGPoint], sampling: SamplingResult)? in
            if let known = registrations.first(where: { $0.candidate == candidate }) { return known.result }
            let result = registration(
                of: candidate, source: source, luma: luma, validationGates: validationGates,
                rectifyMilliseconds: &rectifyMilliseconds, sampleMilliseconds: &sampleMilliseconds, rectifiedCandidates: &rectifiedCandidates
            )
            registrations.append((candidate, result))
            return result
        }
        guard let selected = registered.max(by: { samplingPriority($0.sampling) < samplingPriority($1.sampling) }) else {
            return observation(
                stage: .frame, physical: nil, corners: corners,
                sourceFrameID: sourceFrameID, coarseProposalCount: coarseProposalCount,
                roiSize: roiSize,
                startedAt: startedAt, timings: timings,
                preflight: preflightRecord,
                rejection: .secondPassLacksOppositeMaterial,
                detail: "second-pass rectangle lacks opposite material"
            )
        }
        let selectedCorners = selected.corners.map {
            CGPoint(x: ($0.x - extent.minX) / extent.width, y: ($0.y - extent.minY) / extent.height)
        }
        let sampling = selected.sampling
        guard !sampling.matrices.isEmpty else {
            return observation(
                stage: sampling.reason == .ambiguousCellConfidence ? .ambiguousCell : .sampling,
                physical: nil, corners: selectedCorners,
                sourceFrameID: sourceFrameID, coarseProposalCount: coarseProposalCount,
                roiSize: roiSize,
                startedAt: startedAt, diagnostics: sampling.diagnostics,
                physicalSignature: sampling.hasPhysicalSignature, timings: timings,
                preflight: preflightRecord,
                rejection: sampling.reason, detail: sampling.rejection
            )
        }

        var deepestFailure: Stage = .geometry
        var failureDetail = sampling.matrices[0].detail
        for sampled in sampling.matrices {
            let physical: Open3DPC.Validated
            switch Open3DPC.validate(sampled.matrix, frame: sampled.kind) {
            case .success(let validated):
                physical = validated
            case .failure(.invalidOrientation):
                if Stage.orientation.diagnosticPriority > deepestFailure.diagnosticPriority {
                    deepestFailure = .orientation
                    failureDetail = sampled.detail
                }
                continue
            case .failure(.crcMismatch):
                if Stage.crc.diagnosticPriority > deepestFailure.diagnosticPriority {
                    deepestFailure = .crc
                    failureDetail = sampled.detail
                }
                continue
            case .failure(.emptyDataRegion):
                if Stage.emptyDataRegion.diagnosticPriority > deepestFailure.diagnosticPriority {
                    deepestFailure = .emptyDataRegion
                    failureDetail = sampled.detail
                }
                continue
            case .failure(.invalidGeometry):
                failureDetail = sampled.detail
                continue
            case .failure(.malformedMatrix):
                if Stage.malformed.diagnosticPriority > deepestFailure.diagnosticPriority {
                    deepestFailure = .malformed
                    failureDetail = sampled.detail
                }
                continue
            }
            return observation(
                stage: .validated, physical: physical, corners: selectedCorners,
                sourceFrameID: sourceFrameID, coarseProposalCount: coarseProposalCount,
                roiSize: roiSize,
                startedAt: startedAt, sampled: sampled, diagnostics: sampling.diagnostics,
                timings: timings,
                preflight: preflightRecord,
                detail: sampled.detail
            )
        }
        return observation(
            stage: deepestFailure, physical: nil, corners: selectedCorners,
            sourceFrameID: sourceFrameID, coarseProposalCount: coarseProposalCount,
            roiSize: roiSize,
            startedAt: startedAt, sampled: sampling.matrices.first, diagnostics: sampling.diagnostics,
            timings: timings,
            preflight: preflightRecord,
            detail: failureDetail
        )
    }

    /// What one second-pass quadrilateral gave, kept for the frame: overlapping proposals
    /// often lead to the very same one. One that is a pixel off is measured anew: small codes can read in one and
    /// not in the other.
    private typealias Registration = (candidate: [CGPoint], result: (corners: [CGPoint], sampling: SamplingResult)?)

    /// Only a second-pass quadrilateral is allowed to define a perspective transform. Therefore a bad coarse
    /// contour cannot turn an otherwise useful crop into a warped raster before the physical frame checks begin.
    private func registration(
        of candidate: [CGPoint], source: CIImage, luma: LumaPlane, validationGates: Open3DPCValidationGates,
        rectifyMilliseconds: inout Double, sampleMilliseconds: inout Double, rectifiedCandidates: inout Int
    ) -> (corners: [CGPoint], sampling: SamplingResult)? {
        let preflight = oppositeInteriorMaterial(
            in: luma,
            topLeft: candidate[0], topRight: candidate[1], bottomRight: candidate[2], bottomLeft: candidate[3]
        )
        guard preflight.hasOppositeMaterial else { return nil }
        // The interior check belongs to the code, so it runs on the contour Vision proposed.
        // The rectification does not: it is aimed deliberately wide. See `expanded`.
        let registration = Self.expanded(candidate)
        let rectifyMark = CFAbsoluteTimeGetCurrent()
        let corrected = source.applyingFilter("CIPerspectiveCorrection", parameters: [
            "inputTopLeft": CIVector(cgPoint: registration[0]),
            "inputTopRight": CIVector(cgPoint: registration[1]),
            "inputBottomLeft": CIVector(cgPoint: registration[3]),
            "inputBottomRight": CIVector(cgPoint: registration[2]),
        ])
        let raster = imageData(from: corrected)
        rectifyMilliseconds += (CFAbsoluteTimeGetCurrent() - rectifyMark) * 1_000
        guard let image = raster else { return nil }
        rectifiedCandidates += 1
        let sampleMark = CFAbsoluteTimeGetCurrent()
        let sampling = withExtendedLifetime(image) { sampledMatricesOnEitherAxis(from: image, validationGates: validationGates) }
        sampleMilliseconds += (CFAbsoluteTimeGetCurrent() - sampleMark) * 1_000
        if var sampled = sampling.matrices.first, sampled.kind == .thin,
           let (kind, whole) = cutShort(in: luma, corners: registration, canvas: CGSize(width: image.width, height: image.height), sampled: sampled) {
            sampled.kind = kind
            return (whole, SamplingResult(matrices: [sampled], rejection: "", diagnostics: sampling.diagnostics, hasPhysicalSignature: true))
        }
        return (registration, sampling)
    }

    /// The thick pair of a two-sided frame that was cut short. A quadrilateral found on the opening of a code
    /// takes in a part of the frame that is as wide on all sides: the cells are where they should be, and the
    /// frame looks thin. So look at the picture itself, outwards from the opening. At 0.7M a thin side has ended
    /// and a thick one has not; at 1.25M both have. The frame with its corners, or nil when it is thin.
    private func cutShort(
        in luma: LumaPlane, corners: [CGPoint], canvas: CGSize, sampled: SampledMatrix
    ) -> (FrameKind, [CGPoint])? {
        guard let map = SquareToQuad(corners) else { return nil }
        func point(_ x: Double, _ y: Double) -> CGPoint { map(x / Double(canvas.width), y / Double(canvas.height)) }
        let left = Double(sampled.opening.minX), right = Double(sampled.opening.maxX)
        let top = Double(sampled.opening.minY), bottom = Double(sampled.opening.maxY)
        let moduleX = Double(sampled.measuredModule.width), moduleY = Double(sampled.measuredModule.height)
        func apart(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double { let d = a - b; return (d * d).sum() }
        // The share of the points along one side where the frame is M thick, not M/2 and not more.
        func thickShare(at edge: Double, from: Double, to: Double, step: Double, upright: Bool) -> Double {
            var hits = 0, seen = 0
            for index in 1...9 {
                let along = from + (to - from) * Double(index) / 10
                func probe(_ distance: Double) -> SIMD3<Double>? {
                    luma.colour(atImagePoint: upright ? point(edge + distance * step, along) : point(along, edge + distance * step))
                }
                guard let gap = probe(-0.25), let side = probe(0.25), let beyond = probe(0.7), let outside = probe(1.25) else { continue }
                seen += 1
                if apart(beyond, side) < apart(beyond, gap), apart(outside, gap) < apart(outside, side) { hits += 1 }
            }
            return seen >= 5 ? Double(hits) / Double(seen) : 0
        }
        func pair(_ one: Double, _ other: Double) -> Double { min(one, other) >= 0.2 ? (one + other) / 2 : 0 }
        let sides = pair(thickShare(at: left, from: top, to: bottom, step: -moduleX, upright: true),
                         thickShare(at: right, from: top, to: bottom, step: moduleX, upright: true))
        let ends = pair(thickShare(at: top, from: left, to: right, step: -moduleY, upright: false),
                        thickShare(at: bottom, from: left, to: right, step: moduleY, upright: false))
        guard abs(sides - ends) >= 0.5 else { return nil }
        let kind = sides > ends ? FrameKind.thickSides : .thickEnds
        let x = kind.x * moduleX, y = kind.y * moduleY
        return (kind, [point(left - x, top - y), point(right + x, top - y), point(right + x, bottom + y), point(left - x, bottom + y)])
    }

    /// The perspective map from the unit square, top left first and clockwise, onto a quadrilateral.
    private struct SquareToQuad {
        private let a, b, c, d, e, f, g, h: Double

        init?(_ quad: [CGPoint]) {
            guard quad.count == 4 else { return nil }
            let x = quad.map { Double($0.x) }, y = quad.map { Double($0.y) }
            let dx1 = x[1] - x[2], dx2 = x[3] - x[2], sx = x[0] - x[1] + x[2] - x[3]
            let dy1 = y[1] - y[2], dy2 = y[3] - y[2], sy = y[0] - y[1] + y[2] - y[3]
            let determinant = dx1 * dy2 - dx2 * dy1
            guard abs(determinant) > 1e-9 else { return nil }
            g = (sx * dy2 - dx2 * sy) / determinant
            h = (dx1 * sy - sx * dy1) / determinant
            a = x[1] - x[0] + g * x[1]; b = x[3] - x[0] + h * x[3]; c = x[0]
            d = y[1] - y[0] + g * y[1]; e = y[3] - y[0] + h * y[3]; f = y[0]
        }

        func callAsFunction(_ u: Double, _ v: Double) -> CGPoint {
            let w = g * u + h * v + 1
            return CGPoint(x: (a * u + b * v + c) / w, y: (d * u + e * v + f) / w)
        }
    }

    /// The measurements that establish a physical code before any payload bit is sampled.
    private struct StructuralDiagnostics {
        let interiorBackgroundScore: Double
        let horizontalFrameThickness: Double?
        let verticalFrameThickness: Double?
        let moduleAspectRatio: Double?
        let markerCornerScore: Double?
        let attachedMarker: Open3DPCVisualMetrics.AttachedMarker?
    }

    /// Read-only view of the camera buffer's luminance plane.
    ///
    /// Every pre-rectification check samples through this instead of rendering a crop through Core
    /// Image. Those renders were ~130 CGImage round-trips per frame and accounted for essentially
    /// all of the measured 328–753 ms decode latency.
    private struct LumaPlane {
        let base: UnsafeRawPointer
        let width: Int
        let height: Int
        let bytesPerRow: Int
        /// The interleaved chroma plane, half the size each way.
        let chroma: UnsafeRawPointer?
        let chromaBytesPerRow: Int

        /// Brightness and colour of one pixel, or nil outside the picture. `point` as in `brightness`.
        func colour(atImagePoint point: CGPoint) -> SIMD3<Double>? {
            let x = Int(point.x.rounded(.down)), y = Int((CGFloat(height) - point.y).rounded(.down))
            guard x >= 0, y >= 0, x < width, y < height else { return nil }
            let light = Double(base.load(fromByteOffset: y * bytesPerRow + x, as: UInt8.self))
            guard let chroma, x / 2 < width / 2, y / 2 < height / 2 else { return SIMD3(light, 0, 0) }
            let pair = y / 2 * chromaBytesPerRow + x / 2 * 2
            return SIMD3(light, Double(chroma.load(fromByteOffset: pair, as: UInt8.self)) * 1.5, Double(chroma.load(fromByteOffset: pair + 1, as: UInt8.self)) * 1.5)
        }

        /// `point` is in Core Image space for the full frame: origin bottom-left.
        func brightness(atImagePoint point: CGPoint) -> Double {
            let column = Int(point.x.rounded()), row = Int((CGFloat(height) - point.y).rounded())
            let x = column < 0 ? 0 : column > width - 1 ? width - 1 : column
            let y = row < 0 ? 0 : row > height - 1 ? height - 1 : row
            return Double(base.load(fromByteOffset: y * bytesPerRow + x, as: UInt8.self))
        }
    }

    private struct OppositeMaterialPreflight {
        let oppositeMaterialScore: Double
        let hasOppositeMaterial: Bool
        var threshold: Double = 0
        var frameIsLight: Bool = false
        /// `maximum - minimum` over the sampled interior. Populated on **both** returns, including
        /// the early one that fails on it: a crop rejected for being flat used to report only that
        /// it was flat, never how flat, so the 28 in that test was as unarguable as the 1.6 below.
        var contrastSpan: Double = 0
    }

    /// Vision supplies only a rectangle proposal. This method verifies the physical construction:
    /// a half-module continuous outer frame, one frame-attached 1.5M corner block, then a grid
    /// whose scale is derived from those measurements. CRC never influences registration.
    private struct SampledMatrix {
        let matrix: Open3DPC.Matrix
        let rows: Int
        let columns: Int
        let module: Double
        let edgeMaterialFraction: Double
        let horizontalModule: Double
        let verticalModule: Double
        let markerScore: Double
        let quietBandScore: Double
        /// The least confidently classified cell in this hypothesis. A hypothesis that has invented
        /// columns has to classify background as payload, so this is where it gives itself away —
        /// the structural terms cannot, since surplus background is structurally perfect.
        let lowestCellConfidence: Double
        /// How far this lattice's module is from the measured one, on the worse axis, both taken across
        /// the opening inside the frame.
        let scaleError: Double
        /// Whether the measured module is the distance between two edges of one kind, which glare cannot move.
        let edgeMeasured: Bool
        let diagnostics: StructuralDiagnostics
        let cellConfidences: [Open3DPCVisualMetrics.CellConfidence]
        let structuralScore: Double
        let samplingGrid: Open3DPCVisualMetrics.SamplingGrid?
        /// The frame around the cells. A thin one can turn out to be cut short: see `cutShort`.
        var kind: FrameKind
        /// The opening inside the frame, in pixels of the rectified canvas.
        let opening: CGRect
        /// The measured module, across and down.
        let measuredModule: CGSize

        var detail: String {
            "grid \(rows)×\(columns) · Mx/My \(String(format: "%.1f", horizontalModule))/\(String(format: "%.1f", verticalModule)) px · frame \(Int((edgeMaterialFraction * 100).rounded()))%"
        }
    }

    private struct SamplingResult {
        let matrices: [SampledMatrix]
        let rejection: String
        let reason: Open3DPCRejection
        let diagnostics: StructuralDiagnostics?
        let hasPhysicalSignature: Bool

        init(
            matrices: [SampledMatrix],
            rejection: String,
            reason: Open3DPCRejection = .none,
            diagnostics: StructuralDiagnostics? = nil,
            hasPhysicalSignature: Bool = false
        ) {
            self.matrices = matrices
            self.rejection = rejection
            self.reason = reason
            self.diagnostics = diagnostics
            self.hasPhysicalSignature = hasPhysicalSignature
        }
    }

    /// The corrected canvas and the exact outer-frame crop within it.  All physical checks and
    /// module samples for a `SampledMatrix` are made in this coordinate system, never back on
    /// the camera raster.
    private struct SamplingSpace {
        let canvasSize: CGSize
        let outerFrame: CGRect
    }

    private struct RefinedOuterFrame {
        let raster: Raster
        let frame: CGRect
    }

    private func observation(
        stage: Stage,
        physical: Open3DPC.Validated?,
        corners: [CGPoint],
        sourceFrameID: UInt64,
        coarseProposalCount: Int,
        roiSize: CGSize,
        startedAt: CFAbsoluteTime,
        sampled: SampledMatrix? = nil,
        diagnostics: StructuralDiagnostics? = nil,
        physicalSignature: Bool? = nil,
        timings: Open3DPCVisualMetrics.StageTimings = .zero,
        preflight: Open3DPCVisualMetrics.CoarsePreflight? = nil,
        rejection: Open3DPCRejection = .none,
        detail: String
    ) -> Observation {
        let elapsed = (CFAbsoluteTimeGetCurrent() - startedAt) * 1_000
        let geometry = sampled.map { Open3DPC.Geometry(height: $0.rows, width: $0.columns) }
        let structural = diagnostics ?? sampled?.diagnostics
        let metrics = Open3DPCVisualMetrics(
            roiSize: roiSize,
            coarseProposalCount: coarseProposalCount,
            clusteredTrackCount: coarseProposalCount,
            registrationAttempts: 1,
            geometryHypotheses: geometry.map {
                [.init(
                    geometry: $0,
                    horizontalModule: sampled?.horizontalModule ?? 0,
                    verticalModule: sampled?.verticalModule ?? 0,
                    structuralScore: sampled?.structuralScore ?? 0
                )]
            } ?? [],
            outerFrameScore: sampled?.edgeMaterialFraction,
            markerScore: sampled?.markerScore,
            quietBandScore: sampled?.quietBandScore,
            interiorBackgroundScore: structural?.interiorBackgroundScore,
            horizontalFrameThickness: structural?.horizontalFrameThickness,
            verticalFrameThickness: structural?.verticalFrameThickness,
            moduleAspectRatio: structural?.moduleAspectRatio,
            markerCornerScore: structural?.markerCornerScore,
            attachedMarker: structural?.attachedMarker,
            cellConfidences: sampled?.cellConfidences ?? [],
            samplingGrid: sampled?.samplingGrid,
            coarsePreflight: preflight,
            decodeMilliseconds: elapsed,
            stageTimings: timings
        )
        let result = Open3DPCVisualResult(
            sourceFrameID: sourceFrameID,
            candidateTrackID: sourceFrameID,
            canonicalCorners: corners,
            stage: stage,
            geometry: physical?.geometry ?? geometry,
            validated: physical,
            metrics: metrics,
            rejection: rejection,
            detail: detail
        )
        return Observation(
            stage: stage,
            physical: physical,
            payload: physical?.payloadBitString,
            hasPhysicalSignature: physicalSignature ?? (sampled != nil),
            corners: corners,
            detail: detail,
            result: result
        )
    }

    /// Returns an axis-aligned crop around the coarse proposal. This intentionally preserves the
    /// source perspective: a coarse quadrilateral is not reliable enough to be a homography.
    private func wideCrop(in source: CIImage, around corners: [CGPoint]) -> CIImage? {
        guard corners.count == 4 else { return nil }
        let bounds = corners.dropFirst().reduce(CGRect(origin: corners[0], size: .zero)) {
            $0.union(CGRect(origin: $1, size: .zero))
        }
        let crop = bounds
            .insetBy(dx: -bounds.width * 0.26, dy: -bounds.height * 0.26)
            .intersection(source.extent)
            .integral
        guard crop.width >= 16, crop.height >= 16 else { return nil }
        return source.cropped(to: crop)
    }

    private func contourQuadrilaterals(in crop: CGRect, of luma: LumaPlane) -> [[CGPoint]] {
        let height = CGFloat(luma.height)
        return secondQuads.proposals(
            luma: luma.base.assumingMemoryBound(to: UInt8.self),
            width: luma.width, height: luma.height, bytesPerRow: luma.bytesPerRow,
            region: CGRect(x: crop.minX, y: height - crop.maxY, width: crop.width, height: crop.height)
        ).map { $0.map { CGPoint(x: $0.x + 0.5, y: height - $0.y - 0.5) } }
    }

    /// Finds the physical-frame candidates in the wide but still unwarped source crop. The
    /// points are expressed in the original CI image coordinate system and are the only points
    /// permitted to drive the subsequent perspective correction.
    private func secondaryQuadrilaterals(in wideCrop: CIImage) -> [[CGPoint]] {
        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.08
        request.maximumAspectRatio = 1
        request.minimumSize = 0.06
        request.maximumObservations = 5
        request.quadratureTolerance = 18
        let handler = VNImageRequestHandler(ciImage: wideCrop, options: [:])
        guard (try? handler.perform([request])) != nil,
              let rectangles = request.results else { return [] }
        let extent = wideCrop.extent
        func point(_ normalized: CGPoint) -> CGPoint {
            CGPoint(x: extent.minX + normalized.x * extent.width, y: extent.minY + normalized.y * extent.height)
        }
        return rectangles.map {
            [point($0.topLeft), point($0.topRight), point($0.bottomRight), point($0.bottomLeft)]
        }
    }

    /// When the cells cannot settle a tie, the measured module may: the lattice whose module is within
    /// `scaleAgreement` of it, if the next best is at least `scaleSeparation` further off. The module
    /// is measured on the orientation corner, from the frame's inner edge to the feature's far edge, so
    /// it owes nothing to the lattice. A dark row or column from edge to edge has no cell borders to
    /// count and needs this; without that measurement the tie stays a tie.
    static let scaleAgreement = 0.08
    /// With no module to measure against, a ratio of the two thicknesses above this is not a frame of one thickness.
    static let thinRatioLimit = 1.6
    /// The thicknesses differ by half a module or not at all, and glare takes the same off both: halfway between.
    static let thickTolerance = 0.25
    static let scaleSeparation = 0.04
    /// Where the rays cross the orientation feature, as fractions of M from the frame's inner edge.
    static let featureRayFractions = [0.3, 0.5, 0.7]
    /// How far the module a shape's frame gives across may differ from the one it gives down: perspective.
    static let hintedAspectLimit = 0.35
    /// Where the probes of a cell sit, in its half-width.
    @inline(__always) private static func probeOffset(_ index: Int) -> Double {
        switch index { case 0: -0.55; case 1: -0.28; case 2: 0; case 3: 0.28; default: 0.55 }
    }
    /// The probes of 25 that make a corner a marker, 0.88.
    private static let markerHits = 22
    /// How far it may differ from a module measured between two edges of one kind, which glare does not move.
    static let hintedEdgeLimit = 0.12
    /// Glare only thins material, so a module measured from a run of it is short, never long: the range allowed.
    static let hintedRunRange = 0.9...1.6

    /// How far the leading hypothesis must beat the runner-up on its least confident cell to settle a
    /// structural tie. See docs/reader-pipeline.md, stage 10.
    static let cellConfidenceTieBreak = 0.10

    /// How far outside the detected contour the rectification is aimed, as a fraction of the
    /// quadrilateral's shortest side. A crop slightly too tight has already cut the outer frame and
    /// nothing later can restore it; one a whole module too loose costs nothing, because
    /// `refinedOuterFrame` finds the real ring inside the margin. See docs/reader-pipeline.md, stage 5.
    static let registrationMargin: CGFloat = 0.08

    /// Offsets every edge of `quad` outward by `registrationMargin`, preserving its shape.
    ///
    /// Each edge is moved along its own outward normal and the new corners are the intersections
    /// of adjacent offset edges, so the result is the original quadrilateral with a uniform border
    /// — not a scaled copy, which would add margin unevenly on a foreshortened code.
    static func expanded(_ quad: [CGPoint], fraction: CGFloat = registrationMargin) -> [CGPoint] {
        guard quad.count == 4 else { return quad }
        func length(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
            ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
        }
        let sides = (0..<4).map { length(quad[$0], quad[($0 + 1) % 4]) }
        guard let shortest = sides.min(), shortest > 1 else { return quad }
        let margin = shortest * fraction
        let centre = CGPoint(
            x: quad.reduce(0) { $0 + $1.x } / 4,
            y: quad.reduce(0) { $0 + $1.y } / 4
        )

        // Edge `i` runs from `quad[i]` to `quad[i + 1]`, offset along whichever normal points away
        // from the centroid. Deriving the sign from the centroid rather than from a winding order
        // keeps this correct in both Core Image's bottom-up space and a top-down raster.
        let offsets: [(origin: CGPoint, direction: CGPoint)] = (0..<4).map { index in
            let start = quad[index]
            let end = quad[(index + 1) % 4]
            let direction = CGPoint(x: end.x - start.x, y: end.y - start.y)
            let scale = sides[index] > 0 ? sides[index] : 1
            var normal = CGPoint(x: -direction.y / scale, y: direction.x / scale)
            let midpoint = CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2)
            if (midpoint.x - centre.x) * normal.x + (midpoint.y - centre.y) * normal.y < 0 {
                normal = CGPoint(x: -normal.x, y: -normal.y)
            }
            return (CGPoint(x: start.x + normal.x * margin, y: start.y + normal.y * margin), direction)
        }

        return (0..<4).map { index in
            let incoming = offsets[(index + 3) % 4]
            let outgoing = offsets[index]
            let denominator = incoming.direction.x * outgoing.direction.y - incoming.direction.y * outgoing.direction.x
            // Adjacent edges of a real code are never parallel, but a degenerate proposal can make
            // them so; falling back to the un-offset corner is better than an intersection at
            // infinity dragging the crop off the frame.
            guard abs(denominator) > 1e-6 else { return quad[index] }
            let deltaX = outgoing.origin.x - incoming.origin.x
            let deltaY = outgoing.origin.y - incoming.origin.y
            let travel = (deltaX * outgoing.direction.y - deltaY * outgoing.direction.x) / denominator
            return CGPoint(
                x: incoming.origin.x + incoming.direction.x * travel,
                y: incoming.origin.y + incoming.direction.y * travel
            )
        }
    }

    private func sampledMatricesOnEitherAxis(
        from image: Raster,
        validationGates: Open3DPCValidationGates
    ) -> SamplingResult {
        let first = sampledMatrices(from: image, validationGates: validationGates)
        guard first.matrices.isEmpty, image.axis != .chromatic else { return first }
        let chromatic = sampledMatrices(from: image.on(.chromatic), validationGates: validationGates)
        // Keeping the deeper attempt matters even when neither decoded: the recorded rejection
        // should describe the better-founded measurement, not whichever ran last.
        return samplingPriority(chromatic) > samplingPriority(first) ? chromatic : first
    }

    private func samplingPriority(_ result: SamplingResult) -> Double {
        let physical = result.hasPhysicalSignature ? 10_000.0 : 0
        let decoded = result.matrices.isEmpty ? 0.0 : 1_000.0
        let measurements = result.diagnostics?.horizontalFrameThickness != nil ? 100.0 : 0.0
        return physical + decoded + measurements + (result.diagnostics?.markerCornerScore ?? 0)
    }

    /// Enumerates bounded protocol-valid lattices from the outer-frame raster. This has no
    /// application profile or target-size input: structural evidence chooses the geometry before
    /// the CRC core sees a matrix.
    /// Vision's quadrilateral is only a neighbourhood.  First locate a four-sided material ring
    /// *inside* that neighbourhood, then run the physical checks against the refined bounds.  A
    /// raw Vision rectangle is retained only as a fallback diagnostic; it is never treated as an
    /// outer-frame measurement by itself.
    private func sampledMatrices(
        from image: Raster,
        validationGates: Open3DPCValidationGates = .strict
    ) -> SamplingResult {
        let rawSpace = SamplingSpace(
            canvasSize: CGSize(width: CGFloat(image.width), height: CGFloat(image.height)),
            outerFrame: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
        )
        let raw = sampledMatricesCore(from: image, samplingSpace: rawSpace, validationGates: validationGates)
        var best: SamplingResult?
        for refined in refinedOuterFrames(in: image) {
            let registered = sampledMatricesCore(
                from: refined.raster,
                samplingSpace: SamplingSpace(canvasSize: rawSpace.canvasSize, outerFrame: refined.frame),
                validationGates: validationGates
            )
            guard registered.diagnostics?.horizontalFrameThickness != nil else { continue }
            if !registered.matrices.isEmpty { best = registered; break }
            if best.map({ registered.hasPhysicalSignature && !$0.hasPhysicalSignature }) ?? true { best = registered }
        }
        guard let best, best.hasPhysicalSignature || !raw.hasPhysicalSignature else { return raw }
        return best
    }

    /// Finds the material ring independently of the proposal boundary.  It is intentionally
    /// whole-edge based: isolated modules, glyph strokes, and a filled rectangle cannot score a
    /// four-sided ring with an opposite-colour interior.
    private func refinedOuterFrames(in image: Raster) -> [RefinedOuterFrame] {
        let width = Double(image.width)
        let height = Double(image.height)
        let shortestSide = min(width, height)
        guard shortestSide >= 24 else {
            return []
        }
        let probeSpan = max(1, shortestSide / 220)
        let samples = 15
        /// No use is made of a line under 0.60, 9 of the 15: with 7 misses it is not looked at further.
        let mostMisses = 6
        let field = ThresholdField(image: image, span: probeSpan)
        guard field.contrast >= 28 else {
            return []
        }

        struct AxisLine {
            let position: Double
            let score: Double
        }
        struct Ring {
            let left: AxisLine
            let right: AxisLine
            let top: AxisLine
            let bottom: AxisLine
            let materialIsLight: Bool
            let oppositeInteriorScore: Double

            var score: Double {
                (left.score + right.score + top.score + bottom.score) / 4 + oppositeInteriorScore * 0.30
            }
        }

        /// Fraction of samples that are material along one line.
        ///
        /// `crossFrom`/`crossTo` bound the span the line is scored over. A frame line only runs
        /// between the other two sides of its own ring, so scoring it across the whole raster
        /// charges it for everything outside — which is what kept an inner ring from ever
        /// outscoring the crop boundary.
        func lineScore(
            at position: Double, vertical: Bool, materialIsLight: Bool,
            crossFrom: Double = 0, crossTo: Double = 1
        ) -> Double {
            let span = max(0.05, crossTo - crossFrom)
            var hits = 0, index = 1
            while index <= samples {
                let fraction = crossFrom + span * Double(index) / Double(samples + 1)
                let x = vertical ? position : width * fraction
                let y = vertical ? height * fraction : position
                let brightness = image.brightness(x: x, y: y, span: probeSpan)
                let threshold = field(x, y)
                if materialIsLight ? brightness > threshold : brightness < threshold {
                    hits += 1
                } else if index - hits > mostMisses {
                    return 0
                }
                index += 1
            }
            return Double(hits) / Double(samples)
        }
        /// Every plausible frame line in a search band, ordered outermost first.
        ///
        /// The old search kept only the strongest line, and a uniform crop boundary scores a
        /// perfect 1.00 for whichever polarity it happens to match. When Vision proposes the card
        /// a code is printed on rather than the code, that boundary wins every time and the real
        /// frame a few dozen pixels inside is never considered. Enumerating lets the ring search
        /// step inward.
        ///
        /// Each returned line is the centre of a contiguous run of qualifying positions — the band
        /// centre, which is what the outer-frame rectangle below assumes. The outermost rows and
        /// columns take part: excluding them truncated the plateau on the far edges and pulled the
        /// computed centre inward by about a pixel, a fifth of the band when the module is small.
        func candidateLines(
            from lower: Double, to upper: Double, vertical: Bool, materialIsLight: Bool,
            crossFrom: Double = 0, crossTo: Double = 1, outermostFirst: Bool
        ) -> [AxisLine] {
            let limit = vertical ? width : height
            let start = max(0, Int((limit * lower).rounded(.up)))
            let end = min(Int(limit) - 1, Int((limit * upper).rounded(.down)))
            guard start <= end else { return [] }
            let scored = (start...end).map { position in
                AxisLine(
                    position: Double(position),
                    score: lineScore(
                        at: Double(position), vertical: vertical, materialIsLight: materialIsLight,
                        crossFrom: crossFrom, crossTo: crossTo
                    )
                )
            }
            var bands: [AxisLine] = []
            var run: [AxisLine] = []
            func close() {
                guard let first = run.first, let last = run.last else { return }
                bands.append(AxisLine(
                    position: (first.position + last.position) / 2,
                    score: run.map(\.score).max() ?? 0
                ))
                run = []
            }
            for line in scored {
                if line.score >= 0.60 { run.append(line) } else { close() }
            }
            close()
            let ordered = outermostFirst ? bands : bands.reversed().map { $0 }
            return Array(ordered.prefix(3))
        }
        func median(_ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }
        func materialRun(
            at line: AxisLine, vertical: Bool, materialIsLight: Bool,
            crossFrom: Double = 0, crossTo: Double = 1
        ) -> Double? {
            let limit = vertical ? width : height
            let crossLimit = vertical ? height : width
            // Four per half, so a half still holds up after losing a probe to a speck or a torn
            // edge, and every fraction stays clear of the corners the way the old five did.
            let nearFractions = [0.20, 0.28, 0.36, 0.44]
            let farFractions = [0.56, 0.64, 0.72, 0.80]
            let crossSpan = max(0.05, crossTo - crossFrom)
            func runs(over fractions: [Double]) -> [Double] {
                fractions.compactMap { fraction -> Double? in
                    let cross = crossLimit * (crossFrom + crossSpan * fraction)
                    // Point samples: this measures the band's width, and a neighbourhood average
                    // stops the run about a pixel early on each side. That is a fifth of the band
                    // once the module drops near the decodable floor.
                    let isMaterial: (Double) -> Bool = { position in
                        let x = vertical ? position : cross
                        let y = vertical ? cross : position
                        let brightness = image.brightness(x: x, y: y, span: 0, minimumHalf: 0)
                        let threshold = field(x, y)
                        return materialIsLight ? brightness > threshold : brightness < threshold
                    }
                    guard isMaterial(line.position) else { return nil }
                    var low = line.position
                    while low > 0, isMaterial(low - 1) { low -= 1 }
                    var high = line.position
                    while high < limit - 1, isMaterial(high + 1) { high += 1 }
                    return high - low + 1
                }
            }
            switch (median(runs(over: nearFractions)), median(runs(over: farFractions))) {
            case let (near?, far?): return min(near, far)
            case let (near, far): return near ?? far
            }
        }
        func oppositeInteriorScore(for ring: Ring) -> Double {
            let x0 = ring.left.position
            let x1 = ring.right.position
            let y0 = ring.top.position
            let y1 = ring.bottom.position
            guard x1 - x0 >= 12, y1 - y0 >= 12 else { return 0 }
            let count = (2...8).flatMap { row in
                (2...8).map { column -> Bool in
                    let x = x0 + (x1 - x0) * Double(column) / 10
                    let y = y0 + (y1 - y0) * Double(row) / 10
                    let brightness = image.brightness(x: x, y: y, span: probeSpan)
                    let threshold = field(x, y)
                    return ring.materialIsLight ? brightness < threshold : brightness > threshold
                }
            }.filter(\.self).count
            return Double(count) / 49
        }

        /// Exactly one corner of a real code carries the orientation marker, whose material runs
        /// inward about three times as far as a plain corner's frame line. It is the same ratio
        /// `hasSingleCornerStep` uses on the coarse quadrilateral, applied here to tell a code's
        /// frame from the card it is printed on — a card has four identical corners.
        func hasCornerStep(_ ring: Ring, along paths: [CornerPath]) -> Bool {
            let x0 = ring.left.position, x1 = ring.right.position
            let y0 = ring.top.position, y1 = ring.bottom.position
            // Normalized to the shorter side for the reason spelled out on `hasSingleCornerStep`:
            // a parametric diagonal walks past the marker on an elongated ring, which is how the
            // *correct* ring came to be the one this gate threw away.
            let ringWidth = x1 - x0, ringHeight = y1 - y0
            let shortestSide = min(ringWidth, ringHeight)
            guard shortestSide > 0 else { return false }
            let uScale = shortestSide / ringWidth
            let vScale = shortestSide / ringHeight
            let steps = 24
            let limit = 0.45
            return paths.contains { path in
                let runs = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)].map { origin -> Double in
                    var lastMaterial = 0.0
                    var backgroundRun = 0
                    for index in 1...steps {
                        let distance = limit * Double(index) / Double(steps)
                        let u = origin.0 == 0 ? distance * uScale * path.u : 1 - distance * uScale * path.u
                        let v = origin.1 == 0 ? distance * vScale * path.v : 1 - distance * vScale * path.v
                        let x = x0 + (x1 - x0) * u
                        let y = y0 + (y1 - y0) * v
                        let brightness = image.brightness(x: x, y: y, span: probeSpan)
                        let threshold = field(x, y)
                        if ring.materialIsLight ? brightness > threshold : brightness < threshold {
                            lastMaterial = distance
                            backgroundRun = 0
                        } else {
                            backgroundRun += 1
                            if backgroundRun >= 2 { break }
                        }
                    }
                    return lastMaterial
                }.sorted()
                return runs[3] >= 0.03 && runs[3] >= runs[2] * path.lead
            }
        }

        // Rings are enumerated innermost-first and the first structurally sound one wins. The
        // outermost is usually the crop boundary; when that boundary is the code the inner
        // candidates simply fail and it is reached anyway.
        var candidateRings: [(ring: Ring, straight: Bool)] = []
        for materialIsLight in [false, true] {
            let lefts = candidateLines(from: 0, to: 0.35, vertical: true, materialIsLight: materialIsLight, outermostFirst: true)
            let rights = candidateLines(from: 0.65, to: 1, vertical: true, materialIsLight: materialIsLight, outermostFirst: false)
            let tops = candidateLines(from: 0, to: 0.35, vertical: false, materialIsLight: materialIsLight, outermostFirst: true)
            let bottoms = candidateLines(from: 0.65, to: 1, vertical: false, materialIsLight: materialIsLight, outermostFirst: false)
            for left in lefts {
                for right in rights where right.position - left.position >= 16 {
                    for top in tops {
                        for bottom in bottoms where bottom.position - top.position >= 16 {
                            // Re-score each side across its own ring rather than the whole raster.
                            let crossX = (left.position / width, right.position / width)
                            let crossY = (top.position / height, bottom.position / height)
                            let scored = Ring(
                                left: AxisLine(position: left.position, score: lineScore(
                                    at: left.position, vertical: true, materialIsLight: materialIsLight,
                                    crossFrom: crossY.0, crossTo: crossY.1
                                )),
                                right: AxisLine(position: right.position, score: lineScore(
                                    at: right.position, vertical: true, materialIsLight: materialIsLight,
                                    crossFrom: crossY.0, crossTo: crossY.1
                                )),
                                top: AxisLine(position: top.position, score: lineScore(
                                    at: top.position, vertical: false, materialIsLight: materialIsLight,
                                    crossFrom: crossX.0, crossTo: crossX.1
                                )),
                                bottom: AxisLine(position: bottom.position, score: lineScore(
                                    at: bottom.position, vertical: false, materialIsLight: materialIsLight,
                                    crossFrom: crossX.0, crossTo: crossX.1
                                )),
                                materialIsLight: materialIsLight,
                                oppositeInteriorScore: 0
                            )
                            // Cheapest test first: the four line scores are already in hand, while
                            // the interior costs 49 averaged probes and the corner step ~96 more.
                            let minimumLine = [scored.left.score, scored.right.score, scored.top.score, scored.bottom.score]
                                .min() ?? 0
                            guard minimumLine >= 0.67 else { continue }
                            let interior = oppositeInteriorScore(for: scored)
                            let ring = Ring(
                                left: scored.left, right: scored.right, top: scored.top, bottom: scored.bottom,
                                materialIsLight: materialIsLight, oppositeInteriorScore: interior
                            )
                            guard ring.score >= 0.80, interior >= 0.12 else { continue }
                            let straight = hasCornerStep(ring, along: CornerPath.straight)
                            guard straight || hasCornerStep(ring, along: CornerPath.skewed) else { continue }
                            candidateRings.append((ring, straight))
                        }
                    }
                }
            }
        }
        // Innermost first: on a card crop the code's frame is inside the boundary, and a ring that
        // encloses another sound ring cannot be the outer frame of the code the inner one is.
        let rings = candidateRings.sorted {
            func area(_ ring: Ring) -> Double { (ring.right.position - ring.left.position) * (ring.bottom.position - ring.top.position) }
            return area($0.ring) < area($1.ring)
        }
        // The rules of a frame of one thickness first: the wider ones let a dark row of cells pass for a side, now
        // and then, so they get a turn of their own, for a two-sided frame.
        var found: [RefinedOuterFrame] = []
        for thick in [false, true] {
            for (ring, straight) in rings where thick || straight {
                guard let refined = refinedFrame(for: ring, thick: thick) else { continue }
                if !found.contains(where: { $0.frame == refined.frame }) { found.append(refined) }
                break
            }
        }
        return found

        /// The structural half of the search: everything that needs the ring's measured frame
        /// thickness. Separated so the enumeration above can try the next candidate instead of
        /// giving up on the first ring whose thickness does not hold together.
        func refinedFrame(for ring: Ring, thick: Bool) -> RefinedOuterFrame? {
        let crossX = (ring.left.position / width, ring.right.position / width)
        let crossY = (ring.top.position / height, ring.bottom.position / height)
        guard let leftThickness = materialRun(
                  at: ring.left, vertical: true, materialIsLight: ring.materialIsLight,
                  crossFrom: crossY.0, crossTo: crossY.1
              ),
              let rightThickness = materialRun(
                  at: ring.right, vertical: true, materialIsLight: ring.materialIsLight,
                  crossFrom: crossY.0, crossTo: crossY.1
              ),
              let topThickness = materialRun(
                  at: ring.top, vertical: false, materialIsLight: ring.materialIsLight,
                  crossFrom: crossX.0, crossTo: crossX.1
              ),
              let bottomThickness = materialRun(
                  at: ring.bottom, vertical: false, materialIsLight: ring.materialIsLight,
                  crossFrom: crossX.0, crossTo: crossX.1
              )
        else {
            return nil
        }

        let outerWidth = ring.right.position - ring.left.position + (leftThickness + rightThickness) / 2
        let outerHeight = ring.bottom.position - ring.top.position + (topThickness + bottomThickness) / 2
        // Worth knowing when this gate next looks suspicious: the frame is `M/2` and the narrowest
        // raster the format allows is `3 M` across — a matrix one cell wide — so a legal frame
        // reaches 16.7% of the short side and this bound sits only 1.3 points above it. Raising it
        // to 0.23 was tried and reverted: it admitted a ring the 0.18 bound had been rejecting, and
        // that ring decoded a *wrong* payload under `corners 0.25 M + sigma 0.20 M`. Whatever buys
        // headroom here has to come from measuring the band better, not from widening the bound.
        let maximumThinFrame = min(outerWidth, outerHeight) * 0.18
        let maximumThicknessDisparity = 0.55
        // The thick pair of a two-sided frame is held to the limit at half its thickness.
        let thickSides = thick && min(leftThickness, rightThickness) > max(topThickness, bottomThickness) * 1.5
        let thickEnds = thick && min(topThickness, bottomThickness) > max(leftThickness, rightThickness) * 1.5
        guard max(leftThickness, rightThickness) / (thickSides ? 2 : 1) <= maximumThinFrame,
              max(topThickness, bottomThickness) / (thickEnds ? 2 : 1) <= maximumThinFrame,
              abs(leftThickness - rightThickness) / max(leftThickness, rightThickness) <= maximumThicknessDisparity,
              abs(topThickness - bottomThickness) / max(topThickness, bottomThickness) <= maximumThicknessDisparity
        else {
            return nil
        }
        // A row of data cells can score as a side of the ring: it is straight, and it is material over
        // most of the span. Only a frame side reaches its neighbours. Between a data row and the frame
        // the format keeps an M/2 gap, so look there, at both ends of every side.
        let sideEnds: [(x: Double, y: Double)] = [
            (ring.left.position + leftThickness, ring.top.position), (ring.right.position - rightThickness, ring.top.position),
            (ring.left.position + leftThickness, ring.bottom.position), (ring.right.position - rightThickness, ring.bottom.position),
            (ring.left.position, ring.top.position + topThickness), (ring.left.position, ring.bottom.position - bottomThickness),
            (ring.right.position, ring.top.position + topThickness), (ring.right.position, ring.bottom.position - bottomThickness),
        ]
        let joinedEnds = sideEnds.filter {
            let brightness = image.brightness(x: $0.x, y: $0.y, span: probeSpan)
            return ring.materialIsLight ? brightness > field($0.x, $0.y) : brightness < field($0.x, $0.y)
        }.count
        guard joinedEnds >= 7 else { return nil }
        // A real ring changes to its opposite material immediately inside every straight edge.
        // Sampling at 40% of the measured line thickness past the inner contour stays inside the
        // required M/2 quiet band while avoiding the orientation corner and ordinary modules. A thick
        // side is M, so 20% of it past the contour is as deep.
        let across = thickSides ? 0.70 : 0.90, down = thickEnds ? 0.70 : 0.90
        let safeFractions = [0.22, 0.36, 0.50, 0.64, 0.78]
        func isMaterial(_ x: Double, _ y: Double) -> Bool {
            let brightness = image.brightness(x: x, y: y, span: probeSpan)
            return ring.materialIsLight ? brightness > field(x, y) : brightness < field(x, y)
        }
        let innerBandBackgrounds = safeFractions.flatMap { fraction -> [Bool] in
            let x = ring.left.position + (ring.right.position - ring.left.position) * fraction
            let y = ring.top.position + (ring.bottom.position - ring.top.position) * fraction
            return [
                !isMaterial(ring.left.position + leftThickness * across, y),
                !isMaterial(ring.right.position - rightThickness * across, y),
                !isMaterial(x, ring.top.position + topThickness * down),
                !isMaterial(x, ring.bottom.position - bottomThickness * down),
            ]
        }
        let innerBandScore = Double(innerBandBackgrounds.filter(\.self).count) / Double(innerBandBackgrounds.count)
        guard innerBandScore >= 0.65 else {
            return nil
        }
        let frame = CGRect(
            x: ring.left.position - leftThickness / 2,
            y: ring.top.position - topThickness / 2,
            width: outerWidth,
            height: outerHeight
        ).intersection(CGRect(x: 0, y: 0, width: width, height: height)).integral
        guard frame.width >= 16, frame.height >= 16,
              frame.width < width * 0.98 || frame.height < height * 0.98 else {
            return nil
        }
        guard let raster = image.cropped(to: frame) else {
            return nil
        }
        return .init(raster: raster, frame: frame)
        }
    }

    private func sampledMatricesCore(
        from image: Raster,
        samplingSpace: SamplingSpace,
        validationGates: Open3DPCValidationGates
    ) -> SamplingResult {
        let width = Double(image.width)
        let height = Double(image.height)
        let shortestSide = min(width, height)
        guard shortestSide >= 16 else {
            return .init(matrices: [], rejection: "rectified frame too small", reason: .rectifiedFrameTooSmall)
        }

        let field = ThresholdField(image: image, span: max(1, shortestSide / 120))
        guard field.contrast >= 28 else {
            return .init(matrices: [], rejection: "frame contrast below threshold", reason: .frameContrastBelowThreshold)
        }

        struct Corner {
            let id: Int
            let xDirection: Double
            let yDirection: Double
        }
        let corners = [
            Corner(id: 0, xDirection: 1, yDirection: 1),
            Corner(id: 1, xDirection: -1, yDirection: 1),
            Corner(id: 2, xDirection: -1, yDirection: -1),
            Corner(id: 3, xDirection: 1, yDirection: -1),
        ]
        func median(_ values: [Double]) -> Double? {
            guard !values.isEmpty else { return nil }
            let sorted = values.sorted()
            return sorted[sorted.count / 2]
        }

        var candidates: [SampledMatrix] = []
        var rejection = "candidate interior lacks opposite material"
        var rejectionReason = Open3DPCRejection.interiorLacksOppositeMaterial
        var rejectionPriority = 0
        var deepestDiagnostics: StructuralDiagnostics?
        var physicalSignatureSeen = false
        func recordRejection(_ detail: String, _ reason: Open3DPCRejection, priority: Int) {
            guard priority >= rejectionPriority else { return }
            rejectionPriority = priority
            rejection = detail
            rejectionReason = reason
        }

        for materialIsLight in [false, true] {
            func isMaterial(_ brightness: Double, at x: Double, _ y: Double) -> Bool {
                materialIsLight ? brightness > field(x, y) : brightness < field(x, y)
            }

            /// How many of 25 probes across a cell are material. With `atLeast`, a cell that cannot reach
            /// it any more is given up early, and the count is then only known to be lower.
            func materialHits(centerX: Double, centerY: Double, xRadius: Double, yRadius: Double, span: Double, atLeast: Int = 0) -> Int {
                var hits = 0, index = 0
                while index < 25 {
                    let x = centerX + Self.probeOffset(index / 5) * xRadius
                    let y = centerY + Self.probeOffset(index % 5) * yRadius
                    index += 1
                    if isMaterial(image.brightness(x: x, y: y, span: span), at: x, y) {
                        hits += 1
                    } else if index - hits > 25 - atLeast {
                        return hits
                    }
                }
                return hits
            }
            func materialFraction(centerX: Double, centerY: Double, xRadius: Double, yRadius: Double, span: Double) -> Double {
                Double(materialHits(centerX: centerX, centerY: centerY, xRadius: xRadius, yRadius: yRadius, span: span)) / 25
            }

            let interiorMaterial = materialFraction(
                centerX: width * 0.5, centerY: height * 0.5,
                xRadius: width * 0.38, yRadius: height * 0.38,
                span: max(1, shortestSide / 150)
            )
            let interiorBackground = 1 - interiorMaterial
            var diagnostics = StructuralDiagnostics(
                interiorBackgroundScore: interiorBackground,
                horizontalFrameThickness: nil,
                verticalFrameThickness: nil,
                moduleAspectRatio: nil,
                markerCornerScore: nil,
                attachedMarker: nil
            )

            // Polarity is a property of the outer frame: the ring is material for exactly one of
            // the two assignments. Sample well inside the frame band and away from the corners, so
            // neither the orientation marker nor a rectification edge decides this.
            // Several insets, best wins. Rectification never lands the crop exactly on the frame, so
            // a single inset would judge polarity from whichever side the crop happened to miss.
            // Every inset here stays well within a half-module band, so none can reach a data cell.
            let ringProbe = max(1, shortestSide / 150)
            let ringMaterialFraction = [0.02, 0.05, 0.08].map { depth -> Double in
                let inset = max(1, shortestSide * depth)
                let samples = (1...9).flatMap { index -> [(x: Double, y: Double)] in
                    let fraction = Double(index) / 10
                    return [
                        (width * fraction, inset),
                        (width * fraction, height - inset),
                        (inset, height * fraction),
                        (width - inset, height * fraction),
                    ]
                }
                let hits = samples.filter {
                    isMaterial(image.brightness(x: $0.x, y: $0.y, span: ringProbe), at: $0.x, $0.y)
                }.count
                return Double(hits) / Double(samples.count)
            }.max() ?? 0
            guard ringMaterialFraction >= 0.70 else {
                deepestDiagnostics = diagnostics
                recordRejection("outer frame ring is not this polarity's material", .polarityRingNotMaterial, priority: 1)
                continue
            }
            // A code always carries at least its orientation marker inside the ring, so a candidate
            // with a wholly empty interior is not one.
            guard interiorMaterial >= 0.025 else {
                deepestDiagnostics = diagnostics
                recordRejection("candidate interior lacks opposite material", .interiorLacksOppositeMaterial, priority: 1)
                continue
            }

            /// Locates the frame-to-background transition along one inward ray to sub-pixel
            /// precision. Point samples, not a neighbourhood average: a box filter moves the
            /// apparent edge outward, and because the caller doubles this into `M`, that error
            /// arrives at the lattice twice over.
            func frameEdgeTransition(
                startX: Double, startY: Double, deltaX: Double, deltaY: Double, limit: Double
            ) -> Double? {
                func point(_ distance: Double) -> (x: Double, y: Double) {
                    (startX + deltaX * distance, startY + deltaY * distance)
                }
                func sample(_ distance: Double) -> Double {
                    let probe = point(distance)
                    return image.brightness(x: probe.x, y: probe.y, span: 0, minimumHalf: 0)
                }
                func material(_ distance: Double) -> Bool {
                    let probe = point(distance)
                    return isMaterial(sample(distance), at: probe.x, probe.y)
                }
                func threshold(_ distance: Double) -> Double {
                    let probe = point(distance)
                    return field(probe.x, probe.y)
                }
                // Walk at a resolution-proportional step to bracket the transition, then refine
                // only inside that bracket. A fixed fine step here would make every ray's cost grow
                // with the candidate's pixel size, and this runs for six rays on each of four edges,
                // for both polarities, on every registered candidate in every video frame.
                let coarseStep = max(0.5, shortestSide / 240)
                var entry = coarseStep * 0.5
                while entry <= limit, !material(entry) { entry += coarseStep }
                guard entry <= limit else { return nil }
                // Discount only the background actually skipped. `entry` also carries the half-step
                // offset of the very first probe, which is not a gap and must not shorten the band.
                let skipped = entry - coarseStep * 0.5
                var lastMaterial = entry
                var distance = entry + coarseStep
                var bracketEnd: Double?
                while distance <= limit {
                    if !material(distance) { bracketEnd = distance; break }
                    lastMaterial = distance
                    distance += coarseStep
                }
                guard let bracketEnd else { return nil }

                // Refine to sub-pixel: step through the bracket, then interpolate the crossing.
                let fineStep = 0.5
                var previous = sample(lastMaterial)
                var fine = lastMaterial + fineStep
                while fine < bracketEnd {
                    let current = sample(fine)
                    if !material(fine) {
                        let span = current - previous
                        let crossing = abs(span) > 0.0001 ? (threshold(fine) - previous) / span : 0.5
                        return fine - fineStep + min(max(crossing, 0), 1) * fineStep - skipped
                    }
                    previous = current
                    fine += fineStep
                }
                let span = sample(bracketEnd) - previous
                let crossing = abs(span) > 0.0001 ? (threshold(bracketEnd) - previous) / span : 0.5
                return max(fine - fineStep, lastMaterial) + min(max(crossing, 0), 1) * fineStep - skipped
            }

            let nearEdgeFractions = [0.25, 0.35, 0.45]
            let farEdgeFractions = [0.55, 0.65, 0.75]
            func edgeThickness(startX: Double, startY: Double, deltaX: Double, deltaY: Double) -> Double? {
                let alongVerticalEdge = deltaX != 0
                let limit = (alongVerticalEdge ? width : height) * 0.22
                func transitions(over fractions: [Double]) -> [Double] {
                    fractions.compactMap { fraction -> Double? in
                        frameEdgeTransition(
                            startX: alongVerticalEdge ? startX : width * fraction,
                            startY: alongVerticalEdge ? height * fraction : startY,
                            deltaX: deltaX, deltaY: deltaY, limit: limit
                        )
                    }
                }
                let near = transitions(over: nearEdgeFractions)
                let far = transitions(over: farEdgeFractions)
                guard near.count + far.count >= 3 else { return nil }
                switch (median(near), median(far)) {
                case let (near?, far?): return min(near, far)
                case let (near, far): return near ?? far
                }
            }
            // Every ray starts on an outermost pixel *centre*. Starting the opposite pair at
            // `width`/`height` put them a pixel beyond the last centre, so the two sides of the
            // same frame disagreed by about a pixel and the parity gate rejected correct codes.
            guard let leftThickness = edgeThickness(startX: 0, startY: 0, deltaX: 1, deltaY: 0),
                  let rightThickness = edgeThickness(startX: width - 1, startY: 0, deltaX: -1, deltaY: 0),
                  let topThickness = edgeThickness(startX: 0, startY: 0, deltaX: 0, deltaY: 1),
                  let bottomThickness = edgeThickness(startX: 0, startY: height - 1, deltaX: 0, deltaY: -1)
            else {
                deepestDiagnostics = diagnostics
                recordRejection("outer frame thickness is inconsistent", .frameThicknessInconsistent, priority: 2)
                continue
            }
            // Opposing edges measure the same quantity, so combine them. The previous `median` of a
            // two-element array returned the larger, which compounded the outward bias above.
            let horizontalThickness = (leftThickness + rightThickness) / 2
            let verticalThickness = (topThickness + bottomThickness) / 2
            guard horizontalThickness > 0.5, verticalThickness > 0.5,
                  horizontalThickness <= width * 0.2, verticalThickness <= height * 0.2 else {
                deepestDiagnostics = diagnostics
                recordRejection("outer frame thickness is inconsistent", .frameThicknessInconsistent, priority: 2)
                continue
            }
            let frameThicknessIsConsistent =
                abs(leftThickness - rightThickness) / horizontalThickness <= 0.25
                && abs(topThickness - bottomThickness) / verticalThickness <= 0.25
            guard !validationGates.requireConsistentFrameThickness || frameThicknessIsConsistent else {
                deepestDiagnostics = diagnostics
                recordRejection("outer frame thickness is inconsistent", .frameThicknessInconsistent, priority: 2)
                continue
            }
            diagnostics = StructuralDiagnostics(
                interiorBackgroundScore: interiorBackground,
                horizontalFrameThickness: horizontalThickness,
                verticalFrameThickness: verticalThickness,
                moduleAspectRatio: nil,
                markerCornerScore: nil,
                attachedMarker: nil
            )
            for kind in FrameKind.possible(horizontal: horizontalThickness, vertical: verticalThickness) {
                var measuredMx = horizontalThickness / kind.x
                var measuredMy = verticalThickness / kind.y
                var edgeMeasured = false
                let squareModuleAspectLimit = 1.12
                // How far a hypothesis module may sit from the measured one.
                let moduleAgreementTolerance = 0.20
                let measuredModuleAspectRatio = max(measuredMx, measuredMy) / min(measuredMx, measuredMy)
                diagnostics = StructuralDiagnostics(
                    interiorBackgroundScore: interiorBackground,
                    horizontalFrameThickness: horizontalThickness,
                    verticalFrameThickness: verticalThickness,
                    moduleAspectRatio: measuredModuleAspectRatio,
                    markerCornerScore: nil,
                    attachedMarker: nil
                )
                guard !validationGates.requireSquareModules || measuredModuleAspectRatio <= squareModuleAspectLimit else {
                    deepestDiagnostics = diagnostics
                    recordRejection(
                        "rectified M is not square (Mx/My \(String(format: "%.2f", measuredModuleAspectRatio)))",
                        .modulesNotSquare,
                        priority: 3
                    )
                    continue
                }

                func cornerMaterialRun(_ corner: Corner, alongX: Bool, cross: Double) -> Double {
                    let step = max(0.5, shortestSide / 240)
                    let limit = (alongX ? width : height) * 0.6
                    var distance = 0.0
                    var lastMaterial = 0.0
                    var backgroundRun = 0
                    while distance <= limit {
                        let along = (alongX ? corner.xDirection : corner.yDirection) > 0
                            ? distance
                            : (alongX ? width : height) - distance
                        let x = alongX ? along : cross
                        let y = alongX ? cross : along
                        let brightness = image.brightness(x: x, y: y, span: 0, minimumHalf: 0)
                        if isMaterial(brightness, at: x, y) {
                            lastMaterial = distance
                            backgroundRun = 0
                        } else {
                            backgroundRun += 1
                            if backgroundRun >= 2 { break }
                        }
                        distance += step
                    }
                    return lastMaterial
                }
                // Probe one nominal module in from each edge: past the frame band, still inside the
                // block. The block is large enough that a sizeable error in the seed still lands there.
                let blockRuns = corners.map { corner -> (x: Double, y: Double) in
                    let crossY = corner.yDirection > 0 ? (kind.y + 0.5) * measuredMy : height - (kind.y + 0.5) * measuredMy
                    let crossX = corner.xDirection > 0 ? (kind.x + 0.5) * measuredMx : width - (kind.x + 0.5) * measuredMx
                    return (cornerMaterialRun(corner, alongX: true, cross: crossY),
                            cornerMaterialRun(corner, alongX: false, cross: crossX))
                }
                if let best = blockRuns.enumerated().max(by: { min($0.element.x, $0.element.y) < min($1.element.x, $1.element.y) }) {
                    let others = blockRuns.enumerated().filter { $0.offset != best.offset }
                    let medianOther = others.map { min($0.element.x, $0.element.y) }.sorted()[1]
                    let blockMx = best.element.x / (1 + kind.x)
                    let blockMy = best.element.y / (1 + kind.y)
                    if min(best.element.x, best.element.y) >= medianOther * (kind == .thin ? 1.8 : 1.3),
                       blockMx / measuredMx > 0.55, blockMx / measuredMx < 1.9,
                       blockMy / measuredMy > 0.55, blockMy / measuredMy < 1.9 {
                        // Combine both estimates, weighted by precision rather than averaged evenly.
                        // Edge localisation carries roughly the same absolute error either way, but it
                        // reaches M differently: the line gives M = 2t, so 2σ; the block gives
                        // M = b/1.5, so σ/1.5. Inverse-variance weights are then 2.25 : 0.25 — nine to
                        // one for the block. An even average would discard most of its advantage.
                        let blockWeight = 0.9
                        measuredMx = blockWeight * blockMx + (1 - blockWeight) * measuredMx
                        measuredMy = blockWeight * blockMy + (1 - blockWeight) * measuredMy
                        // The frame's inner edge and the feature's far edge both turn material into
                        // background, so blur or glare that moves one moves the other the same way: their
                        // distance is M itself. Thickness and the corner block are runs of material, and
                        // glare shrinks both.
                        let corner = corners[best.offset]
                        func featureEdge(alongX: Bool) -> Double? {
                            let runs = Self.featureRayFractions.compactMap { fraction -> Double? in
                                alongX
                                    ? frameEdgeTransition(
                                        startX: corner.xDirection > 0 ? 0 : width - 1,
                                        startY: corner.yDirection > 0 ? verticalThickness + fraction * measuredMy : height - verticalThickness - fraction * measuredMy,
                                        deltaX: corner.xDirection > 0 ? 1 : -1, deltaY: 0, limit: width * 0.6)
                                    : frameEdgeTransition(
                                        startX: corner.xDirection > 0 ? horizontalThickness + fraction * measuredMx : width - horizontalThickness - fraction * measuredMx,
                                        startY: corner.yDirection > 0 ? 0 : height - 1,
                                        deltaX: 0, deltaY: corner.yDirection > 0 ? 1 : -1, limit: height * 0.6)
                            }
                            return runs.count >= 2 ? median(runs) : nil
                        }
                        if let featureX = featureEdge(alongX: true), let featureY = featureEdge(alongX: false) {
                            let edgeMx = featureX - (corner.xDirection > 0 ? leftThickness : rightThickness)
                            let edgeMy = featureY - (corner.yDirection > 0 ? topThickness : bottomThickness)
                            if abs(edgeMx / measuredMx - 1) < 0.3, abs(edgeMy / measuredMy - 1) < 0.3 {
                                measuredMx = edgeMx
                                measuredMy = edgeMy
                                edgeMeasured = true
                            }
                        }
                    }
                }
                // Which frame this is, by the difference of the two thicknesses in modules, each measured along
                // its own axis: perspective cannot change it, and glare thins both alike.
                let difference = horizontalThickness / measuredMx - verticalThickness / measuredMy
                let anotherFrame = edgeMeasured
                    ? abs(difference - (kind.x - kind.y)) > Self.thickTolerance
                    : kind != .thin || max(horizontalThickness / verticalThickness, verticalThickness / horizontalThickness) > Self.thinRatioLimit
                if anotherFrame {
                    recordRejection("frame sides do not fit this kind of frame", .frameThicknessInconsistent, priority: 2)
                    continue
                }
                // The opening inside the frame is (W + 1) × (H + 1) modules whatever the blur: both of its
                // edges move with the material. The whole frame, (W + 2) × (H + 2) when thin, grows and shrinks with it.
                let openWidth = width - leftThickness - rightThickness
                let openHeight = height - topThickness - bottomThickness
                func scaleError(_ geometry: Open3DPC.Geometry) -> Double {
                    max(abs(openWidth / Double(geometry.width + 1) / measuredMx - 1),
                        abs(openHeight / Double(geometry.height + 1) / measuredMy - 1))
                }
                let sampleSpan = min(measuredMx, measuredMy) * 0.12

                func point(_ corner: Corner, xInset: Double, yInset: Double) -> (Double, Double) {
                    (
                        corner.xDirection > 0 ? xInset : width - xInset,
                        corner.yDirection > 0 ? yInset : height - yInset
                    )
                }
                /// Measure the marker itself, not the combined frame-and-marker 1.5M corner.
                /// The square begins at the *inner* frame guides, which remain meaningful even if
                /// perspective correction clipped or softened an outer frame edge.
                func innerMarkerFrame(
                    for corner: Corner,
                    horizontalModule: Double,
                    verticalModule: Double,
                    imageWidth: Double,
                    imageHeight: Double,
                    horizontalFrameThickness: Double,
                    verticalFrameThickness: Double
                ) -> CGRect {
                    CGRect(
                        x: corner.xDirection > 0
                            ? horizontalFrameThickness
                            : imageWidth - horizontalFrameThickness - horizontalModule,
                        y: corner.yDirection > 0
                            ? verticalFrameThickness
                            : imageHeight - verticalFrameThickness - verticalModule,
                        width: horizontalModule,
                        height: verticalModule
                    )
                }
                func attachedMarker(
                    for corner: Corner,
                    horizontalModule: Double,
                    verticalModule: Double,
                    score: Double,
                    imageWidth: Double,
                    imageHeight: Double,
                    samplingSpace: SamplingSpace
                ) -> Open3DPCVisualMetrics.AttachedMarker {
                    let local = innerMarkerFrame(
                        for: corner,
                        horizontalModule: horizontalModule,
                        verticalModule: verticalModule,
                        imageWidth: imageWidth,
                        imageHeight: imageHeight,
                        horizontalFrameThickness: horizontalThickness,
                        verticalFrameThickness: verticalThickness
                    )
                    let scaleX = samplingSpace.outerFrame.width / CGFloat(imageWidth)
                    let scaleY = samplingSpace.outerFrame.height / CGFloat(imageHeight)
                    return .init(
                        frame: CGRect(
                            x: samplingSpace.outerFrame.minX + local.minX * scaleX,
                            y: samplingSpace.outerFrame.minY + local.minY * scaleY,
                            width: local.width * scaleX,
                            height: local.height * scaleY
                        ),
                        horizontalModule: horizontalModule * Double(scaleX),
                        verticalModule: verticalModule * Double(scaleY),
                        materialScore: score
                    )
                }
                func cornerBlockHits(_ corner: Corner, horizontalModule: Double, verticalModule: Double) -> Int {
                    let marker = innerMarkerFrame(
                        for: corner,
                        horizontalModule: horizontalModule,
                        verticalModule: verticalModule,
                        imageWidth: width,
                        imageHeight: height,
                        horizontalFrameThickness: horizontalThickness,
                        verticalFrameThickness: verticalThickness
                    )
                    return materialHits(
                        centerX: marker.midX,
                        centerY: marker.midY,
                        xRadius: horizontalModule * 0.34,
                        yRadius: verticalModule * 0.34,
                        span: sampleSpan,
                        atLeast: Self.markerHits
                    )
                }
                let measuredMarkerCandidates = corners.filter {
                    cornerBlockHits($0, horizontalModule: measuredMx, verticalModule: measuredMy) >= Self.markerHits
                }
                let shapes = validationGates.shapes
                // With the shapes known, each one is tried at the module its own frame gives, so a module
                // measured wrong under glare cannot reject the code here.
                guard measuredMarkerCandidates.count == 1 || shapes != nil else {
                    deepestDiagnostics = diagnostics
                    recordRejection(
                        measuredMarkerCandidates.isEmpty
                            ? "no unique frame-attached M×M marker from inner frame guides"
                            : "ambiguous frame-attached corner markers",
                        measuredMarkerCandidates.isEmpty ? .noUniqueAttachedMarker : .ambiguousCornerMarkers,
                        priority: 3
                    )
                    continue
                }
                let measuredMarker = measuredMarkerCandidates.count == 1 ? measuredMarkerCandidates.first : nil
                let measuredMarkerScore = measuredMarker.map {
                    Double(cornerBlockHits($0, horizontalModule: measuredMx, verticalModule: measuredMy)) / 25
                }
                diagnostics = StructuralDiagnostics(
                    interiorBackgroundScore: interiorBackground,
                    horizontalFrameThickness: horizontalThickness,
                    verticalFrameThickness: verticalThickness,
                    moduleAspectRatio: measuredModuleAspectRatio,
                    markerCornerScore: measuredMarkerScore,
                    attachedMarker: measuredMarker.map {
                        attachedMarker(
                            for: $0,
                            horizontalModule: measuredMx,
                            verticalModule: measuredMy,
                            score: measuredMarkerScore ?? 0,
                            imageWidth: width,
                            imageHeight: height,
                            samplingSpace: samplingSpace
                        )
                    }
                )
                deepestDiagnostics = diagnostics

                // The accepted shapes this frame can be, each at the module its own frame gives. Glare that
                // thins the frame shrinks the outside and widens the opening by the same amount, so their
                // mean, (W + 1.5) modules for a thin frame, holds still. A shape is kept while the module it gives across and
                // down agree and stay near what was measured, so the hint never forces a picture into a shape
                // it does not have: a shape one row too many gives a module shorter than any glare explains.
                var hintedErrors: [Open3DPC.Geometry: Double] = [:]
                for geometry in shapes ?? [] where kind.fits(geometry) {
                    let across = (width + openWidth) / (2 * (Double(geometry.width) + 1 + kind.x))
                    let down = (height + openHeight) / (2 * (Double(geometry.height) + 1 + kind.y))
                    let aspect = abs(across / down - 1)
                    let ratios = [across / measuredMx, down / measuredMy]
                    let agrees = edgeMeasured
                        ? ratios.allSatisfy { abs($0 - 1) <= Self.hintedEdgeLimit }
                        : ratios.allSatisfy { Self.hintedRunRange.contains($0) }
                    guard min(width / (Double(geometry.width) + 1 + 2 * kind.x), height / (Double(geometry.height) + 1 + 2 * kind.y)) >= 2.5,
                          aspect <= Self.hintedAspectLimit, agrees else { continue }
                    hintedErrors[geometry] = edgeMeasured ? ratios.map { abs($0 - 1) }.max()! : aspect
                }

                let estimatedRows = Int((openHeight / measuredMy).rounded()) - 1
                let estimatedColumns = Int((openWidth / measuredMx).rounded()) - 1
                // When no accepted shape fits its own frame, the shapes near the measured size are tried as in a
                // session that names none, under the same gates: naming the shapes must not lose a code.
                let hinted = !hintedErrors.isEmpty
                let geometries = hinted
                    ? hintedErrors.sorted { $0.value < $1.value }.map(\.key)
                    : measuredMarker == nil ? [] : (-1...1).flatMap { rowOffset in
                    (-1...1).compactMap { columnOffset -> Open3DPC.Geometry? in
                        let geometry = Open3DPC.Geometry(
                            height: estimatedRows + rowOffset,
                            width: estimatedColumns + columnOffset
                        )
                        let horizontalModule = width / (Double(geometry.width) + 1 + 2 * kind.x)
                        let verticalModule = height / (Double(geometry.height) + 1 + 2 * kind.y)
                        // The lattice is measured in image orientation, which for a quarter-turned code
                        // is the transpose of its normalized geometry. Filtering on `isValid` here
                        // discarded every hypothesis for a portrait code before rotation normalization
                        // could run.
                        guard shapes?.contains(geometry) ?? true, kind.fits(geometry),
                              min(horizontalModule, verticalModule) >= 2.5,
                              scaleError(geometry) <= moduleAgreementTolerance else {
                            return nil
                        }
                        return geometry
                    }
                }
                guard !geometries.isEmpty else {
                    deepestDiagnostics = diagnostics
                    recordRejection(
                        shapes != nil ? "frame fits none of the accepted shapes" : "frame scale does not fit a protocol-valid grid",
                        .noProtocolValidGrid,
                        priority: 5
                    )
                    continue
                }

                for geometry in geometries {
                    let rows = geometry.height
                    let columns = geometry.width
                    let horizontalModule = width / (Double(columns) + 1 + 2 * kind.x)
                    let verticalModule = height / (Double(rows) + 1 + 2 * kind.y)
                    let moduleAspectRatio = max(horizontalModule, verticalModule) / min(horizontalModule, verticalModule)
                    guard !validationGates.requireSquareModules || moduleAspectRatio <= squareModuleAspectLimit else {
                        recordRejection(
                            "grid modules are not square (Mx/My \(String(format: "%.2f", moduleAspectRatio)))",
                            .modulesNotSquare,
                            priority: 5
                        )
                        continue
                    }
                    let markerCandidates = corners.filter {
                        cornerBlockHits($0, horizontalModule: horizontalModule, verticalModule: verticalModule) >= Self.markerHits
                    }
                    guard markerCandidates.count == 1,
                          let marker = markerCandidates.first,
                          hinted || marker.id == measuredMarker?.id else {
                        recordRejection("corner marker does not agree with measured frame scale", .markerDisagreesWithScale, priority: 5)
                        continue
                    }
                    let markerScore = Double(cornerBlockHits(marker, horizontalModule: horizontalModule, verticalModule: verticalModule)) / 25
                    let markerRow = marker.yDirection > 0 ? 0 : rows - 1
                    let markerColumn = marker.xDirection > 0 ? 0 : columns - 1
                    func point(_ corner: Corner, xInset: Double, yInset: Double) -> (Double, Double) {
                        (
                            corner.xDirection > 0 ? xInset : width - xInset,
                            corner.yDirection > 0 ? yInset : height - yInset
                        )
                    }

                    var frameHits = 0
                    var frameTotal = 0
                    for index in 1...18 {
                        let x = width * Double(index) / 19
                        let y = height * Double(index) / 19
                        let points = [
                            (x, verticalModule * kind.y / 2),
                            (x, height - verticalModule * kind.y / 2),
                            (horizontalModule * kind.x / 2, y),
                            (width - horizontalModule * kind.x / 2, y),
                        ]
                        for (x, y) in points {
                            if isMaterial(image.brightness(x: x, y: y, span: sampleSpan), at: x, y) { frameHits += 1 }
                            frameTotal += 1
                        }
                    }
                    let frameScore = Double(frameHits) / Double(frameTotal)
                    guard !validationGates.requireOuterFrameContinuity || frameScore >= 0.76 else {
                        recordRejection("outer frame continuity \(Int((frameScore * 100).rounded()))%", .outerFrameDiscontinuous, priority: 2)
                        continue
                    }
                    physicalSignatureSeen = true

                    let gridMarkerQuietPoints: [(Double, Double)] = [
                        point(marker, xInset: (kind.x + 1.25) * horizontalModule, yInset: (kind.y + 0.5) * verticalModule),
                        point(marker, xInset: (kind.x + 0.5) * horizontalModule, yInset: (kind.y + 1.25) * verticalModule),
                        point(marker, xInset: (kind.x + 1.25) * horizontalModule, yInset: (kind.y + 1.25) * verticalModule),
                    ]
                    // The three immediate M/2 samples are geometric evidence, not a tolerance
                    // bucket. Letting one slip through is exactly how a 3×6 lattice can imitate a
                    // real 2×6 marker in a smooth raster.
                    let markerQuietBandIsClear = gridMarkerQuietPoints.allSatisfy {
                        !isMaterial(image.brightness(x: $0.0, y: $0.1, span: sampleSpan), at: $0.0, $0.1)
                    }
                    guard !validationGates.requireMarkerQuietBand || markerQuietBandIsClear else {
                        recordRejection("marker-to-module M/2 background band missing", .markerQuietBandMissing, priority: 3)
                        continue
                    }
                    var quietPoints = gridMarkerQuietPoints
                    for row in 0..<rows {
                        for column in 0..<columns where row != markerRow || column != markerColumn {
                            let centerX = (Double(column) + 1 + kind.x) * horizontalModule
                            let centerY = (Double(row) + 1 + kind.y) * verticalModule
                            if column == 0 { quietPoints.append(((kind.x + 0.25) * horizontalModule, centerY)) }
                            if column == columns - 1 { quietPoints.append((width - (kind.x + 0.25) * horizontalModule, centerY)) }
                            if row == 0 { quietPoints.append((centerX, (kind.y + 0.25) * verticalModule)) }
                            if row == rows - 1 { quietPoints.append((centerX, height - (kind.y + 0.25) * verticalModule)) }
                        }
                    }
                    let quietHits = quietPoints.filter {
                        !isMaterial(image.brightness(x: $0.0, y: $0.1, span: sampleSpan), at: $0.0, $0.1)
                    }.count
                    let quietScore = Double(quietHits) / Double(quietPoints.count)
                    guard !validationGates.requireModuleQuietBands || quietScore >= 0.84 else {
                        recordRejection("M/2 background band missing \(Int((quietScore * 100).rounded()))%", .moduleQuietBandMissing, priority: 3)
                        continue
                    }

                    var sampled: [[Open3DPC.Cell]] = []
                    var confidences: [Open3DPCVisualMetrics.CellConfidence] = []
                    var lowestConfidence = 1.0
                    for row in 0..<rows {
                        var values: [Open3DPC.Cell] = []
                        for column in 0..<columns {
                            if row == markerRow, column == markerColumn {
                                values.append(.orientation)
                                continue
                            }
                            let fraction = materialFraction(
                                centerX: (Double(column) + 1 + kind.x) * horizontalModule,
                                centerY: (Double(row) + 1 + kind.y) * verticalModule,
                                xRadius: horizontalModule * 0.30,
                                yRadius: verticalModule * 0.30,
                                span: sampleSpan
                            )
                            let confidence = abs(fraction - 0.5) * 2
                            confidences.append(.init(row: row, column: column, confidence: confidence))
                            lowestConfidence = min(lowestConfidence, confidence)
                            values.append(fraction >= 0.5 ? .one : .zero)
                        }
                        sampled.append(values)
                    }
                    guard lowestConfidence >= 0.30 else {
                        recordRejection("ambiguous cell confidence \(Int((lowestConfidence * 100).rounded()))%", .ambiguousCellConfidence, priority: 4)
                        continue
                    }
                    let structuralScore = 0.45 * frameScore + 0.25 * markerScore + 0.20 * quietScore + 0.10 * lowestConfidence
                    candidates.append(SampledMatrix(
                        matrix: Open3DPC.Matrix(rows: sampled),
                        rows: rows,
                        columns: columns,
                        module: min(horizontalModule, verticalModule),
                        edgeMaterialFraction: frameScore,
                        horizontalModule: horizontalModule,
                        verticalModule: verticalModule,
                        markerScore: markerScore,
                        quietBandScore: quietScore,
                        lowestCellConfidence: lowestConfidence,
                        scaleError: hintedErrors[geometry] ?? scaleError(geometry),
                        edgeMeasured: edgeMeasured || hinted,
                        diagnostics: StructuralDiagnostics(
                            interiorBackgroundScore: interiorBackground,
                            horizontalFrameThickness: horizontalThickness,
                            verticalFrameThickness: verticalThickness,
                            moduleAspectRatio: moduleAspectRatio,
                            markerCornerScore: markerScore,
                            attachedMarker: attachedMarker(
                                for: measuredMarker ?? marker,
                                horizontalModule: measuredMarker == nil ? horizontalModule : measuredMx,
                                verticalModule: measuredMarker == nil ? verticalModule : measuredMy,
                                score: measuredMarkerScore ?? markerScore,
                                imageWidth: width,
                                imageHeight: height,
                                samplingSpace: samplingSpace
                            )
                        ),
                        cellConfidences: confidences,
                        structuralScore: structuralScore,
                        samplingGrid: .init(
                            canvasSize: samplingSpace.canvasSize,
                            outerFrame: samplingSpace.outerFrame,
                            geometry: geometry,
                            horizontalModule: horizontalModule,
                            verticalModule: verticalModule
                        ),
                        kind: kind,
                        opening: CGRect(
                            x: samplingSpace.outerFrame.minX + leftThickness, y: samplingSpace.outerFrame.minY + topThickness,
                            width: openWidth, height: openHeight
                        ),
                        measuredModule: CGSize(width: measuredMx, height: measuredMy)
                    ))
                }
            }
        }
        let ranked = candidates.sorted { $0.structuralScore > $1.structuralScore }
        guard let best = ranked.first else {
            return .init(
                matrices: [], rejection: rejection, reason: rejectionReason,
                diagnostics: deepestDiagnostics, hasPhysicalSignature: physicalSignatureSeen
            )
        }
        // Note for whoever widens the lattice search again: strengthening this comparison does not
        // make that safe. Dropping the 0.06 precondition and picking the best rival of a *different*
        // lattice — both tried — leaves `corners 0.25 M + sigma 0.20 M` decoding a wrong payload on
        // a 2x8, because under that stress the true 2x6 does not survive to become a candidate at
        // all. With one survivor there is nothing to compare, so the defence has to be an absolute
        // test on the winner rather than a comparative one.
        if let runnerUp = ranked.dropFirst().first,
           (runnerUp.rows != best.rows || runnerUp.columns != best.columns || runnerUp.kind != best.kind),
           best.structuralScore - runnerUp.structuralScore < 0.06 {
            let separation = best.lowestCellConfidence - runnerUp.lowestCellConfidence
            if separation < Self.cellConfidenceTieBreak {
                let tied = ranked.filter { best.structuralScore - $0.structuralScore < 0.06 }.sorted { $0.scaleError < $1.scaleError }
                if tied[0].edgeMeasured, tied[0].scaleError <= Self.scaleAgreement,
                   tied[1].scaleError - tied[0].scaleError >= Self.scaleSeparation {
                    return .init(matrices: [tied[0]], rejection: "", diagnostics: tied[0].diagnostics, hasPhysicalSignature: true)
                }
            }
            guard separation >= Self.cellConfidenceTieBreak else {
                return .init(
                    matrices: [],
                    rejection: "ambiguous geometry hypotheses \(best.rows)×\(best.columns) / \(runnerUp.rows)×\(runnerUp.columns)",
                    reason: .ambiguousGeometry,
                    diagnostics: best.diagnostics,
                    hasPhysicalSignature: true
                )
            }
        }
        return .init(matrices: [best], rejection: "", diagnostics: best.diagnostics, hasPhysicalSignature: true)
    }

    func analyzeFixture(
        _ fixture: Open3DPCVisualFixture,
        validationGates: Open3DPCValidationGates = .strict
    ) -> Open3DPCVisualFixtureOutcome {
        guard fixture.width > 0, fixture.height > 0,
              fixture.rgba.count >= fixture.width * fixture.height * 4 else {
            return .init(id: fixture.id, stage: .sampling, geometry: nil, payload: nil, detail: "invalid fixture raster")
        }
        let sampleMark = CFAbsoluteTimeGetCurrent()
        guard let raster = Raster(
            data: fixture.rgba as CFData, width: fixture.width, height: fixture.height, bytesPerRow: fixture.width * 4
        ) else {
            return .init(id: fixture.id, stage: .sampling, geometry: nil, payload: nil, detail: "invalid fixture raster")
        }
        let sampling = withExtendedLifetime(raster) { sampledMatricesOnEitherAxis(from: raster, validationGates: validationGates) }
        let sampleMilliseconds = (CFAbsoluteTimeGetCurrent() - sampleMark) * 1_000
        guard let sampled = sampling.matrices.first else {
            let stage: Stage = sampling.reason == .ambiguousCellConfidence ? .ambiguousCell : .sampling
            return .init(
                id: fixture.id, stage: stage, geometry: nil, payload: nil, detail: sampling.rejection,
                sampleMilliseconds: sampleMilliseconds
            )
        }
        switch Open3DPC.validate(sampled.matrix, frame: sampled.kind) {
        case .success(let value):
            return .init(
                id: fixture.id,
                stage: .validated,
                geometry: value.geometry,
                payload: value.payload,
                detail: sampled.detail,
                sampleMilliseconds: sampleMilliseconds
            )
        case .failure(.invalidGeometry):
            return .init(
                id: fixture.id, stage: .geometry, geometry: nil, payload: nil, detail: sampled.detail,
                sampleMilliseconds: sampleMilliseconds
            )
        case .failure(.invalidOrientation):
            return .init(
                id: fixture.id, stage: .orientation, geometry: nil, payload: nil, detail: sampled.detail,
                sampleMilliseconds: sampleMilliseconds
            )
        case .failure(.malformedMatrix):
            return .init(
                id: fixture.id, stage: .malformed, geometry: nil, payload: nil, detail: sampled.detail,
                sampleMilliseconds: sampleMilliseconds
            )
        case .failure(.crcMismatch):
            return .init(
                id: fixture.id, stage: .crc, geometry: nil, payload: nil, detail: sampled.detail,
                sampleMilliseconds: sampleMilliseconds
            )
        case .failure(.emptyDataRegion):
            return .init(
                id: fixture.id, stage: .emptyDataRegion, geometry: nil, payload: nil, detail: sampled.detail,
                sampleMilliseconds: sampleMilliseconds
            )
        }
    }

    private func hasSingleCornerStep(
        in luma: LumaPlane, corners: [CGPoint], threshold: Double, frameIsLight: Bool
    ) -> (runs: [Double], passes: Bool) {
        guard corners.count == 4 else { return ([], false) }
        func point(u: Double, v: Double) -> CGPoint {
            let top = CGPoint(
                x: corners[0].x + (corners[1].x - corners[0].x) * u,
                y: corners[0].y + (corners[1].y - corners[0].y) * u
            )
            let bottom = CGPoint(
                x: corners[3].x + (corners[2].x - corners[3].x) * u,
                y: corners[3].y + (corners[2].y - corners[3].y) * u
            )
            return CGPoint(x: top.x + (bottom.x - top.x) * v, y: top.y + (bottom.y - top.y) * v)
        }
        func isMaterial(_ brightness: Double) -> Bool {
            frameIsLight ? brightness > threshold : brightness < threshold
        }

        // The probe has to advance the same *distance* along both axes, not the same fraction of
        // each side. A parametric diagonal is a geometric one only on a square: on a 10 M × 3 M code
        // it is already 1.5 M down the long axis while the short axis is still inside the M/2 frame
        // line, so it leaves the M × M marker before the marker can lengthen anything and all four
        // corners return the identical run. Normalizing both axes to the shorter side keeps the
        // marker reachable at any aspect ratio, and — because the long axis is now walked in
        // short-side units — samples a strictly smaller neighbourhood of each corner than before.
        func sideLength(_ a: CGPoint, _ b: CGPoint) -> Double {
            Double(((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot())
        }
        let horizontalSide = (sideLength(corners[0], corners[1]) + sideLength(corners[3], corners[2])) / 2
        let verticalSide = (sideLength(corners[0], corners[3]) + sideLength(corners[1], corners[2])) / 2
        let shortestSide = min(horizontalSide, verticalSide)
        guard shortestSide > 0 else { return ([], false) }
        let uScale = shortestSide / horizontalSide
        let vScale = shortestSide / verticalSide

        // `limit` and every run below are now in units of the shorter side, so `runs[3] >= 0.03`
        // means 3% of that side at every aspect ratio instead of 3% of whichever side it fell on.
        let steps = 36
        let limit = 0.45
        var straight: [Double] = []
        for path in CornerPath.all {
            let runs = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)].map { origin -> Double in
                var lastMaterial = 0.0
                var backgroundRun = 0
                for index in 1...steps {
                    let distance = limit * Double(index) / Double(steps)
                    let u = origin.0 == 0 ? distance * uScale * path.u : 1 - distance * uScale * path.u
                    let v = origin.1 == 0 ? distance * vScale * path.v : 1 - distance * vScale * path.v
                    if isMaterial(luma.brightness(atImagePoint: point(u: u, v: v))) {
                        lastMaterial = distance
                        backgroundRun = 0
                    } else {
                        backgroundRun += 1
                        if backgroundRun >= 2 { break }
                    }
                }
                return lastMaterial
            }

            // Longest against second longest, so the step has to be unique rather than merely present.
            // Sorted for the verdict only; `runs` goes back in the order it was walked.
            let sorted = runs.sorted()
            if sorted[3] >= 0.03, sorted[3] >= sorted[2] * path.lead { return (runs, true) }
            if straight.isEmpty { straight = runs }
        }
        return (straight, false)
    }

    private func oppositeInteriorMaterial(
        in luma: LumaPlane,
        topLeft: CGPoint,
        topRight: CGPoint,
        bottomRight: CGPoint,
        bottomLeft: CGPoint
    ) -> OppositeMaterialPreflight {
        func point(u: Double, v: Double) -> CGPoint {
            let top = CGPoint(
                x: topLeft.x + (topRight.x - topLeft.x) * u,
                y: topLeft.y + (topRight.y - topLeft.y) * u
            )
            let bottom = CGPoint(
                x: bottomLeft.x + (bottomRight.x - bottomLeft.x) * u,
                y: bottomLeft.y + (bottomRight.y - bottomLeft.y) * u
            )
            return CGPoint(
                x: top.x + (bottom.x - top.x) * v,
                y: top.y + (bottom.y - top.y) * v
            )
        }
        func brightness(u: Double, v: Double) -> Double {
            luma.brightness(atImagePoint: point(u: u, v: v))
        }

        let edgeSteps = (1...8).map { Double($0) / 9 }
        let edgeBrightnesses = edgeSteps.flatMap { t in
            [
                brightness(u: t, v: 0.025),
                brightness(u: t, v: 0.975),
                brightness(u: 0.025, v: t),
                brightness(u: 0.975, v: t),
            ]
        }
        let interiorSteps = (1...9).map { 0.1 + Double($0 - 1) * 0.1 }
        let interiorBrightnesses = interiorSteps.flatMap { v in
            interiorSteps.map { u in brightness(u: u, v: v) }
        }
        let samples = edgeBrightnesses + interiorBrightnesses
        guard let minimum = samples.min(), let maximum = samples.max() else {
            return .init(oppositeMaterialScore: 0, hasOppositeMaterial: false)
        }
        let contrastSpan = maximum - minimum
        guard contrastSpan >= 28 else {
            // The span goes out with the rejection rather than being dropped with it: "flat" and
            // "flat by 3 counts out of the 28 it needed" are different findings.
            return .init(
                oppositeMaterialScore: 0, hasOppositeMaterial: false, contrastSpan: contrastSpan
            )
        }
        let frameBrightness = edgeBrightnesses.reduce(0, +) / Double(edgeBrightnesses.count)
        let threshold = (minimum + maximum) / 2
        let frameIsLight = frameBrightness > threshold
        let oppositeCount = interiorBrightnesses.filter { brightness in
            frameIsLight ? brightness < threshold : brightness > threshold
        }.count
        let score = Double(oppositeCount) / Double(interiorBrightnesses.count)
        return .init(
            oppositeMaterialScore: score, hasOppositeMaterial: score >= 0.01,
            threshold: threshold, frameIsLight: frameIsLight, contrastSpan: contrastSpan
        )
    }

    private struct ThresholdField {
        let minimum: Double
        let maximum: Double
        private let width: Double
        private let height: Double
        private let base: Double
        private let perX: Double
        private let perY: Double

        var contrast: Double { maximum - minimum }
        /// True when the fit found a real gradient rather than falling back to a flat threshold.
        var isGraded: Bool { perX != 0 || perY != 0 }

        init(image: Raster, span: Double) {
            width = Double(image.width)
            height = Double(image.height)
            let steps = 12
            var samples: [(x: Double, y: Double, value: Double)] = []
            for row in 1...steps {
                for column in 1...steps {
                    let x = Double(column) / Double(steps + 1)
                    let y = Double(row) / Double(steps + 1)
                    samples.append((x, y, image.brightness(x: width * x, y: height * y, span: span)))
                }
            }
            let values = samples.map(\.value)
            minimum = values.min() ?? 0
            maximum = values.max() ?? 0
            let flat = (minimum + maximum) / 2
            let globalContrast = maximum - minimum

            // One vote per tile, at its centre, from tiles that saw both classes. A tile covering
            // only background has no opinion about where the boundary lies and must not supply one.
            let tiles = 4
            var lows = [Double](repeating: .infinity, count: tiles * tiles)
            var highs = [Double](repeating: -.infinity, count: tiles * tiles)
            for sample in samples {
                let tile = Int(sample.y * Double(tiles)) * tiles + Int(sample.x * Double(tiles))
                if sample.value < lows[tile] { lows[tile] = sample.value }
                if sample.value > highs[tile] { highs[tile] = sample.value }
            }
            var points: [(x: Double, y: Double, threshold: Double)] = []
            for tileRow in 0..<tiles {
                for tileColumn in 0..<tiles {
                    let low = lows[tileRow * tiles + tileColumn], high = highs[tileRow * tiles + tileColumn]
                    guard high - low >= globalContrast * 0.5 else { continue }
                    points.append((
                        (Double(tileColumn) + 0.5) / Double(tiles),
                        (Double(tileRow) + 0.5) / Double(tiles),
                        (low + high) / 2
                    ))
                }
            }
            guard points.count >= 4 else {
                base = flat; perX = 0; perY = 0
                return
            }
            let n = Double(points.count)
            let sumX = points.reduce(0) { $0 + $1.x }, sumY = points.reduce(0) { $0 + $1.y }
            let sumXX = points.reduce(0) { $0 + $1.x * $1.x }, sumYY = points.reduce(0) { $0 + $1.y * $1.y }
            let sumXY = points.reduce(0) { $0 + $1.x * $1.y }
            let sumT = points.reduce(0) { $0 + $1.threshold }
            let sumXT = points.reduce(0) { $0 + $1.x * $1.threshold }
            let sumYT = points.reduce(0) { $0 + $1.y * $1.threshold }
            let determinant = n * (sumXX * sumYY - sumXY * sumXY)
                - sumX * (sumX * sumYY - sumXY * sumY)
                + sumY * (sumX * sumXY - sumXX * sumY)
            guard abs(determinant) > 1e-9 else {
                base = flat; perX = 0; perY = 0
                return
            }
            func solve(_ c0: Double, _ c1: Double, _ c2: Double, column: Int) -> Double {
                var m = [[n, sumX, sumY], [sumX, sumXX, sumXY], [sumY, sumXY, sumYY]]
                m[0][column] = c0; m[1][column] = c1; m[2][column] = c2
                let value = m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
                    - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
                    + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
                return value / determinant
            }
            let fittedBase = solve(sumT, sumXT, sumYT, column: 0)
            let fittedPerX = solve(sumT, sumXT, sumYT, column: 1)
            let fittedPerY = solve(sumT, sumXT, sumYT, column: 2)

            let spread = abs(fittedPerX) + abs(fittedPerY)
            guard spread >= globalContrast * 0.25 else {
                base = flat; perX = 0; perY = 0
                return
            }
            base = fittedBase; perX = fittedPerX; perY = fittedPerY
        }

        /// Clamped well inside the observed range: a plane fitted to a handful of tiles must never
        /// extrapolate past the point where everything, or nothing, is material.
        func callAsFunction(_ x: Double, _ y: Double) -> Double {
            if perX == 0 && perY == 0 { return base }
            let value = base + perX * (x / width) + perY * (y / height)
            let lowest = minimum + contrast * 0.2, highest = maximum - contrast * 0.2
            return value < lowest ? lowest : value > highest ? highest : value
        }
    }

    /// `achromatic` is the mean of the three channels, right for materials that differ in brightness.
    /// `chromatic` is green against magenta on the same 0...255 scale, for pairs that differ in hue.
    private enum MaterialAxis {
        case achromatic
        case chromatic
    }

    /// A view of RGBA pixels. `brightness` runs hundreds of thousands of times a frame, also in an app built
    /// without optimisation, where every closure, iterator and generic call costs: hence the plain pointer and
    /// the `while` loops here and in `ContourQuads`.
    private struct Raster {
        /// Keeps the memory alive; whoever calls the sampler holds the raster until it returns.
        private let owner: AnyObject
        private let base: UnsafePointer<UInt8>
        let width: Int
        let height: Int
        let bytesPerRow: Int
        /// Defaulted, so every existing construction site keeps the projection it always had.
        var axis: MaterialAxis = .achromatic

        init?(data: CFData, width: Int, height: Int, bytesPerRow: Int) {
            guard width > 0, height > 0, bytesPerRow >= width * 4, let base = CFDataGetBytePtr(data),
                  CFDataGetLength(data) >= (height - 1) * bytesPerRow + width * 4 else { return nil }
            self.init(owner: data, base: base, width: width, height: height, bytesPerRow: bytesPerRow, axis: .achromatic)
        }

        private init(owner: AnyObject, base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int, axis: MaterialAxis) {
            self.owner = owner
            self.base = base
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow
            self.axis = axis
        }

        /// Puts the chromatic projection where a brightness separation of comparable quality would
        /// sit on the same scale, rather than leaving it clustered around zero where a gate written
        /// for brightness would reject it. Not a detection-strength knob.
        private static let chromaticBase = 128.0
        private static let chromaticGain = 3.0

        /// The same bytes, read as though material meant something else. No copy: the projection is
        /// applied per sample, and a raster is only ever re-viewed after its own axis found nothing.
        func on(_ axis: MaterialAxis) -> Raster {
            Raster(owner: owner, base: base, width: width, height: height, bytesPerRow: bytesPerRow, axis: axis)
        }

        /// `CGImage` byte rows are top-down; perspective-correction output is sampled in that
        /// same visual coordinate system so protocol row zero is its top row.
        func brightness(x: Double, y: Double, span: Double, minimumHalf: Int = 1) -> Double {
            let wanted = Int(span / 2)
            let half = wanted > minimumHalf ? wanted : minimumHalf
            let roundedX = Int(x.rounded()), roundedY = Int(y.rounded())
            let centerX = roundedX < 0 ? 0 : roundedX > width - 1 ? width - 1 : roundedX
            let centerY = roundedY < 0 ? 0 : roundedY > height - 1 ? height - 1 : roundedY
            let left = centerX > half ? centerX - half : 0
            let right = centerX + half < width ? centerX + half : width - 1
            let bottom = centerY + half < height ? centerY + half : height - 1
            var row = centerY > half ? centerY - half : 0
            let samples = (right - left + 1) * (bottom - row + 1)
            var total = 0
            if axis == .achromatic {
                // Deliberately integer and deliberately unchanged: a frame that decodes today must
                // decode to the same bits, down to the last rounding, after this axis existed.
                while row <= bottom {
                    var pixel = base + (row * bytesPerRow + left * 4)
                    let end = pixel + (right - left) * 4
                    while pixel <= end {
                        total += Int(pixel[0]) + Int(pixel[1]) + Int(pixel[2])
                        pixel += 4
                    }
                    row += 1
                }
                return Double(total) / Double(samples * 3)
            }
            while row <= bottom {
                var pixel = base + (row * bytesPerRow + left * 4)
                let end = pixel + (right - left) * 4
                while pixel <= end {
                    total += 2 * Int(pixel[1]) - Int(pixel[0]) - Int(pixel[2])
                    pixel += 4
                }
                row += 1
            }
            return (Self.chromaticBase * Double(samples) + Self.chromaticGain / 2 * Double(total)) / Double(samples)
        }

        /// A part of the same pixels. No copy, and the same projection: a crop that disagreed with its
        /// parent about what material means would measure one code by two definitions.
        func cropped(to rect: CGRect) -> Raster? {
            let crop = rect.integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard !crop.isNull,
                  let x = Int(exactly: crop.minX),
                  let y = Int(exactly: crop.minY),
                  let cropWidth = Int(exactly: crop.width),
                  let cropHeight = Int(exactly: crop.height),
                  cropWidth >= 8,
                  cropHeight >= 8 else { return nil }
            return Raster(
                owner: owner, base: base + (y * bytesPerRow + x * 4),
                width: cropWidth, height: cropHeight, bytesPerRow: bytesPerRow, axis: axis
            )
        }
    }

    private func imageData(from image: CIImage) -> Raster? {
        let extent = image.extent.integral
        guard extent.width >= 8, extent.height >= 8,
              let cgImage = context.createCGImage(image, from: extent, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB()),
              let provider = cgImage.dataProvider,
              let data = provider.data else {
            return nil
        }
        return Raster(
            data: data,
            width: cgImage.width,
            height: cgImage.height,
            bytesPerRow: cgImage.bytesPerRow
        )
    }
}
