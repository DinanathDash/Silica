import Testing

@Suite("Minimap git diff layout")
struct MinimapDiffTests {
    @Test func emptyMarkersProduceNoRuns() {
        #expect(GitDiffMinimapLayout.runs(markers: [:], visibleRows: 0...50).isEmpty)
    }

    @Test func mergesContiguousRowsAndSplitsOnKindChangeOrGaps() {
        let markers: [Int: GitDiffLineKind] = [
            1: .added,
            2: .added,
            3: .added,
            4: .modified,
            5: .modified,
            8: .deleted,
            12: .added,
        ]
        let runs = GitDiffMinimapLayout.runs(markers: markers, visibleRows: 0...15)
        #expect(runs == [
            GitDiffMinimapRun(kind: .added, startRow: 0, rowCount: 3),
            GitDiffMinimapRun(kind: .modified, startRow: 3, rowCount: 2),
            GitDiffMinimapRun(kind: .deleted, startRow: 7, rowCount: 1),
            GitDiffMinimapRun(kind: .added, startRow: 11, rowCount: 1),
        ])
    }

    @Test func clipsToVisibleRowWindow() {
        let markers: [Int: GitDiffLineKind] = [
            1: .added,
            2: .added,
            3: .added,
            4: .added,
            5: .added,
            9: .modified,
        ]
        let runs = GitDiffMinimapLayout.runs(markers: markers, visibleRows: 2...3)
        #expect(runs == [
            GitDiffMinimapRun(kind: .added, startRow: 2, rowCount: 2),
        ])
    }

    @Test func gutterColorsMatchAcrossKinds() {
        #expect(GitDiffLineKind.added.gutterColor != GitDiffLineKind.modified.gutterColor)
        #expect(GitDiffLineKind.modified.gutterColor != GitDiffLineKind.deleted.gutterColor)
        #expect(GitDiffLineKind.added.gutterColor != GitDiffLineKind.deleted.gutterColor)
    }
}
