/// Looks up edits by position in the text between two stages, in logarithmic time.
///
/// `ranges` must be in text order and must not overlap; `lengthChanges` says how much longer each edit makes
/// the text.
struct EditOffsets {
    private let ranges: [UTF16Range]
    /// Sum of the length changes of the first `n` edits.
    private let accumulated: [Int]

    init(ranges: [UTF16Range], lengthChanges: [Int]) {
        self.ranges = ranges
        var sums = [0]
        sums.reserveCapacity(lengthChanges.count + 1)
        for change in lengthChanges {
            sums.append(sums[sums.count - 1] + change)
        }
        self.accumulated = sums
    }

    /// Total length change of every edit that ends at or before `position`.
    func lengthChange(before position: Int) -> Int {
        accumulated[ranges.partitionIndex { $0.upperBound > position }]
    }

    /// Index of the first edit that shares at least one code unit with `range`.
    func firstIndex(overlapping range: UTF16Range) -> Int? {
        let index = ranges.partitionIndex { $0.upperBound > range.location }
        return index < ranges.count && ranges[index].location < range.upperBound ? index : nil
    }
}

extension Array {
    /// Index of the first element satisfying `predicate`, which must be false and then true along the array.
    func partitionIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let middle = (low + high) / 2
            if predicate(self[middle]) {
                high = middle
            } else {
                low = middle + 1
            }
        }
        return low
    }
}
