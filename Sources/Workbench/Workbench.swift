// Workbench: the models and controllers of the app's own (non-terminal) windows: query tabs,
// live querying, result paging, statistics scheduling. No views; tested without a screen.
// It works against the contract of DuckDBEngine only. See ARCHITECTURE.md for who owns what.
//
// Where things are:
//   DatabaseWindowModel   one window: instance, tabs, catalog, the tabs' texts on disk
//   QueryTabModel         one tab: session, preview and run results, what the pane shows
//   ResultPageCache       rows for the grid, in pages
//   GridModel             selection, sorting, the clipboard formats, names in SQL
//   StatisticsModel       the Column Explorer's cards
//   RunProgress           the progress bar's rules
//   CatalogModel          the sidebar's tree
//   ExtensionsModel       the Extensions window
//   ModeSwitch            Editor and Terminal on one file
//   Presentation          the words: counts, times, outcomes, errors, a value in full
//   WorkbenchSettings, TabStore   preferences and the tabs' file
//   Editor/, LiveQuery/   the SQL editor's side (another owner)
import DuckDBEngine
import Foundation

public enum Workbench {
    /// The engine that is linked into the app.
    public static func makeEngine() throws -> Engine { try LocalEngine() }
}
