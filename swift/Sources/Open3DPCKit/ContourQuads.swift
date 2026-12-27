// Copyright 2026 Roman Simonov. Licensed under the Apache License, Version 2.0.

import CoreGraphics
import Foundation

/// Finds the quadrilaterals a code could be, without a vision framework: the same search as
/// `ContourQuads.kt`, with the same constants.
///
/// A code's frame is one closed loop, so it is one connected region under a local threshold, whichever
/// way round its colours are. Each region's silhouette is reduced to its convex hull, which a notch or
/// the marker cannot dent; the hull to four sides; each side to a line fitted through the silhouette
/// away from the corners, because a printed corner is round and its line is not. A proposal is only a
/// neighbourhood: every later stage of the decoder checks what it is given.
///
/// Vision's rectangle sits 0.2 to 0.4 modules outside the frame of a small code, where the corner-step
/// check looks at the margin and refuses the code; these lie on the frame.
///
/// Points are pixels, origin at the top left. Not thread-safe: the buffers are kept between frames.
final class ContourQuads {
    private let minimumSize: Double
    private let maximumObservations: Int
    private let quadratureTolerance: Double
    private let radiusDivisor: Int
    private let globalPass: Bool
    private let minimumAspect = 0.08
    private let workSide = 480
    private let thresholdOffset = 4
    private let maximumRegions = 96

    // Plain memory and `while` loops: these passes go over every pixel several times a frame, and an app's
    // debug build compiles the package without optimisation, where arrays, ranges and closures cost most.
    private var capacity = 0, integralCapacity = 0
    private var gray = UnsafeMutablePointer<UInt8>.allocate(capacity: 0)
    /// 0 background of the mask, 1 darker than its neighbourhood, 2 lighter.
    private var labels = UnsafeMutablePointer<UInt8>.allocate(capacity: 0)
    private var parents = UnsafeMutablePointer<Int32>.allocate(capacity: 0)
    private var boxes = UnsafeMutablePointer<Int32>.allocate(capacity: 0)
    private var slots = UnsafeMutablePointer<Int32>.allocate(capacity: 0)
    private var integral = UnsafeMutablePointer<Int32>.allocate(capacity: 0)

    deinit {
        gray.deallocate(); labels.deallocate(); parents.deallocate(); boxes.deallocate(); slots.deallocate(); integral.deallocate()
    }

    private init(
        minimumSize: Double, maximumObservations: Int, quadratureTolerance: Double, radiusDivisor: Int, globalPass: Bool
    ) {
        self.minimumSize = minimumSize
        self.maximumObservations = maximumObservations
        self.quadratureTolerance = quadratureTolerance
        self.radiusDivisor = radiusDivisor
        self.globalPass = globalPass
    }

    /// The window of the coarse pass is small because a code is small in a frame; in a wide crop the
    /// code fills it, and there the two materials are also the two populations of the whole crop.
    static func coarse() -> ContourQuads {
        .init(minimumSize: 0.045, maximumObservations: 48, quadratureTolerance: 35, radiusDivisor: 20, globalPass: false)
    }
    static func second() -> ContourQuads {
        .init(minimumSize: 0.06, maximumObservations: 5, quadratureTolerance: 18, radiusDivisor: 9, globalPass: true)
    }

