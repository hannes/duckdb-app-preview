// What compiling a chart can be told from outside the spec: how text is measured, the colours
// of the chart's furniture (so that it sits in a light or a dark window), the time zone dates
// are read in, the size of the place it is drawn into, and how many rows it may draw.
import Foundation

/// The colours of what is not data: axis lines, ticks, grid, labels, titles, the plot's frame.
/// Vega's own are the default (and what the reference comparison uses); the app passes the
/// system's for the window's appearance.
public struct ChartTheme: Equatable, Sendable {
    /// Labels and titles.
    public var text: String
    /// Axis lines and ticks.
    public var axis: String
    /// Grid lines and the plot's frame.
    public var grid: String
    /// A single-colour mark when the spec names none.
    public var mark: String
    /// Behind everything; `nil` draws nothing.
    public var background: String?

    public init(text: String = "#000", axis: String = "#888", grid: String = "#ddd", mark: String = "#4c78a8", background: String? = nil) {
        self.text = text
        self.axis = axis
        self.grid = grid
        self.mark = mark
        self.background = background
    }

    public static let vega = ChartTheme()
}

public struct ChartOptions: Sendable {
    public var measurer: any TextMeasurer = EstimatedTextMeasurer()
    public var theme = ChartTheme.vega
    public var timeZone = TimeZone.current
    /// The size of the place the chart is drawn into, everything included. A spec's
    /// `"width": "container"` (or `"height"`) fills it; without it such a spec gets 300.
    public var containerWidth: Double?
    public var containerHeight: Double?
    /// The least room between two axis labels before one of them gives way. 0 is Vega's own
    /// (labels may touch), which the reference comparison uses; the app asks for some air.
    public var labelSeparation = 0.0
    /// More rows than this are not drawn: `Chart.compile` throws `ChartError.tooManyRows`.
    public var maxRows = 5000

    public init() {}
}
