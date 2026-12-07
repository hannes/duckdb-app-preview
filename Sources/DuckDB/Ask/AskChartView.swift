// A result's rows as a chart, in an answer: the box that the "Chart" switch of a result table
// shows above the table. The rows are read from the kept result (up to AskCharts.maxRows), the
// spec is the one kept with the result's block (chosen from the columns when the switch is
// first used), and the chart is compiled for the box's width and the window's appearance by
// ChartView. What cannot be drawn is said in words in the same place.
import AppKit
import ChartViews
import VegaLite
import Workbench

@MainActor
final class AskChartBox: NSView {
    private let card = CardView()
    private let chart = ChartView()
    private var height: NSLayoutConstraint?
    private var shown: (slot: ObjectIdentifier, spec: String)?
    private var work: Task<Void, Never>?
    /// The rows of the result that is shown, once read.
    private(set) var table: DataTable?

    static let padding: CGFloat = 10

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        card.pin(to: self)
        chart.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(chart)
        NSLayoutConstraint.activate([
            chart.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Self.padding),
            chart.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Self.padding),
            chart.topAnchor.constraint(equalTo: card.topAnchor, constant: Self.padding),
            chart.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Self.padding),
        ])
        height = heightAnchor.constraint(equalToConstant: 300)
        height?.isActive = true
        chart.onSceneChange = { [weak self] in self?.fit() }
    }
    required init?(coder: NSCoder) { fatalError() }

    var chartViewForShots: ChartView { chart }

    /// Shows `slot`'s rows as the chart `spec` describes. Nothing is read again for a result and a spec that are shown already.
    func show(_ slot: ResultSlot, spec: String) {
        let key = (ObjectIdentifier(slot), spec)
        if let shown, shown == key { return }
        shown = key
        work?.cancel()
        let handle = slot.base
        work = Task { [weak self] in
            let loaded: Result<DataTable, any Error>
            do { loaded = .success(try await AskCharts.table(of: handle)) } catch { loaded = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.present(loaded, spec: spec)
        }
    }

    private func present(_ loaded: Result<DataTable, any Error>, spec: String) {
        switch loaded {
        case .failure(let error):
            table = nil
            chart.compile = { _ in .failure(error) }
        case .success(let table):
            self.table = table
            let parsed = Result { try VegaLiteSpec(json: spec) }
            chart.compile = { options in
                Result {
                    var options = options
                    // The box sets the width; the chart says how high it is.
                    options.containerHeight = nil
                    return try Chart.compile(spec: try parsed.get(), data: table, options: options)
                }
            }
        }
        chart.refresh()
        fit()
    }

    /// As high as the chart is (or as its message needs), within reason.
    private func fit() {
        let wanted = chart.scene.map { CGFloat($0.height) } ?? 64
        height?.constant = min(max(wanted, 48), 520) + 2 * Self.padding
    }
}

extension AskCharts {
    /// The spec a result's "Chart" switch shows when none is kept yet: chosen from the rows.
    @MainActor
    static func chooseSpec(for slot: ResultSlot, sql: String? = nil) async -> Result<String, any Error> {
        do {
            let table = try await AskCharts.table(of: slot.base)
            guard let choice = AskCharts.choose(for: table, sql: sql) else { return .failure(NoChart()) }
            return .success(choice.json)
        } catch {
            return .failure(error)
        }
    }

    struct NoChart: LocalizedError {
        var errorDescription: String? { "No chart suggests itself for these columns." }
    }

    /// Whether a result is worth offering the switch for, from what is known without reading its rows.
    @MainActor
    static func mayHaveChart(_ slot: ResultSlot) -> Bool {
        let handle = slot.base
        guard handle.rowCount > 1, handle.rowCount <= AskCharts.maxRows else { return false }
        var columns = AskCharts.columns(of: handle.columns)
        // How many values a text column has is not known yet: it is taken for a category here and counted when the switch is used.
        for i in columns.indices where columns[i].kind == .text || columns[i].kind == .boolean { columns[i].distinct = min(handle.rowCount, 2) }
        return ChartChooser.choose(columns: columns, rowCount: max(handle.rowCount, 8)) != nil
    }
}