    /// - Parameters:
    ///   - luma: full or video range luma, top row first.
    ///   - region: the part to search, in pixels.
    /// - Returns: quadrilaterals, best first; each clockwise on screen from the corner nearest the top left.
    func proposals(
        luma: UnsafePointer<UInt8>, width frameWidth: Int, height frameHeight: Int, bytesPerRow: Int, region: CGRect
    ) -> [[CGPoint]] {
        let left = max(Int(region.minX.rounded(.down)), 0), top = max(Int(region.minY.rounded(.down)), 0)
        let right = min(Int(region.maxX.rounded(.up)), frameWidth), bottom = min(Int(region.maxY.rounded(.up)), frameHeight)
        guard right - left >= 16, bottom - top >= 16 else { return [] }
        let factor = max(1, min(right - left, bottom - top) / workSide)
        let width = (right - left) / factor, height = (bottom - top) / factor
        reserve(width, height)
        downscale(luma + top * bytesPerRow + left, bytesPerRow, factor, width, height)

        let minimumSide = max(Int((Double(min(width, height)) * minimumSize).rounded(.down)), 6)
        var found: [(corners: [CGPoint], score: Double)] = []
        threshold(width, height)
        found += regions(width, height, minimumSide).compactMap { quad($0, width, height) }
        if globalPass {
            globalThreshold(width * height)
            found += regions(width, height, minimumSide).compactMap { quad($0, width, height) }
        }
        var kept: [[CGPoint]] = []
        for (corners, _) in found.sorted(by: { $0.score > $1.score }) {
            if kept.count == maximumObservations { break }
            if !kept.contains(where: { Self.same($0, corners) }) { kept.append(corners) }
        }
        let scale = CGFloat(factor)
        return kept.map { corners in
            corners.map {
                CGPoint(x: ($0.x + 0.5) * scale - 0.5 + CGFloat(left), y: ($0.y + 0.5) * scale - 0.5 + CGFloat(top))
            }
        }
    }

    private func reserve(_ width: Int, _ height: Int) {
        func grown<T: BinaryInteger>(_ old: UnsafeMutablePointer<T>, _ count: Int) -> UnsafeMutablePointer<T> {
            old.deallocate()
            let new = UnsafeMutablePointer<T>.allocate(capacity: count)
            new.initialize(repeating: 0, count: count)
            return new
        }
        let size = width * height
        if capacity < size {
            capacity = size
            gray = grown(gray, size); labels = grown(labels, size)
            parents = grown(parents, size); slots = grown(slots, size); boxes = grown(boxes, size * 4)
        }
        if integralCapacity < (width + 1) * (height + 1) {
            integralCapacity = (width + 1) * (height + 1)
            integral = grown(integral, integralCapacity)
        }
    }

    private func downscale(_ luma: UnsafePointer<UInt8>, _ bytesPerRow: Int, _ factor: Int, _ width: Int, _ height: Int) {
        var y = 0, out = gray
        if factor == 1 {
            while y < height { memcpy(gray + y * width, luma + y * bytesPerRow, width); y += 1 }
            return
        }
        if factor == 2 {
            while y < height {
                var upper = luma + 2 * y * bytesPerRow, x = 0
                while x < width {
                    let total = Int(upper[0]) + Int(upper[1]) + Int(upper[bytesPerRow]) + Int(upper[bytesPerRow + 1])
                    out[x] = UInt8(truncatingIfNeeded: total >> 2)
                    upper += 2
                    x += 1
                }
                out += width
                y += 1
            }
            return
        }
        let area = factor * factor, nextRow = bytesPerRow - factor
        while y < height {
            var block = luma + y * factor * bytesPerRow, x = 0
            while x < width {
                var total = 0, pixel = block, row = 0
                while row < factor {
                    var column = 0
                    while column < factor { total += Int(pixel.pointee); pixel += 1; column += 1 }
                    pixel += nextRow
                    row += 1
                }
                out.pointee = UInt8(truncatingIfNeeded: total / area)
                out += 1
                block += factor
                x += 1
            }
            y += 1
        }
    }

    private func threshold(_ width: Int, _ height: Int) {
        let stride = width + 1, radius = max(7, min(width, height) / radiusDivisor), offset = thresholdOffset
        let gray = gray, labels = labels, integral = integral
        // The buffer is reused at other widths: its zero row and column have to be zero again.
        var x = 0, y = 0
        while x <= width { integral[x] = 0; x += 1 }
        while y < height {
            let above = integral + y * stride, current = above + stride, source = gray + y * width
            var row: Int32 = 0
            current[0] = 0
            x = 0
            while x < width {
                row &+= Int32(source[x])
                current[x + 1] = above[x + 1] &+ row
                x += 1
            }
            y += 1
        }
        y = 0
        while y < height {
            let y0 = y > radius ? y - radius : 0, y1 = y + radius + 1 < height ? y + radius + 1 : height
            let upper = integral + y0 * stride, lower = integral + y1 * stride
            let source = gray + y * width, target = labels + y * width
            x = 0
            while x < width {
                let x0 = x > radius ? x - radius : 0, x1 = x + radius + 1 < width ? x + radius + 1 : width
                let sum = Int(lower[x1] &- upper[x1] &- lower[x0] &+ upper[x0])
                let area = (x1 - x0) * (y1 - y0), value = Int(source[x]) * area
                target[x] = value < sum - offset * area ? 1 : value > sum + offset * area ? 2 : 0
                x += 1
            }
            y += 1
        }
    }

