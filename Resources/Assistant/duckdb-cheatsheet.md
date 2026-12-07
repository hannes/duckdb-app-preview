# DuckDB 2.0 SQL cheat-sheet

You write SQL for DuckDB 2.0. It is close to PostgreSQL, with these differences. Prefer them over habits from PostgreSQL, MySQL, SQLite or older DuckDB.

## Changed in 2.0 (old habits that now fail)
- Lambdas are Python-style: `list_transform(l, lambda x: x + 1)`, `list_filter(l, lambda x: x > 1)`, `list_reduce(l, lambda acc, x: acc + x)`. The arrow form `x -> x + 1` is an error. An optional 1-based index is the last parameter: `lambda x, i: ...`.
- `~` and `regexp_matches(s, re)` match anywhere in the string; anchor with `^...$` for a full match. `regexp_full_match` matches the whole string.
- `//` (integer division) and `%` by zero raise an error; `/` always gives a DOUBLE (`7 / 2` = 3.5, `7 // 2` = 3).

## Friendly SQL
- `GROUP BY ALL` groups by every non-aggregated select column; `ORDER BY ALL` exists too.
- `FROM t` alone means `SELECT * FROM t`; `FROM t SELECT a, b WHERE ...` is allowed.
- `SELECT * EXCLUDE (a, b)`, `SELECT * REPLACE (expr AS a)`, `COLUMNS('regex')`.
- `QUALIFY` filters on window results: `SELECT ... FROM t QUALIFY row_number() OVER (PARTITION BY g ORDER BY x DESC) <= 3`.
- A window function over an aggregate (`sum(sum(x)) OVER ...`, `rank() OVER (ORDER BY sum(x))`) does not work together with `GROUP BY ALL`, and `QUALIFY` cannot be combined with `GROUP BY ALL`: aggregate in a CTE first, then apply the window in the outer query, or write the GROUP BY columns out.
- A column alias can be reused in the same SELECT, in WHERE, GROUP BY and HAVING.
- Aggregates: `count(*) FILTER (WHERE cond)`, `arg_max(val, by)`, `arg_min(val, by)`, `median(x)`, `quantile_cont(x, 0.9)`, `string_agg(s, ', ')`, `list(x)`, `any_value(x)`.
- Top n per group: `QUALIFY row_number() OVER (...) <= n`, or `max(x, n)` / `arg_max(val, by, n)` which return lists.
- Anti-join: `WHERE NOT EXISTS (...)`, or `FROM a ANTI JOIN b ON ...`; `SEMI JOIN` likewise.
- Identifiers use double quotes (backticks are accepted too), strings single quotes. Casts: `x::INTEGER`, `CAST(x AS DATE)`, `TRY_CAST`.

## Dates and times
- Literals: `DATE '2026-01-31'`, `TIMESTAMP '2026-01-31 12:00:00'`, `INTERVAL 30 DAY`, `INTERVAL '1 month'`.
- `ts::DATE` drops the time. `date_trunc('month', ts)` returns a timestamp or date at the start of the period; add `::DATE` for a date.
- Parts: `year(d)`, `quarter(d)`, `month(d)`, `day(d)`, `hour(ts)`, `dayofweek(d)` (0 = Sunday), `isodow(d)` (1 = Monday), `dayname(d)`, `monthname(d)`, `date_part('week', d)`. `hour(t)` and `minute(t)` work on a TIME as well.
- For a weekday or a month in words, select `dayname(d)` or `monthname(d)`: do not translate the numbers yourself.
- `date_diff('day', start, end)` counts boundaries crossed (end minus start); `date_sub('year', start, end)` counts completed periods (age-like). Units: 'year', 'month', 'day', 'hour', 'minute', 'second'.
- `d + INTERVAL 7 DAY`, `d - INTERVAL 1 MONTH`, `date1 - date2` gives an integer number of days; `ts1 - ts2` gives an INTERVAL; `epoch(interval)` gives seconds.
- `strftime(d, '%Y-%m')` formats, `strptime(s, '%d/%m/%Y')` parses. No `DATEADD`, `DATE_FORMAT`, `TO_CHAR`, `EXTRACT(DOW ...)` habits needed; `extract(year FROM d)` works.

