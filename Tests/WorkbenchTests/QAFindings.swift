// The list of findings that the QA*.swift tests pin, kept with them. (No code in this file.)
//
// Open findings are pinned with `withKnownIssue`: the suite is green, and a test FAILS with
// "known issue was not recorded" once its bug is fixed (take the wrapper off then).
// Run: swift test --filter QA
//
// id     part     severity                 one line                                                             test
// -----  -------  -----------------------  -------------------------------------------------------------------  ----
// QA-19  engine   crash                    catalog / completion / extensions of an instance that was released     QAProbes/usingAPartOfAnInstanceThatIsGone (ends the process:
//                                          trap ("unowned reference ... already destroyed"): a suggestion or       run by name, QA_PROBE=unowned-catalog|-completion|-extensions)
//                                          catalog read in flight when the window closes or goes to Terminal
// QA-21  window   memory / hang            the grid reads whole values for a page of 500 rows: 300 MB for 300     QAWindowModelMore/aPageOfLongValuesIsNotReadWhole
//                                          cells of 1 MB (5 GB for 10 MB cells) to draw 300 characters each
// QA-24  window   hang                     after each statement of a run the main actor splits the whole text     QAWindowModelMore/aLargeScriptCanBeTypedInAndRun
//                                          before it into lines (0.2 s per statement at 5 MB): the window
//                                          stands still while a large script runs
// QA-22  editor   performance              tokens / statements of a 5 MB text: 0.5 s each (debug build), and      QAWindowModelMore/aLargeScriptCanBeTypedInAndRun
//                                          the editor asks for them per keystroke
// QA-25  window   data loss                an in-memory window: Terminal and back, and every table is gone,       QAModeSwitch/anInMemoryDatabaseSurvivesAVisitToTheTerminal
//                                          without a question (the instance is closed though no file is handed over)
// QA-06  engine   wrong result / broken    SELECT nextval('s') cannot be RUN (error about __duckdb_app_results)   QARunningStatements/aQueryThatCallsNextvalCanBeRun
// QA-07  engine   wrong result             RETURNING rows show ‹DATE›, ‹DECIMAL›, ‹LIST› … (PIVOT: fixed)            QARunningStatements/rowsOfReturningAndPivotAreShownAsValues
// QA-08  engine   wrong result             preserve_insertion_order = false: ORDER BY results out of order        QARunningStatements/anOrderedResultStaysOrderedWhateverTheSessionHasSet
// QA-04  window   data kept against word   run, Terminal and back, Clear Results, relaunch: the result is back;   QAWindowModel/resultsClearedAfterAVisitToTheTerminalStayCleared
//                                          kept results are "expired" after the mode switch though stored
// QA-02  window   broken interaction       Clear Results (and Remove on a kept preview that is still live)        QAWindowModel/clearResultsKeepsTheResultOnScreenUsable,
//                                          disposes of the rows of the grid that stays on screen                  QAWindowModelMore/removingAKeptPreviewThatIsStillOnScreenLeavesAUsableGrid
// QA-03  window   broken interaction       statements of the run on screen lose their rows to the budget or       QAWindowModel/theStatementsOfTheRunOnScreenAreNotEvicted,
//                                          the 50-entry limit and are still shown as grids                        …/aLongScriptKeepsEveryStatementItShowsUsable
// QA-01  window   leak / broken            window closed (or switched to Terminal) while its database opens:      QAWindowModel/aWindowClosedWhileItsDatabaseOpensLetsGoOfTheFile
//                                          the instance stays open, the file locked
// QA-09  engine   broken interaction       the result store shows in SHOW DATABASES / SHOW ALL TABLES, can be     QARunningStatements/theResultStoreIsNotTheUsersToSeeOrDetach
//                                          USEd and DETACHed; after DETACH every query of the window fails
// QA-15  engine   preview safety           remote locations in $$…$$, E'…', or built with || / concat /           QAPreviewSafety/remoteLocationsAreSeenInEveryKindOfStringLiteral
//                                          getvariable are not seen: requests by typing with previews off
// QA-17  engine   preview safety           typing FROM enable_logging() / truncate_duckdb_logs() /                QAPreviewSafety/typingDoesNotSwitchLoggingOnOrEmptyTheLog
//                                          disable_logging() / enable_profiling() / SELECT setseed() acts
// QA-16  engine   preview safety           a comment between a denied function's name and "(" hides it            QAPreviewSafety/aDeniedFunctionIsSeenWithACommentOrALineBreakBeforeItsParenthesis
//                                          (no effect found: typingNeverRunsSQLFromAString holds)
// QA-18  engine   hang (bounded)           a preview whose single chunk is expensive overshoots 0.4 s by far      QAPreviewSafety/aPreviewOfHugeValuesIsPausedWithinItsBudgetToo
//                                          (25 s measured with 1,000 values of 100 MB), session busy meanwhile
// QA-11  engine   performance              histograms: one statement per column; 2,000 columns x 1,000 rows       QARunningStatements/statisticsOfAVeryWideResultDoNotTakeMinutes
//                                          took 97.5 s, sorting waits behind it on the same queue
// QA-10  engine   wrong result (stats)     one extreme column (TIMESTAMP_S far away, DOUBLE over the whole        QARunningStatements/histogramsSurviveExtremeValues
//                                          range: "inf" in the SQL) and no column gets a histogram
// QA-05  window   disk leak                kept results whose tab is gone are never shown and never removed       QAWindowModel/resultsOfATabThatIsGoneDoNotStayInTheStoreForEver
// QA-12  engine   polish (message)         preview of a view/macro over nextval: error about the app's store      QAPreviewSafety/aPreviewThatWouldWriteSaysSoInWordsOfItsOwn
// QA-13  engine   polish                   SET errors_as_json = false in a tab: no error is underlined any more   QARunningStatements/errorsKeepTheirPlaceWhenTheSessionTurnsJSONErrorsOff
// QA-14  engine   polish / wrong stmt      text after a NUL is dropped: DROP TABLE t<NUL>… drops t                QARunningStatements/aNULCharacterInTheTextNeverRunsHalfAStatement
//
// Reproductions, causes and suggested fixes are in the comments and messages of each test.
//
// Measured on screen: first window 2.08 s cold, 0.43 s warm; idle 0.0 % CPU, 56 MB; text
// typed two seconds before kill -9 is there after the relaunch.
//
// Visual notes from the off-screen renders (not pinned):
// V1  window    the notice "Installed and loaded extension …" lies over the grid's header and hides the column names (k-result-stack-dark)
// V2  window    histogram bounds of integer columns read "1.0 … 4996.0", and "0 … 199999" beside "mean 100,146" and "138K distinct"; "other values 5.0K" beside "5K distinct"
// V3  window    Extensions window: every state has the same grey dot; rows are 44 pt high with 12 pt bold names (9 rows in a 550 pt window); a stray divider pair after "State"
// V4  window    "Preview of whole query" stays over a pane that shows a RUN's result or error
// V5  window    three bands (Results/Execution, the strip, the marker line) take about 75 pt between editor and grid
// V6  window    the Column Explorer keeps its width beside an error ("The columns of a result appear here.")
// V7  window    a column's width is fitted to the first 60 rows only: "rider_17…" is cut although there is room