    /// Otsu over the crop: on a code that fills it, the two materials are the two populations.
    private func globalThreshold(_ count: Int) {
        let gray = gray, labels = labels
        var histogram = [Int](repeating: 0, count: 256)
        histogram.withUnsafeMutableBufferPointer { buffer in
            let histogram = buffer.baseAddress!
            var index = 0
            while index < count { histogram[Int(gray[index])] += 1; index += 1 }
        }
        let total = histogram.indices.reduce(0.0) { $0 + Double($1 * histogram[$1]) }
        var below = 0, sumBelow = 0.0, best = 0.0, split = 128
        for level in 0..<256 {
            below += histogram[level]
            if below == 0 || below == count { continue }
            sumBelow += Double(level * histogram[level])
            let difference = sumBelow / Double(below) - (total - sumBelow) / Double(count - below)
            let between = Double(below) * Double(count - below) * difference * difference
            if between > best { best = between; split = level }
        }
        var index = 0
        while index < count { labels[index] = Int(gray[index]) <= split ? 1 : 2; index += 1 }
    }

    /// One region's silhouette: the first and last pixel of every row and column of its box.
    private struct Region {
        let minX: Int, minY: Int
        var rowFirst: [Int32], rowLast: [Int32], columnFirst: [Int32], columnLast: [Int32]
    }