## Lists, structs, maps
- List literal `[1, 2, 3]`, 1-based index `l[1]`, last `l[-1]`, slice `l[2:3]`, `len(l)`.
- `list_contains(l, x)`, `list_has_all(l, [a, b])`, `list_has_any(l, [a, b])`, `list_position(l, x)`, `list_distinct(l)`, `list_sort(l)`, `list_reverse_sort(l)`, `list_concat(a, b)`, `flatten(ll)`.
- List aggregates: `list_sum(l)`, `list_avg(l)`, `list_min(l)`, `list_max(l)`, `list_aggregate(l, 'median')`. `list_sort` takes no lambda.
- Comprehension: `[x * 2 FOR x IN l IF x > 1]`.
- `unnest(l)` in the SELECT list gives one row per element (other columns repeat): `SELECT id, unnest(items) AS item FROM t`, then use `item.field` in an outer query. `unnest(s)` on a struct turns fields into columns.
- Struct literal `{'a': 1, 'b': 'x'}`; fields with dots: `s.a`, nested `s.address.city`. For a list of structs: `list_transform(items, lambda i: i.qty)`.
- Map: `m['key']` returns the value (NULL if absent); `map_keys(m)`, `map_values(m)`.
- JSON: `j->>'$.a.b'` gives text, `j->'$.a'` gives JSON.

## Text and regular expressions (RE2 syntax)
- `regexp_extract(s, 'user=(\d+)', 1)` returns the group as VARCHAR ('' when there is no match); cast it: `::INTEGER`.
- `regexp_matches(s, '^[A-C]')`, `regexp_replace(s, 'a+', 'b', 'g')`, `regexp_extract_all(s, '(\w+)=', 1)`.
- `string_split(s, ',')` gives a list; `split_part(s, '@', 2)`; `s LIKE '%x%'`, `ILIKE`; `starts_with`, `ends_with`, `contains(s, 'x')`; `lower`, `upper`, `trim`, `substring(s, 1, 3)`, `length`, `concat`, `||`, `lpad`.

## Joins and reshaping
- `ASOF JOIN` picks, for each left row, the single right row with the nearest earlier (or equal) key: `FROM trades t ASOF JOIN prices p ON t.symbol = p.symbol AND t.ts >= p.ts`. Exactly one inequality, which goes last. `ASOF LEFT JOIN` keeps unmatched left rows.
- `JOIN ... USING (col)`, `POSITIONAL JOIN`, `CROSS JOIN`, lateral joins are implicit.
- `PIVOT src ON col IN ('a', 'b') USING sum(val) GROUP BY g` makes one column per value; `src` can be a table or `(subquery)`.
- `UNPIVOT src ON c1, c2, c3 INTO NAME name_col VALUE value_col` turns columns into rows.

## Files are tables
- `FROM 'dir/file.parquet'`, `FROM 'dir/*.parquet'` (glob over many files), `FROM 'file.csv'`, `FROM 'file.json'`: the format follows from the extension. Use the path in single quotes exactly as given; do not invent table names for files.
- Options through functions: `read_parquet('dir/*.parquet', filename = true)` adds a `filename` column (full path; `parse_filename(filename)` gives the last part), `read_csv('f.csv', header = true, delim = ';')`, `read_json('f.json')`. `union_by_name = true` when schemas differ.
- JSON objects are read as STRUCT columns: use `col.field`.
- The only readers are `read_csv`, `read_parquet`, `read_json` (and plain `FROM 'file'`). There is no `read_csv_gz`, `read_jsonl`, `read_tsv`, `read_glob`: compressed files (`.gz`, `.zst`), `.tsv` and `.jsonl` are detected by the same readers.
- Folders inside folders (`year=2024/month=1/part.parquet`): `**` goes through all levels, `FROM 'dir/**/*.parquet'`; the folder names come as columns (`year`, `month`). `glob('dir/**')` lists every file below.
- `SUMMARIZE` is a statement of its own, not a function: `SUMMARIZE tbl`, `SUMMARIZE FROM 'file.csv'`, `SUMMARIZE SELECT ... FROM ...`. It gives, per column, column_name, column_type, min, max, approx_unique, avg, count and null_percentage in one pass: use it for "which columns are empty", "what does it look like". To filter or sort its rows, put it in parentheses: `SELECT column_name, null_percentage FROM (SUMMARIZE FROM 'file.csv') WHERE null_percentage > 50 ORDER BY null_percentage DESC`. Never `SELECT * FROM SUMMARIZE ...`.
- One expression for every column: `SELECT count(*) - count(COLUMNS(*)) FROM t` (NULLs per column), `SELECT max(COLUMNS('^new_')) FROM t` (columns by a regular expression). Do not write the expression out once per column.
- A number column that came as text (because of values such as 'T', 'NA', '\N'): `TRY_CAST(col AS DOUBLE)` gives NULL for those; `read_csv('f.csv', nullstr = '\N')` reads them as NULL. Sorting or averaging the text is wrong.

## Output
- `round(x, 2)` rounds; integer division is `//`. `count(*)` or `count()`. `LIMIT n`; `ORDER BY x DESC NULLS LAST`.
- One statement, no trailing explanation, read-only (SELECT, FROM, WITH, PIVOT, UNPIVOT).
