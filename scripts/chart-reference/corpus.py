import json, sys, os
out = sys.argv[1]
def rnd(seed):
    s = [seed]
    def f():
        s[0] = (s[0] * 1664525 + 1013904223) % 4294967296
        return s[0] / 4294967296
    return f
def r2(x): return round(x, 2)
week = [{"day": d, "orders": v} for d, v in zip(["Mon","Tue","Wed","Thu","Fri","Sat","Sun"], [31, 47, 52, 38, 61, 85, 74])]
r = rnd(11)
regions = ["North", "South", "East", "West"]
products = ["Tea", "Coffee", "Cocoa"]
sales = [{"region": rg, "product": p, "revenue": r2(20 + r() * 180), "units": int(5 + r() * 60)} for rg in regions for p in products for _ in range(2)]
r = rnd(5)
months = []
for i in range(36):
    y, m = 2021 + i // 12, i % 12 + 1
    months.append({"date": "%04d-%02d-01T00:00:00" % (y, m), "revenue": r2(100 + i * 4 + r() * 40), "region": regions[i % 3]})
r = rnd(9)
daily = []
import datetime
d0 = datetime.date(2024, 1, 1)
for i in range(120):
    d = d0 + datetime.timedelta(days=i * 3)
    daily.append({"day": d.isoformat() + "T00:00:00", "visits": int(200 + 80 * r() + i), "site": ["web", "app"][i % 2]})
