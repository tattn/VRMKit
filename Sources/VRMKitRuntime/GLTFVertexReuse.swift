import SIMDCompat

/// Reorders the triangles of a primitive so that the ones sharing a vertex are drawn close together.
///
/// A GPU keeps the last few vertices it transformed, and transforms one again when a triangle
/// comes back to it later. Some exporters list the triangles so that every vertex is transformed
/// three times or more, in each pass that draws the mesh.
package enum GLTFVertexReuse {
    /// Triangles whose vertices are numbered in the order they are first drawn, which some GPUs
    /// need to reuse them: they transform vertices in groups of consecutive numbers.
    package struct Order {
        /// The triangles, renumbered to ``vertices``.
        package let indices: [UInt32]
        /// The vertex each vertex was before. The ones no triangle draws are left out.
        package let vertices: [UInt32]

        /// - Precondition: every index is below `vertexCount`.
        package init(renumbering indices: [UInt32], vertexCount: Int) {
            var renumbered = [UInt32](repeating: .max, count: vertexCount)
            var vertices: [UInt32] = []
            vertices.reserveCapacity(vertexCount)
            self.indices = indices.map { index in
                if renumbered[Int(index)] == .max {
                    renumbered[Int(index)] = UInt32(vertices.count)
                    vertices.append(index)
                }
                return renumbered[Int(index)]
            }
            self.vertices = vertices
        }
    }

    /// The transformed vertices an ordering counts on being kept, which GPUs of every vendor hold.
    private static let cacheSize = 16
    /// The transforms per vertex above which the triangles are reordered. An ordered mesh
    /// takes about 1.1, and one a little above it draws no faster for the time the ordering takes.
    private static let acceptedTransformsPerVertex: Float = 1.5

    /// The triangles `indices` lists over `positions` in an order that transforms fewer vertices.
    /// Nil when they are to be drawn as listed: where the order is good enough already, and where
    /// two triangles cover the same three points, of which the depth test shows the one drawn first.
    ///
    /// - Precondition: every index is within `positions`.
    package static func reordered(_ indices: [UInt32], positions: [SIMD3<Float>]) -> Order? {
        let accepted = Int(Float(positions.count) * acceptedTransformsPerVertex)
        guard transformCount(of: indices, vertexCount: positions.count) > accepted,
              !hasCoincidentTriangles(indices, positions: positions) else { return nil }
        return Order(renumbering: fanned(indices, vertexCount: positions.count), vertexCount: positions.count)
    }

    /// The vertices a GPU transforms to draw `indices` when it keeps the last ``cacheSize`` of them.
    package static func transformCount(of indices: [UInt32], vertexCount: Int) -> Int {
        var transformedAt = [Int](repeating: -cacheSize, count: vertexCount)
        var count = 0
        for index in indices where count - transformedAt[Int(index)] >= cacheSize {
            transformedAt[Int(index)] = count
            count += 1
        }
        return count
    }

    private static func hasCoincidentTriangles(_ indices: [UInt32], positions: [SIMD3<Float>]) -> Bool {
        let points = positions.map(hash)
        // An open addressing table at most half full, which takes a fraction of the time a Set does.
        let slotBits = Int.bitWidth - (indices.count / 3 * 2).leadingZeroBitCount
        var slots = [UInt64](repeating: 0, count: 1 << slotBits)
        for corner in stride(from: 0, to: indices.count, by: 3) {
            let (a, b, c) = (points[Int(indices[corner])], points[Int(indices[corner + 1])], points[Int(indices[corner + 2])])
            // A triangle collapsed to a line or a point covers nothing.
            guard a != b, b != c, c != a else { continue }
            // The sum is the same whichever corner a triangle starts at and whichever way it winds.
            // Zero marks an empty slot.
            let triangle = max(1, a &+ b &+ c)
            var slot = Int((triangle &* hashMultiplier) >> UInt64(UInt64.bitWidth - slotBits))
            while slots[slot] != 0 {
                if slots[slot] == triangle { return true }
                slot = (slot + 1) & (slots.count - 1)
            }
            slots[slot] = triangle
        }
        return false
    }

    private static let hashMultiplier: UInt64 = 0x9E37_79B9_7F4A_7C15

    private static func hash(_ position: SIMD3<Float>) -> UInt64 {
        var hash: UInt64 = 0
        for axis in 0..<3 {
            // Adding zero turns a negative zero positive, which is the same point.
            hash = (hash ^ UInt64((position[axis] + 0).bitPattern)) &* hashMultiplier
            hash ^= hash >> 32
        }
        return hash
    }

    /// The triangles as fans around one vertex after another, each the one kept the longest among
    /// those that can still be fanned out before they are dropped (Sander, Nehab and Barczak,
    /// "Fast Triangle Reordering for Vertex Locality and Reduced Overdraw").
    private static func fanned(_ indices: [UInt32], vertexCount: Int) -> [UInt32] {
        var remaining = [Int](repeating: 0, count: vertexCount)
        for index in indices {
            remaining[Int(index)] += 1
        }
        // The corners at each vertex, from `firstCorner[vertex]` to the next vertex's.
        var firstCorner = [0]
        firstCorner.reserveCapacity(vertexCount + 1)
        for count in remaining {
            firstCorner.append(firstCorner[firstCorner.count - 1] + count)
        }
        var corners = [Int](repeating: 0, count: indices.count)
        var next = firstCorner
        for (corner, index) in indices.enumerated() {
            corners[next[Int(index)]] = corner
            next[Int(index)] += 1
        }

        var ordered: [UInt32] = []
        ordered.reserveCapacity(indices.count)
        var isDrawn = [Bool](repeating: false, count: indices.count / 3)
        var transformedAt = [Int](repeating: -cacheSize, count: vertexCount)
        var transformCount = 0
        var unvisited = 0
        var center = Int(indices[0])
        while true {
            let fanStart = ordered.count
            for corner in corners[firstCorner[center]..<firstCorner[center + 1]] where !isDrawn[corner / 3] {
                let triangle = corner / 3
                isDrawn[triangle] = true
                for index in indices[triangle * 3..<triangle * 3 + 3] {
                    ordered.append(index)
                    remaining[Int(index)] -= 1
                    if transformCount - transformedAt[Int(index)] >= cacheSize {
                        transformedAt[Int(index)] = transformCount
                        transformCount += 1
                    }
                }
            }

            var best: (vertex: Int, age: Int)?
            for index in ordered[fanStart...] where remaining[Int(index)] > 0 {
                let age = transformCount - transformedAt[Int(index)]
                // Each triangle left brings in up to two vertices.
                let isKept = age + 2 * remaining[Int(index)] <= cacheSize
                if best.map({ (isKept ? age : 0) > $0.age }) ?? true {
                    best = (Int(index), isKept ? age : 0)
                }
            }
            if let best {
                center = best.vertex
                continue
            }
            // The fan is a dead end: go back to the vertex drawn last that has triangles left, and
            // from there to the first of the primitive.
            if let recent = ordered[max(0, ordered.count - 3 * cacheSize)...].last(where: { remaining[Int($0)] > 0 }) {
                center = Int(recent)
                continue
            }
            while unvisited < vertexCount, remaining[unvisited] == 0 {
                unvisited += 1
            }
            guard unvisited < vertexCount else { return ordered }
            center = unvisited
        }
    }
}
