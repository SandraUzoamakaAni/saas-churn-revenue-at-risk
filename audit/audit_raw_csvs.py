"""Pre-load audit of the 5 RavenStack CSVs. Read-only: never modifies the source files.
Usage: python audit_raw_csvs.py "<folder with the csvs>" """
import re, sys
from pathlib import Path
import pandas as pd

D = Path(sys.argv[1])
PK = dict(accounts="account_id", subscriptions="subscription_id", feature_usage="usage_id",
          support_tickets="ticket_id", churn_events="churn_event_id")
DATES = dict(accounts=["signup_date"], subscriptions=["start_date", "end_date"], feature_usage=["usage_date"],
             support_tickets=["submitted_at", "closed_at"], churn_events=["churn_date"])
def h(s): print(f"\n===== {s} =====")
def shape(s): return re.sub(r"[A-Za-z]", "a", re.sub(r"\d", "9", s))

raw, T = {}, {}
for t in PK:                       # raw = untouched text; only the empty string counts as null
    raw[t] = pd.read_csv(D/f"ravenstack_{t}.csv", dtype=str, keep_default_na=False)
    T[t] = pd.read_csv(D/f"ravenstack_{t}.csv", keep_default_na=False, na_values=[""])
    for c in DATES[t]: T[t][c] = pd.to_datetime(T[t][c], format="ISO8601", errors="coerce")

for t, r in raw.items():
    d = T[t]; b = (D/f"ravenstack_{t}.csv").read_bytes()
    h(f"{t}: {len(r)} rows x {r.shape[1]} cols")
    print("BOM", b[:3] == b"\xef\xbb\xbf", "| CRLF", b.count(b"\r\n"), "of", b.count(b"\n"), "newlines | non-ASCII bytes", sum(x > 127 for x in b))
    print(pd.DataFrame({"dtype": d.dtypes.astype(str), "nulls": (r == "").sum(), "null_pct": ((r == "").mean()*100).round(2),
        "distinct": r.nunique(), "maxlen": r.apply(lambda s: s.str.len().max()),
        "untrimmed": r.apply(lambda s: (s != s.str.strip()).sum()),
        "null_text": r.apply(lambda s: s.str.lower().isin(["nan","null","none","n/a","na","unknown"]).sum())}).to_string())
    k = PK[t]; dup = r[r[k].duplicated(keep=False)]
    print(f"PK {k}: distinct {r[k].nunique()} | extra rows {r[k].duplicated().sum()} | ids repeated {dup[k].nunique()} | "
          f"rows involved {len(dup)} | full-row dups {r.duplicated().sum()} | dups ignoring PK {r.drop(columns=k).duplicated().sum()} | "
          f"case-insensitive distinct {r[k].str.lower().nunique()}")
    if len(dup): print(dup.sort_values(k).head(8).to_string())
    for c in DATES[t]:
        print(f"DATE {c}: {d[c].min()} -> {d[c].max()} | unparseable {int((d[c].isna() & (r[c] != '')).sum())} | formats {r[c].map(shape).value_counts().to_dict()}")
    for c in r:
        if r[c].nunique() <= 40 and c not in DATES[t]: print(f"VALUES {c}: {r[c].value_counts().to_dict()}")
    for c in r:
        if c.endswith("_id"): print(f"ID FORMAT {c}: {r[c].map(shape).str.replace(r'[a9]', 'x', regex=True).value_counts().to_dict()}")
    num = d.select_dtypes("number")
    if num.shape[1]: print(num.describe(percentiles=[.5, .99]).T.to_string()); print("negatives", (num < 0).sum().to_dict())

a, s, f, k, c = (T[x] for x in PK)
h("foreign keys (orphans; join row counts)")
def fk(n, child, parent, key):
    p = parent.drop_duplicates(key); m = child.merge(p[[key]], on=key, how="inner")
    print(f"{n}: child {len(child)} -> inner join {len(m)} | orphans {(~child[key].isin(parent[key])).sum()} | parents with no child {(~parent[key].isin(child[key])).sum()} of {len(parent)}")
fk("subscriptions->accounts", s, a, "account_id"); fk("tickets->accounts", k, a, "account_id")
fk("churn_events->accounts", c, a, "account_id"); fk("usage->subscriptions", f, s, "subscription_id")

h("date logic")
sa = s.merge(a, on="account_id", suffixes=("", "_acc")); print("subs", len(s), "-> join accounts", len(sa))
print("start < signup:", (sa.start_date < sa.signup_date).sum(), "| end < start:", (s.end_date < s.start_date).sum(), "| end = start:", (s.end_date == s.start_date).sum())
ka = k.merge(a, on="account_id"); print("tickets", len(k), "-> join accounts", len(ka))
print("ticket before signup:", (ka.submitted_at < ka.signup_date).sum(), "| closed < submitted:", (k.closed_at < k.submitted_at).sum())
print("submitted_at with non-midnight time:", (k.submitted_at.dt.normalize() != k.submitted_at).sum())
hrs = (k.closed_at - k.submitted_at).dt.total_seconds()/3600
print("resolution_time mismatch vs dates:", ((hrs - k.resolution_time_hours).abs() > .01).sum(), "| first response later than close:", (k.first_response_time_minutes > k.resolution_time_hours*60).sum())
ca = c.merge(a, on="account_id"); print("churn", len(c), "-> join accounts", len(ca)); print("churn before signup:", (ca.churn_date < ca.signup_date).sum(), "| same day:", (ca.churn_date == ca.signup_date).sum())
fs = f.merge(s, on="subscription_id"); print("usage", len(f), "-> join subs", len(fs))
print("usage before sub start:", (fs.usage_date < fs.start_date).sum(), "| usage after sub end:", (fs.usage_date > fs.end_date).sum(), "| usage within the sub's dates:", ((fs.usage_date >= fs.start_date) & ~(fs.usage_date > fs.end_date)).sum())