r = rnd(7)
pts = [{"x": r2(r() * 100), "y": r2(r() * 50 + (i % 3) * 20), "g": "abc"[i % 3], "w": r2(1 + r() * 30)} for i in range(90)]
r = rnd(21)
skew = [{"v": r2((r() ** 3) * 1000 + 1), "u": r2(r() * 10 + 0.5)} for _ in range(150)]
hours = [{"weekday": d, "slot": s, "load": int(10 + r() * 90)} for d in ["Mon","Tue","Wed","Thu","Fri"] for s in ["morning","noon","evening"]]
tasks = [{"task": "A", "start": 1, "end": 4}, {"task": "B", "start": 3, "end": 9}, {"task": "C", "start": 8, "end": 12}, {"task": "D", "start": 5, "end": 7}]
sizes = [{"size": s, "n": n} for s, n in zip(["S", "M", "L", "XL"], [12, 30, 22, 7])]
Q, N, O, T = "quantitative", "nominal", "ordinal", "temporal"
def f(field, t, **kw): return dict(field=field, type=t, **kw)
specs = {
 "01-bar": dict(data=week, mark="bar", encoding=dict(x=f("day", N), y=f("orders", Q))),
 "02-bar-horizontal": dict(data=week, mark="bar", encoding=dict(y=f("day", N), x=f("orders", Q))),
 "03-bar-sum": dict(data=sales, mark="bar", encoding=dict(x=f("region", N), y=f("revenue", Q, aggregate="sum"))),
 "04-bar-stacked": dict(data=sales, mark="bar", encoding=dict(x=f("region", N), y=f("revenue", Q, aggregate="sum"), color=f("product", N))),
 "05-bar-normalized": dict(data=sales, mark="bar", encoding=dict(x=f("region", N), y=f("revenue", Q, aggregate="sum", stack="normalize"), color=f("product", N))),
 "06-bar-count": dict(data=sales, mark="bar", encoding=dict(x=f("product", N), y=dict(aggregate="count", type=Q))),
 "07-bar-sorted": dict(data=week, mark="bar", encoding=dict(x=f("day", N, sort="-y"), y=f("orders", Q))),
 "08-bar-sort-list": dict(data=week, mark="bar", encoding=dict(x=f("day", O, sort=["Mon","Tue","Wed","Thu","Fri","Sat","Sun"]), y=f("orders", Q))),
 "09-histogram": dict(data=pts, mark="bar", encoding=dict(x=f("x", Q, bin=True), y=dict(aggregate="count", type=Q))),
 "10-histogram-maxbins": dict(data=skew, mark="bar", encoding=dict(x=f("u", Q, bin=dict(maxbins=20)), y=dict(aggregate="count", type=Q))),
 "11-line": dict(data=months, mark="line", encoding=dict(x=f("date", T), y=f("revenue", Q))),
 "12-line-multi": dict(data=months, mark="line", encoding=dict(x=f("date", T), y=f("revenue", Q), color=f("region", N))),
 "13-line-yearmean": dict(data=months, mark="line", encoding=dict(x=f("date", T, timeUnit="year"), y=f("revenue", Q, aggregate="mean"))),
 "14-line-monotone": dict(data=daily[:30], mark=dict(type="line", interpolate="monotone"), encoding=dict(x=f("day", T), y=f("visits", Q))),
 "15-line-step": dict(data=daily[:20], mark=dict(type="line", interpolate="step-after"), encoding=dict(x=f("day", T), y=f("visits", Q))),
 "16-area": dict(data=months, mark="area", encoding=dict(x=f("date", T), y=f("revenue", Q))),
 "17-area-stacked": dict(data=daily, mark="area", encoding=dict(x=f("day", T, timeUnit="yearmonth"), y=f("visits", Q, aggregate="sum"), color=f("site", N))),
 "18-area-normalized": dict(data=daily, mark="area", encoding=dict(x=f("day", T, timeUnit="yearmonth"), y=f("visits", Q, aggregate="sum", stack="normalize"), color=f("site", N))),
 "19-scatter": dict(data=pts, mark="point", encoding=dict(x=f("x", Q), y=f("y", Q))),
 "20-scatter-color-shape": dict(data=pts, mark="point", encoding=dict(x=f("x", Q), y=f("y", Q), color=f("g", N), shape=f("g", N))),
 "21-bubble": dict(data=pts, mark="point", encoding=dict(x=f("x", Q), y=f("y", Q), size=f("w", Q))),
 "22-scatter-gradient": dict(data=pts, mark="circle", encoding=dict(x=f("x", Q), y=f("y", Q), color=f("w", Q))),
 "23-square": dict(data=pts[:40], mark="square", encoding=dict(x=f("x", Q), y=f("y", Q), opacity=f("w", Q))),
 "24-heatmap": dict(data=hours, mark="rect", encoding=dict(x=f("weekday", N), y=f("slot", N), color=f("load", Q, aggregate="mean"))),
 "25-heatmap-binned": dict(data=pts, mark="rect", encoding=dict(x=f("x", Q, bin=dict(maxbins=8)), y=f("y", Q, bin=dict(maxbins=6)), color=dict(aggregate="count", type=Q))),
 "26-layer-bar-rule": dict(data=week, layer=[dict(mark="bar", encoding=dict(x=f("day", N), y=f("orders", Q))), dict(mark=dict(type="rule", color="firebrick"), encoding=dict(y=f("orders", Q, aggregate="mean")))]),
 "27-tick": dict(data=pts, mark="tick", encoding=dict(x=f("x", Q), y=f("g", N))),
 "28-layer-bar-text": dict(data=week, layer=[dict(mark="bar", encoding=dict(x=f("day", N), y=f("orders", Q))), dict(mark=dict(type="text", dy=-6), encoding=dict(x=f("day", N), y=f("orders", Q), text=f("orders", Q)))]),
 "29-layer-line-point": dict(data=months[:12], layer=[dict(mark="line"), dict(mark=dict(type="point", filled=True))], encoding=dict(x=f("date", T), y=f("revenue", Q))),
 "30-log": dict(data=skew, mark="point", encoding=dict(x=f("v", Q, scale=dict(type="log")), y=f("u", Q))),
 "31-sqrt": dict(data=skew, mark="point", encoding=dict(x=f("v", Q, scale=dict(type="sqrt")), y=f("u", Q))),
 "32-bar-yearmonth": dict(data=daily, mark="bar", encoding=dict(x=f("day", T, timeUnit="yearmonth"), y=f("visits", Q, aggregate="sum"))),
 "33-bar-month-ordinal": dict(data=months, mark="bar", encoding=dict(x=f("date", O, timeUnit="month"), y=f("revenue", Q, aggregate="mean"))),
 "34-ordinal-color": dict(data=sizes, mark="bar", encoding=dict(x=f("size", O, sort=None), y=f("n", Q), color=f("size", O, sort=None))),
 "35-scale-axis-options": dict(data=pts, mark="point", encoding=dict(x=f("x", Q, scale=dict(domain=[0, 120]), axis=dict(title="Distance (km)", tickCount=4, format=".1f")), y=f("y", Q, scale=dict(zero=False, nice=False), axis=dict(grid=False, title=None)))),
 "36-legend-hidden-angle": dict(data=sales, mark="bar", encoding=dict(x=f("region", N, axis=dict(labelAngle=0)), y=f("revenue", Q, aggregate="sum"), color=f("product", N, legend=None))),
 "37-title-size": dict(title="Orders by weekday", width=320, height=160, data=week, mark="bar", encoding=dict(x=f("day", N, sort=None), y=f("orders", Q, title="Orders"))),
 "38-scheme-range": dict(data=sales, layer=[dict(mark="bar", encoding=dict(x=f("region", N), y=f("revenue", Q, aggregate="sum"), color=f("product", N, scale=dict(range=["#1b9e77", "#d95f02", "#7570b3"]), title="Product")))]),
 "39-gantt": dict(data=tasks, mark="bar", encoding=dict(y=f("task", N), x=f("start", Q), x2=dict(field="end"))),
 "40-line-quarter": dict(data=months, mark=dict(type="line", point=False), encoding=dict(x=f("date", T, timeUnit="yearquarter"), y=f("revenue", Q, aggregate="sum"), color=f("region", N, scale=dict(scheme="category10")))),
 "41-heatmap-scheme": dict(data=hours, mark="rect", encoding=dict(x=f("weekday", O, sort=None), y=f("slot", O, sort=None), color=f("load", Q, scale=dict(scheme="viridis")))),
 "42-line-daily": dict(data=daily, mark="line", width=400, encoding=dict(x=f("day", T), y=f("visits", Q), color=f("site", N))),
}
for k, s in specs.items():
    if isinstance(s.get("data"), list): s["data"] = {"values": s["data"]}
    s = {"$schema": "https://vega.github.io/schema/vega-lite/v6.json", **s}
    open(os.path.join(out, k + ".vl.json"), "w").write(json.dumps(s, indent=1) + "\n")
print(len(specs))
