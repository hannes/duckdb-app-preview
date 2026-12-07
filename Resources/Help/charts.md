# Charts

{{app}} draws charts itself, on this Mac. A chart is always drawn from a result of DuckDB's, so the numbers in it are the numbers in the table.

## Asking for a chart {#asking}

In Ask, say that you want a chart: "plot the weight per species", "show sales per month as a line chart". The model writes the query and describes the chart, and the app draws it. The model draws a chart only when you ask for one.

The chart stands in the answer where the table would be. The rows are still there: switch {{ui:Chart}} off under the chart to see them.

## The Chart switch {#switch}

Under a result in an answer, {{ui:Chart}} draws that result. The first time, the app picks a chart from the columns, without the model:

| The result has | The chart is |
|---|---|
| A date and a number | A line |
| A date, a number and a category with few values | One line for each value |
| A category and a number | Bars |
| Two categories and a number | A heat map |
| Two numbers | A scatter plot |
| One number | A histogram |

The switch is there only when one of these fits. A chart is drawn from up to {{chart.rows}} rows. For more, ask for the numbers grouped, by month or by category, and chart that.

## What can be drawn {#kinds}

Bars, lines, areas, points, heat maps and histograms. Pie charts, box plots, maps and charts split into several panels are not drawn.

Hold the pointer over a chart to read its values.
