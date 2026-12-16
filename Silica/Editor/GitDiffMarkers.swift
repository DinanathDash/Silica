import AppKit

/// Line-level git diff classification shared between the editor gutter ruler and the minimap.
enum GitDiffLineKind: Equatable, Sendable {
    case added
    case modified
    case deleted

    var gutterColor: NSColor {
        switch self {
        case .added: Self.addedColor
        case .modified: Self.modifiedColor
        case .deleted: Self.deletedColor
        }
    }

    private static let addedColor = NSColor(red: 0.16, green: 0.65, blue: 0.27, alpha: 1.0)
    private static let modifiedColor = NSColor(red: 0.13, green: 0.47, blue: 0.83, alpha: 1.0)
    private static let deletedColor = NSColor(red: 0.84, green: 0.23, blue: 0.29, alpha: 1.0)
}

/// Vertically contiguous range of minimap rows sharing the same git diff kind.
struct GitDiffMinimapRun: Equatable, Sendable {
    let kind: GitDiffLineKind
    /// 0-based minimap row index where the run starts.
    let startRow: Int
    let rowCount: Int
}

enum GitDiffMinimapLayout {
    /// Merges adjacent visible rows (`0`-based) of identical diff kinds into single bars.
    static func runs(
        markers: [Int: GitDiffLineKind],
        visibleRows: ClosedRange<Int>
    ) -> [GitDiffMinimapRun] {
        guard !markers.isEmpty else { return [] }
        var result: [GitDiffMinimapRun] = []
        var activeKind: GitDiffLineKind?
        var runStart = 0
        var runCount = 0

        for row in visibleRows {
            let kind = markers[row + 1]
            if let kind, kind == activeKind {
                runCount += 1
            } else {
                if let activeKind, runCount > 0 {
                    result.append(GitDiffMinimapRun(kind: activeKind, startRow: runStart, rowCount: runCount))
                }
                if let kind {
                    activeKind = kind
                    runStart = row
                    runCount = 1
                } else {
                    activeKind = nil
                    runCount = 0
                }
            }
        }
        if let activeKind, runCount > 0 {
            result.append(GitDiffMinimapRun(kind: activeKind, startRow: runStart, rowCount: runCount))
        }
        return result
    }
}