    /// Union-find, 8-connected: a thin frame on a slant touches itself only at corners. One pass joins,
    /// one measures every root's box, one fills the silhouettes of the regions worth a look.
    private func regions(_ width: Int, _ height: Int, _ minimumSide: Int) -> [Region] {
        let labels = labels, parents = parents, boxes = boxes, slots = slots
        @inline(__always) func find(_ index: Int) -> Int {
            var node = index, parent = Int(parents[node])
            while parent != node {
                let above = parents[parent]
                parents[node] = above
                node = Int(above)
                parent = Int(parents[node])
            }
            return node
        }
        var index = 0, x = 0, y = 0
        while y < height {
            index = y * width - 1
            x = -1
            while x < width - 1 {
                x += 1; index += 1
                let mask = labels[index]
                parents[index] = Int32(truncatingIfNeeded: index)
                if mask == 0 { continue }
                // Whichever neighbour matches, what it touches was joined when it was visited.
                if y > 0, labels[index - width] == mask {
                    parents[index] = Int32(truncatingIfNeeded: find(index - width))
                    continue
                }
                let west = x > 0 && labels[index - 1] == mask
                let northEast = y > 0 && x < width - 1 && labels[index - width + 1] == mask
                let northWest = !west && y > 0 && x > 0 && labels[index - width - 1] == mask
                if west { parents[index] = Int32(truncatingIfNeeded: find(index - 1)) }
                else if northWest { parents[index] = Int32(truncatingIfNeeded: find(index - width - 1)) }
                guard northEast else { continue }
                if west || northWest {
                    let a = find(index), b = find(index - width + 1)
                    if a < b { parents[b] = Int32(truncatingIfNeeded: a) } else if b < a { parents[a] = Int32(truncatingIfNeeded: b) }
                } else {
                    parents[index] = Int32(truncatingIfNeeded: find(index - width + 1))
                }
            }
            y += 1
        }
        var roots: [Int] = []
        index = 0; y = 0
        while y < height {
            let row = Int32(truncatingIfNeeded: y)
            x = 0
            while x < width {
                if labels[index] != 0 {
                    let root = find(index), box = boxes + root * 4, column = Int32(truncatingIfNeeded: x)
                    if root == index {
                        box[0] = column; box[1] = row; box[2] = column; box[3] = row
                        roots.append(root)
                    } else {
                        if column < box[0] { box[0] = column }
                        if column > box[2] { box[2] = column }
                        box[3] = row
                    }
                }
                slots[index] = -1
                x += 1; index += 1
            }
            y += 1
        }
        var kept: [(root: Int, width: Int, height: Int)] = []
        for root in roots {
            let box = boxes + root * 4
            let w = Int(box[2] - box[0]) + 1, h = Int(box[3] - box[1]) + 1
            if w < minimumSide && h < minimumSide { continue }
            if w >= 3, h >= 3, !(w >= width - 1 && h >= height - 1) { kept.append((root, w, h)) }
        }
        // Ties keep scan order, as the Kotlin reader's stable sort does.
        kept.sort {
            let a = $0.width * $0.height, b = $1.width * $1.height
            return a != b ? a > b : $0.root < $1.root
        }
        kept = Array(kept.prefix(maximumRegions))

        // The silhouettes of all regions in one block: a region's four lists, then the next region's.
        let length = kept.reduce(0) { $0 + 2 * ($1.width + $1.height) }
        let edges = UnsafeMutablePointer<Int32>.allocate(capacity: length)
        edges.initialize(repeating: -1, count: length)
        defer { edges.deallocate() }
        let starts = UnsafeMutablePointer<Int>.allocate(capacity: kept.count * 5)
        defer { starts.deallocate() }
        var start = 0
        for (slot, item) in kept.enumerated() {
            let entry = starts + slot * 5
            entry[0] = start
            entry[1] = Int(boxes[item.root * 4]); entry[2] = Int(boxes[item.root * 4 + 1])
            entry[3] = item.width; entry[4] = item.height
            slots[item.root] = Int32(slot)
            start += 2 * (item.width + item.height)
        }
        index = 0; y = 0
        while y < height && !kept.isEmpty {
            x = 0
            while x < width {
                if labels[index] != 0 {
                    let slot = Int(slots[find(index)])
                    if slot >= 0 {
                        let entry = starts + slot * 5
                        let rows = edges + entry[0], rowCount = entry[4], columnCount = entry[3]
                        let row = y - entry[2], column = x - entry[1]
                        let columns = rows + 2 * rowCount
                        if rows[row] < 0 { rows[row] = Int32(truncatingIfNeeded: x) }
                        rows[rowCount + row] = Int32(truncatingIfNeeded: x)
                        if columns[column] < 0 { columns[column] = Int32(truncatingIfNeeded: y) }
                        columns[columnCount + column] = Int32(truncatingIfNeeded: y)
                    }
                }
                x += 1; index += 1
            }
            y += 1
        }
        return kept.indices.map { slot in
            let entry = starts + slot * 5, rows = edges + entry[0], columns = rows + 2 * entry[4]
            func list(_ from: UnsafeMutablePointer<Int32>, _ count: Int) -> [Int32] { Array(UnsafeBufferPointer(start: from, count: count)) }
            return Region(
                minX: entry[1], minY: entry[2],
                rowFirst: list(rows, entry[4]), rowLast: list(rows + entry[4], entry[4]),
                columnFirst: list(columns, entry[3]), columnLast: list(columns + entry[3], entry[3])
            )
        }
    }