h("subscriptions field logic")
print("churn_flag x end_date null:\n", pd.crosstab(s.churn_flag, s.end_date.isna()))
print("arr != 12*mrr:", (s.arr_amount != 12*s.mrr_amount).sum(), "| is_trial x mrr=0:\n", pd.crosstab(s.is_trial, s.mrr_amount == 0))
paid = s[s.mrr_amount > 0]; print("mrr/seat by plan (paid):\n", (paid.mrr_amount/paid.seats).groupby(paid.plan_tier).agg(["count","min","median","max"]))
print("upgrade & downgrade both true:", (s.upgrade_flag & s.downgrade_flag).sum())
op = s[s.end_date.isna()].groupby("account_id").size(); print("accounts with >1 open sub:", (op > 1).sum(), "| max open per account:", op.max(), "| accounts with an open sub:", len(op))
print("subs per account:", s.groupby("account_id").size().describe()[["min","50%","max"]].to_dict())
print("account seats != any sub seats:", (~sa.assign(m=sa.seats == sa.seats_acc).groupby("account_id").m.any()).sum())
first = sa.sort_values(["start_date","subscription_id"]).groupby("account_id").first()
print("account plan_tier != first sub plan_tier:", (first.plan_tier != first.plan_tier_acc).sum(), "of", len(first))

h("three churn definitions, account level")
A = a.set_index("account_id"); x = pd.DataFrame({"acct_flag": A.churn_flag, "has_event": A.index.isin(c.account_id), "has_churned_sub": A.index.isin(s[s.churn_flag].account_id), "has_open_sub": A.index.isin(op.index)})
print(x.value_counts().sort_index().to_string()); print(x.sum().to_dict())
n = c.groupby("account_id").size(); print("accounts with >1 churn event:", (n > 1).sum(), "| max", n.max(), "| same account+date repeated:", c.duplicated(["account_id","churn_date"]).sum())
cc = c.sort_values(["account_id","churn_date"]); prior = cc.groupby("account_id").cumcount() > 0
print("is_reactivation x has an earlier event:\n", pd.crosstab(cc.is_reactivation, prior))
ends = s[s.end_date.notna()][["account_id","end_date"]].drop_duplicates(); mm = c.merge(ends, left_on=["account_id","churn_date"], right_on=["account_id","end_date"], how="left")
print("churn rows", len(c), "-> left join sub ends", len(mm), "| churn_date equals a sub end_date:", mm.end_date.notna().sum())
print("refund > 0:", (c.refund_amount_usd > 0).sum(), "| refund = 0:", (c.refund_amount_usd == 0).sum())

h("other")
print("usage dup on sub+date+feature:", f.duplicated(["subscription_id","usage_date","feature_name"]).sum(), "| features flagged both beta & non-beta:", (f.groupby("feature_name").is_beta_feature.nunique() > 1).sum(), "of", f.feature_name.nunique())
print("usage_count=0:", (f.usage_count == 0).sum(), "| duration=0:", (f.usage_duration_secs == 0).sum(), "| errors > count:", (f.error_count > f.usage_count).sum())
print("duplicate account_name:", a.account_name.duplicated().sum(), "| satisfaction scores non-integer:", ((k.satisfaction_score % 1) > 0).sum())
print("refund >2 decimals:", raw["churn_events"].refund_amount_usd.str.match(r".*\.\d{3,}").sum())

print("(usage_id, subscription_id) duplicates:", f.duplicated(["usage_id","subscription_id"]).sum())
print("subs identical except subscription_id:\n", s[s.drop(columns="subscription_id").duplicated(keep=False)].sort_values(["account_id","start_date"]).to_string())
fsub = s.groupby("account_id").start_date.min(); print("churn event before account's first sub start:", (c.churn_date < c.account_id.map(fsub)).sum(), "of", len(c))
print("subs with plan_tier != account plan_tier:", (sa.plan_tier != sa.plan_tier_acc).sum(), "of", len(sa))
print("is_trial=True accounts holding a paid sub:", a[a.is_trial].account_id.isin(paid.account_id).sum(), "of", a.is_trial.sum())
t1 = a[a.is_trial == False]; print("open trial subs:", (s.is_trial & s.end_date.isna()).sum(), "of", s.is_trial.sum())
for fl in ["upgrade", "downgrade"]:
    ok = 0; e = c[c[f"preceding_{fl}_flag"]]; u = s[s[f"{fl}_flag"]]
    for r in e.itertuples():
        d0 = u.loc[u.account_id == r.account_id, "start_date"]; ok += ((d0 <= r.churn_date) & (d0 >= r.churn_date - pd.Timedelta(days=90))).any()
    print(f"preceding_{fl}_flag=True: {len(e)} | backed by a {fl}_flag sub started in prior 90d: {ok}")
print("reason vs feedback:\n", pd.crosstab(c.reason_code, c.feedback_text.fillna("(null)")))
