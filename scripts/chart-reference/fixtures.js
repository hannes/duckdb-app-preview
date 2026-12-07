// Values of the JavaScript originals for Tests/VegaLiteTests/PortedTests.swift: run with the
// system's `jsc` after Vega has been loaded (scripts/chart-fixtures.sh), in the time zone
// America/Los_Angeles. Prints one JSON document.
const num = vega.defaultLocale(), time = num;
const out = {};
const lin = (a, b) => vega.scale('linear')().domain([a, b]);
const spans = [[0, 1], [0, 97], [0, 100], [-3.2, 8.7], [0.001, 0.0047], [12, 12000], [1e6, 3.4e7], [-50, -2], [0, 0.3], [5, 5], [100, 0], [0.1, 0.9], [17, 23], [0, 1e-7], [1234.5, 1236.5], [0, 7]];
const counts = [2, 4, 5, 8, 10, 30];
out.ticks = []; out.nice = []; out.span = [];
for (const [a, b] of spans) for (const c of counts) {
  out.ticks.push({a, b, c, v: lin(a, b).ticks(c)});
  out.nice.push({a, b, c, v: lin(a, b).nice(c).domain()});
  const t = lin(a, b).ticks(c);
  for (const s of [null, 's', '.1f', '%', 'e', '~s', ',.2r', '$,.2f']) {
    let f; try { f = num.formatSpan(a, b, c, s); } catch (e) { continue; }
    out.span.push({a, b, c, s, v: t.map(x => f(x))});
  }
}
const values = [0, 1, -1, 0.5, 2.5, 0.125, 1.005, 42, 1234.5678, 0.000012345, 1e21, 1.5e-7, 123456789, 99.995, 0.045, -0.0004, 1e-10, 999999.5, 3.14159, 1e3, 12e6, 5e-324, 0.1 + 0.2, 100, 1e100, -1234.5];
const specs = ['', 'd', ',', ',d', '.2f', '.0f', '.3f', 'e', '.2e', 'g', '.3g', 's', '.2s', '.3s', '~s', '%', '.1%', '.0%', 'r', '.2r', '.3r', 'p', '.2p', '+,.2f', '(,.2f', '$,.2f', '08.2f', '>10.1f', '<10.1f', '^10', '~g', '.4~f', ',.3~s', ' .2f', '012,.1f', '=+8', 'n'];
out.format = [];
for (const s of specs) { const f = num.format(s); out.format.push({s, v: values.map(x => f(x))}); }
out.float = [null, ',', '.2f', 'e', '%', 's'].map(s => ({s, v: values.map(x => num.formatFloat(s)(x))}));
out.js = values.map(x => ({x, s: String(x), f0: x.toFixed(0), f2: x.toFixed(2), f7: x.toFixed(7), e: x.toExponential(), e3: x.toExponential(3), p1: x.toPrecision(1), p4: x.toPrecision(4), p12: x.toPrecision(12)}));
out.values = values;
// log
out.log = [];
for (const [a, b] of [[1, 1000], [0.5, 80], [3, 7], [1, 1e7], [0.002, 0.9], [10, 100], [1001, 950000]]) for (const c of [3, 5, 8, 10, 20]) {
  const s = vega.scale('log')().domain([a, b]);
  out.log.push({a, b, c, ticks: s.ticks(c), nice: vega.scale('log')().domain([a, b]).nice().domain(), at: [a, b, Math.sqrt(a * b)].map(x => s.range([0, 300])(x))});
}
out.sqrt = [[0, 100], [4, 900], [-9, 16]].map(([a, b]) => { const s = vega.scale('sqrt')().domain([a, b]).range([0, 200]); return {a, b, at: [a, b, (a + b) / 2, 1, 50].map(x => s(x)), ticks: s.ticks(5)}; });
// time
const D = (y, m, d, H, M, S, L) => +new Date(y, m, d || 1, H || 0, M || 0, S || 0, L || 0);
const ranges = [
  [D(2024, 0, 1), D(2024, 0, 1, 0, 0, 30)], [D(2024, 0, 1), D(2024, 0, 1, 0, 20)], [D(2024, 0, 1), D(2024, 0, 1, 9)], [D(2024, 0, 1), D(2024, 0, 3)],
  [D(2024, 0, 1), D(2024, 0, 20)], [D(2024, 0, 1), D(2024, 3, 10)], [D(2024, 0, 15), D(2024, 11, 20)], [D(2021, 0, 1), D(2023, 11, 1)], [D(2001, 5, 3), D(2024, 2, 1)],
  [D(1900, 0, 1), D(2024, 0, 1)], [D(2024, 2, 8), D(2024, 2, 12)], [D(2024, 2, 9, 20), D(2024, 2, 10, 8)], [D(2024, 10, 1), D(2024, 10, 6)], [D(2024, 10, 2, 22), D(2024, 10, 3, 6)],
  [D(2024, 0, 31), D(2024, 2, 1)], [D(2023, 11, 25), D(2024, 0, 6)], [D(2024, 0, 1), D(2024, 0, 1, 0, 0, 0, 400)],
];
out.time = [];
for (const [a, b] of ranges) for (const c of [3, 6, 8, 10]) {
  const s = vega.scale('time')().domain([a, b]);
  const t = s.ticks(c).map(x => +x), f = time.timeFormat({});
  out.time.push({a, b, c, ticks: t, labels: t.map(x => f(new Date(x))), nice: vega.scale('time')().domain([a, b]).nice(c).domain().map(x => +x)});
}
const moments = [D(2024, 0, 1), D(2024, 1, 29, 13, 5, 9, 78), D(2023, 11, 31, 23, 59, 59, 999), D(2024, 2, 10, 1, 30), D(2024, 2, 10, 3, 30), D(2024, 10, 3, 1, 30), D(2024, 10, 3, 4), D(2021, 0, 3), D(2020, 11, 28), D(2026, 0, 1), D(1999, 6, 4, 12), D(2024, 6, 14, 0, 0, 0), D(2012, 0, 1), D(2015, 11, 31), D(1969, 6, 20, 20, 17), D(2024, 8, 30, 17, 45, 1)];
out.moments = moments;
out.timeFormat = ['%Y-%m-%d', '%b %d, %Y', '%B %-d', '%a %d', '%A', '%H:%M:%S.%L', '%I:%M %p', '%-I %p', '%j', '%U', '%W', '%V', '%G', '%y', '%e', '%q', 'Q%q %Y', '%Z', '%c', '%x', '%X', '%s', '%Q', '%u %w', '%%', '%_d', '%0e', '%f', '%Y W%U', '%b %Y'].map(s => ({s, v: moments.map(x => time.timeFormat(s)(new Date(x)))}));
const unitSets = [['year'], ['quarter'], ['month'], ['week'], ['day'], ['date'], ['hours'], ['minutes'], ['year', 'month'], ['year', 'quarter'], ['year', 'month', 'date'], ['year', 'week'], ['month', 'date'], ['day', 'hours'], ['hours', 'minutes'], ['year', 'month', 'date', 'hours'], ['week', 'day'], ['quarter', 'month'], ['year', 'month', 'date', 'hours', 'minutes'], ['hours', 'minutes', 'seconds'], ['seconds'], ['milliseconds'], ['year', 'quarter', 'month']];
out.floor = unitSets.map(u => ({u, v: moments.map(x => +vega.timeFloor(u)(x)), end: moments.map(x => +vega.timeInterval(u[u.length - 1]).offset(vega.timeFloor(u)(x), 1)), spec: vega.timeUnitSpecifier(u), vl: vega.timeUnitSpecifier(u, {'year-month': '%b %Y ', 'year-month-date': '%b %d, %Y '})}));
out.offset = [];
for (const u of ['year', 'quarter', 'month', 'week', 'date', 'hours', 'minutes', 'seconds']) for (const k of [1, -1, 3, 13]) out.offset.push({u, k, v: moments.map(x => +vega.timeInterval(u).offset(new Date(x), k)), floor: moments.map(x => +vega.timeInterval(u).floor(new Date(x))), ceil: moments.map(x => +vega.timeInterval(u).ceil(new Date(x)))});
out.parse = ['2024-03-10', '2024-03-10T02:30:00', '2024-03-10T01:59:59.5', '2024-11-03T01:30:00', '2024-01-01T00:00:00Z', '2024-06-01T12:00:00+02:00', '2024-06-01T12:00', '2024-06', '2024'].map(s => ({s, v: Date.parse(s)}));
// band
out.band = [];
for (const n of [1, 3, 7, 12]) for (const [r0, r1] of [[0, 140], [300, 0], [0, 100]]) for (const [pi, po] of [[0.1, 0.05], [0, 0], [0.25, 0.125], [1, 0.5]]) {
  const dom = Array.from({length: n}, (_, i) => 'v' + i);
  const s = vega.scale('band')().domain(dom).range([r0, r1]).paddingInner(pi).paddingOuter(po);
  out.band.push({n, r0, r1, pi, po, step: s.step(), bw: s.bandwidth(), at: dom.map(d => s(d))});
}
// bin
out.bin = [];
for (const [a, b] of [[0, 100], [0.5, 10.47], [1.2, 99.6], [-7, 7], [0, 1], [3, 3], [1000, 250000], [0.001, 0.02], [20.3, 71.9]]) for (const m of [5, 6, 8, 10, 20, 30]) out.bin.push({a, b, m, v: vega.bin({extent: [a, b], maxbins: m})});
// colours
out.scheme = ['blues', 'viridis', 'yellowgreenblue', 'greens', 'magma', 'redyellowblue', 'turbo'].map(n => ({n, v: [0, 0.1, 0.25, 0.5, 0.731, 1].map(t => vega.scheme(n)(t))}));
out.discrete = ['tableau10', 'category10', 'set2', 'dark2', 'tableau20', 'accent'].map(n => ({n, v: vega.scheme(n)}));
out.quantize = [2, 3, 4, 7].map(n => ({n, v: vega.quantizeInterpolator(vega.scheme('blues'), n)}));
out.hcl = [['#1b9e77', '#d95f02'], ['white', 'firebrick'], ['#000', '#fff'], ['steelblue', 'orange']].map(([a, b]) => ({a, b, hcl: [0, 0.2, 0.5, 0.9, 1].map(t => vega.interpolate('hcl')(a, b)(t)), rgb: [0, 0.2, 0.5, 0.9, 1].map(t => vega.interpolate('rgb')(a, b)(t))}));
print(JSON.stringify(out));