    private func quad(_ region: Region, _ width: Int, _ height: Int) -> (corners: [CGPoint], score: Double)? {
        var outline: [CGPoint] = []
        outline.reserveCapacity((region.rowFirst.count + region.columnFirst.count) * 2)
        for row in region.rowFirst.indices where region.rowFirst[row] >= 0 {
            outline.append(CGPoint(x: Int(region.rowFirst[row]), y: row + region.minY))
            outline.append(CGPoint(x: Int(region.rowLast[row]), y: row + region.minY))
        }
        let hull = Self.convexHull(outline)
        guard hull.count >= 4 else { return nil }
        for column in region.columnFirst.indices where region.columnFirst[column] >= 0 {
            outline.append(CGPoint(x: column + region.minX, y: Int(region.columnFirst[column])))
            outline.append(CGPoint(x: column + region.minX, y: Int(region.columnLast[column])))
        }
        guard let corners = Self.fittedSides(outline, Self.fourSides(hull)) else { return nil }
        let hullArea = Self.area(hull), quadArea = Self.area(corners)
        guard quadArea > 0 else { return nil }
        let fill = min(quadArea, hullArea) / max(quadArea, hullArea)
        guard fill >= 0.82 else { return nil }
        let sides = (0..<4).map { Self.distance(corners[$0], corners[($0 + 1) % 4]) }
        let shortest = sides.min()!, longest = sides.max()!
        guard shortest >= Double(min(width, height)) * minimumSize, shortest / longest >= minimumAspect else { return nil }
        let horizontal = (sides[0] + sides[2]) / 2, vertical = (sides[1] + sides[3]) / 2
        guard min(horizontal, vertical) / max(horizontal, vertical) >= minimumAspect else { return nil }
        let worst = (0..<4).map { abs(Self.angle(corners[($0 + 3) % 4], corners[$0], corners[($0 + 1) % 4]) - 90) }.max()!
        guard worst <= quadratureTolerance,
              corners.allSatisfy({ $0.x >= -2 && $0.y >= -2 && $0.x <= CGFloat(width + 1) && $0.y <= CGFloat(height + 1) })
        else { return nil }
        return (Self.topLeftFirst(corners), fill * (1 - worst / 180) * quadArea)
    }

    // MARK: Plane geometry

    static func distance(_ a: CGPoint, _ b: CGPoint) -> Double { Double(hypot(a.x - b.x, a.y - b.y)) }

    private static func same(_ a: [CGPoint], _ b: [CGPoint]) -> Bool {
        let tolerance = min(distance(a[0], a[1]), distance(a[1], a[2])) * 0.04
        return (0..<4).allSatisfy { distance(a[$0], b[$0]) <= tolerance }
    }

    private static func cross(_ o: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        Double((a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x))
    }

    private static func area(_ polygon: [CGPoint]) -> Double {
        var total = 0.0
        for index in polygon.indices {
            let a = polygon[index], b = polygon[(index + 1) % polygon.count]
            total += Double(a.x * b.y - b.x * a.y)
        }
        return abs(total) / 2
    }

    private static func angle(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint) -> Double {
        let dot = Double((a.x - b.x) * (c.x - b.x) + (a.y - b.y) * (c.y - b.y))
        return acos(min(1, max(-1, dot / (distance(a, b) * distance(c, b))))) * 180 / .pi
    }

    /// Andrew's chain. The points arrive sorted by row, then column.
    private static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 1 else { return [] }
        return points.withUnsafeBufferPointer { buffer in
            let points = buffer.baseAddress!, total = buffer.count
            let hull = UnsafeMutablePointer<CGPoint>.allocate(capacity: 2 * total)
            defer { hull.deallocate() }
            var count = 0, index = 0
            while index < total {
                while count >= 2, cross(hull[count - 2], hull[count - 1], points[index]) <= 0 { count -= 1 }
                hull[count] = points[index]
                count += 1; index += 1
            }
            let lower = count + 1
            index = total - 2
            while index >= 0 {
                while count >= lower, cross(hull[count - 2], hull[count - 1], points[index]) <= 0 { count -= 1 }
                hull[count] = points[index]
                count += 1; index -= 1
            }
            return Array(UnsafeBufferPointer(start: hull, count: count - 1))
        }
    }

    /// Four sides of a convex polygon: the vertex that costs the least area goes first, and it is
    /// replaced by where its neighbouring edges would meet, so a cut corner is grown back rather than
    /// chopped off further.
    private static func fourSides(_ hull: [CGPoint]) -> [CGPoint] {
        var polygon = hull
        while polygon.count > 4 {
            let count = polygon.count
            var best: (index: Int, cost: Double, point: CGPoint)?
            for index in 0..<count {
                let a = polygon[index], b = polygon[(index + 1) % count]
                guard let meet = intersection(polygon[(index + count - 1) % count], a, b, polygon[(index + 2) % count]) else { continue }
                let cost = abs(cross(a, meet, b))
                if cost < best?.cost ?? .infinity { best = (index, cost, meet) }
            }
            guard let best else { return Array(polygon.prefix(4)) }
            polygon[best.index] = best.point
            polygon.remove(at: (best.index + 1) % count)
        }
        return polygon
    }

    private static func intersection(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> CGPoint? {
        let ux = b.x - a.x, uy = b.y - a.y, vx = d.x - c.x, vy = d.y - c.y
        let denominator = ux * vy - uy * vx
        guard abs(denominator) >= 1e-6 else { return nil }
        let t = ((c.x - a.x) * vy - (c.y - a.y) * vx) / denominator
        return CGPoint(x: a.x + ux * t, y: a.y + uy * t)
    }

    /// Each side refitted through the outline points beside its middle; the corners are where they meet.
    private static func fittedSides(_ outline: [CGPoint], _ quad: [CGPoint]) -> [CGPoint]? {
        guard quad.count == 4 else { return nil }
        let lines = (0..<4).map { index -> (CGPoint, CGPoint) in
            var line = (quad[index], quad[(index + 1) % 4])
            for tolerance in [3.0, 1.5] {
                guard let fit = fitLine(outline, line.0, line.1, tolerance) else { break }
                line = fit
            }
            return line
        }
        let corners = (0..<4).compactMap { index -> CGPoint? in
            let before = lines[(index + 3) % 4], after = lines[index]
            return intersection(before.0, before.1, after.0, after.1)
        }
        return corners.count == 4 ? corners : nil
    }

    private static func fitLine(_ outline: [CGPoint], _ a: CGPoint, _ b: CGPoint, _ tolerance: Double) -> (CGPoint, CGPoint)? {
        let length = distance(a, b)
        guard length >= 3 else { return nil }
        let ux = Double(b.x - a.x) / length, uy = Double(b.y - a.y) / length
        var count = 0.0, sumX = 0.0, sumY = 0.0, xx = 0.0, xy = 0.0, yy = 0.0
        let ax = Double(a.x), ay = Double(a.y), first = 0.12 * length, last = 0.88 * length
        outline.withUnsafeBufferPointer { buffer in
            guard var point = buffer.baseAddress else { return }
            let end = point + buffer.count
            while point < end {
                let x = Double(point.pointee.x), y = Double(point.pointee.y), dx = x - ax, dy = y - ay
                point += 1
                let along = dx * ux + dy * uy, off = dy * ux - dx * uy
                if along < first || along > last || off > tolerance || off < -tolerance { continue }
                count += 1; sumX += x; sumY += y; xx += x * x; xy += x * y; yy += y * y
            }
        }
        guard count >= 4 else { return nil }
        let meanX = sumX / count, meanY = sumY / count
        // The principal axis of the scatter: total least squares, so a near-vertical side is not special.
        let theta = 0.5 * atan2(2 * (xy / count - meanX * meanY), xx / count - meanX * meanX - (yy / count - meanY * meanY))
        let dirX = cos(theta), dirY = sin(theta), signed = dirX * ux + dirY * uy >= 0 ? length : -length
        return (CGPoint(x: meanX, y: meanY), CGPoint(x: meanX + dirX * signed, y: meanY + dirY * signed))
    }

    private static func topLeftFirst(_ corners: [CGPoint]) -> [CGPoint] {
        let centreX = corners.reduce(0) { $0 + $1.x } / 4, centreY = corners.reduce(0) { $0 + $1.y } / 4
        let clockwise = corners.sorted { atan2($0.y - centreY, $0.x - centreX) < atan2($1.y - centreY, $1.x - centreX) }
        let start = (0..<4).min { clockwise[$0].x + clockwise[$0].y < clockwise[$1].x + clockwise[$1].y }!
        return (0..<4).map { clockwise[(start + $0) % 4] }
    }
}
