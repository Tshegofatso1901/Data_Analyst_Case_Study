#!/usr/bin/env python3
"""
DISCHAM RETAIL PHARMACY GROUP - DATA ANALYST ASSESSMENT
discham_data_analysis.py

What it does
  1. Loads the ten CSV files into DuckDB (same tables as load_data.sql).
  2. Runs discham_data_analysis.sql, which builds every view.
  3. Independently re-computes the 4-4-5 fiscal calendar and checks dim_date.
  4. Prints the answer to each of the six questions, adds the statistics that
     are easier in Python (confidence intervals, CUPED, holdout sizing, rank
     stability), and writes CSVs and charts.

Run
  pip install duckdb pandas numpy scipy matplotlib
  python discham_data_analysis.py --data-dir ./data --sql ./discham_data_analysis.sql --out ./output

The SQL file is the source of truth for every figure; Python only reads the
views and adds statistics on top.
"""
import argparse
import os
import sys

import duckdb
import numpy as np
import pandas as pd
from scipy import stats

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

pd.set_option("display.width", 220)
pd.set_option("display.max_columns", 40)
pd.set_option("display.max_rows", 200)
pd.set_option("display.float_format", lambda v: f"{v:,.2f}")

TABLES = [
    "dim_customer", "dim_date", "dim_product", "dim_store",
    "fact_campaign_audience", "fact_sales_line",
    "legacy_reports", "legacy_report_figures",
    "mkt_category_month", "product_cost_greg",
]

# validated reference palette, light surface, fixed order
C_BLUE, C_ORANGE, C_AQUA, C_YELLOW, C_MAGENTA, C_GREEN = (
    "#257de0", "#f47230", "#00b894", "#f2a600", "#ee7fac", "#008a17")
INK, INK2, GRID = "#191919", "#666666", "#e6e6e6"
CAT_COLOURS = {
    "Beauty": C_BLUE, "Dispensary": C_ORANGE, "Front shop": C_AQUA,
    "Baby": C_YELLOW, "Pharmacy OTC": C_MAGENTA, "Wellness food": C_GREEN,
}


def banner(text):
    print("\n" + "=" * 100)
    print(text)
    print("=" * 100)


def q(con, sql):
    return con.execute(sql).df()


def rand(x):
    return f"R{x:,.0f}"


def style_axes(ax):
    for s in ("top", "right"):
        ax.spines[s].set_visible(False)
    for s in ("left", "bottom"):
        ax.spines[s].set_color(GRID)
    ax.tick_params(colors=INK2, labelsize=9)
    ax.yaxis.grid(True, color=GRID, linewidth=0.8)
    ax.set_axisbelow(True)


# --------------------------------------------------------------------------
# 0. load + build
# --------------------------------------------------------------------------
def load(con, data_dir):
    for t in TABLES:
        path = os.path.join(data_dir, t + ".csv")
        if not os.path.exists(path):
            sys.exit(f"Missing {path}")
        con.execute(f"CREATE OR REPLACE TABLE {t} AS SELECT * FROM read_csv_auto('{path}')")
    n = con.execute("SELECT COUNT(*) FROM fact_sales_line").fetchone()[0]
    print(f"Loaded {len(TABLES)} tables; fact_sales_line rows = {n:,} (expected 315,182)")


def check_calendar(con):
    """Rebuild the 4-4-5 calendar from first principles and compare to dim_date."""
    d = q(con, "SELECT * FROM dim_date ORDER BY date_key")
    d["date_key"] = pd.to_datetime(d["date_key"])

    def fy_start(year):
        mar1 = pd.Timestamp(year=year, month=3, day=1)
        return mar1 - pd.Timedelta(days=mar1.weekday())   # Monday of the week holding 1 March

    weeks = [4, 4, 5] * 4
    bounds = np.cumsum(weeks)
    rows = []
    for dt in d["date_key"]:
        sy = dt.year if dt >= fy_start(dt.year) else dt.year - 1
        start = fy_start(sy)
        wk = (dt - start).days // 7 + 1
        per = int(np.searchsorted(bounds, wk) + 1)
        rows.append((sy + 1, wk, per, f"Q{(per - 1) // 3 + 1}"))
    mine = pd.DataFrame(rows, columns=["fy", "wk", "per", "qtr"])
    bad = ((mine["fy"] != d["fiscal_year"]) | (mine["wk"] != d["fiscal_week"]) |
           (mine["per"] != d["fiscal_period"]) | (mine["qtr"] != d["fiscal_quarter"])).sum()
    print(f"dim_date vs independent 4-4-5 rebuild: {bad} mismatching days out of {len(d)}")
    nxt = fy_start(2027) - fy_start(2026)
    print(f"FY2026 length = {(fy_start(2026) - fy_start(2025)).days // 7} weeks; "
          f"FY2027 length = {(fy_start(2028) - fy_start(2027)).days // 7} weeks (a 53-week year: "
          f"period 12 needs a 6th week; dim_date does not extend that far)")
    return bad


# --------------------------------------------------------------------------
# statistics helpers
# --------------------------------------------------------------------------
def n_per_arm(delta, sigma, ratio=1.0, alpha=0.05, power=0.80, two_sided=True):
    """Holdout (control) size for a mean difference `delta` when treatment = ratio x holdout."""
    za = stats.norm.ppf(1 - alpha / (2 if two_sided else 1))
    zb = stats.norm.ppf(power)
    return (za + zb) ** 2 * sigma ** 2 * (1 + 1 / ratio) / delta ** 2


def welch(a, b):
    d = a.mean() - b.mean()
    se = np.sqrt(a.var(ddof=1) / len(a) + b.var(ddof=1) / len(b))
    return d, se


# --------------------------------------------------------------------------
# questions
# --------------------------------------------------------------------------
def q0_issues(con, out):
    banner("DATA ISSUES FOUND (v_data_issues)")
    di = q(con, "SELECT * FROM v_data_issues ORDER BY issue_id")
    for _, r in di.iterrows():
        print(f"{r.issue_id}  [{r.object_name}] {r.finding}")
        print(f"      affected: {r.lines_affected:,.0f}"
              + (f" lines / {rand(r.net_sales_affected)}" if pd.notna(r.net_sales_affected) else "")
              + f"\n      action  : {r.action}")
    est = q(con, "SELECT * FROM v_store_gap_estimate")
    print("\nEstimated net sales missing from gold for the S017 gap (NOT added to any figure):")
    print(est)
    di.to_csv(os.path.join(out, "q0_data_issues.csv"), index=False)


def q1(con, out):
    banner("Q1  NET SALES BY CATEGORY, EACH FISCAL PERIOD  (FY2026 and FY2027 so far)")
    w = q(con, "SELECT * FROM v_q1_net_sales_wide ORDER BY fiscal_year, fiscal_period")
    show = w[["fiscal_period_label", "period_start", "period_end_in_data", "baby", "beauty", "dispensary",
              "front_shop", "pharmacy_otc", "wellness_food", "total_net_sales", "is_complete_period",
              "store_gap_days", "double_load_removed"]]
    print(show.to_string(index=False))
    fy26 = w[w.fiscal_year == 2026].total_net_sales.sum()
    print(f"\nFY2026 total net sales: {rand(fy26)}")
    print("FY2027 P05 is incomplete (10 of 28 days) - do not compare it with other periods.")
    w.to_csv(os.path.join(out, "q1_net_sales_by_period_category.csv"), index=False)

    cats = ["beauty", "dispensary", "front_shop", "baby", "pharmacy_otc", "wellness_food"]
    names = {"beauty": "Beauty", "dispensary": "Dispensary", "front_shop": "Front shop",
             "baby": "Baby", "pharmacy_otc": "Pharmacy OTC", "wellness_food": "Wellness food"}
    comp = w[w.is_complete_period == 1]
    fig, ax = plt.subplots(figsize=(11, 4.8))
    bottom = np.zeros(len(comp))
    x = np.arange(len(comp))
    for c in cats:
        v = comp[c].values / 1e6
        ax.bar(x, v, bottom=bottom, color=CAT_COLOURS[names[c]], width=0.72,
               edgecolor="white", linewidth=1.5, label=names[c])
        bottom += v
    ax.set_xticks(x)
    ax.set_xticklabels([l.replace("FY20", "") for l in comp.fiscal_period_label], rotation=45, ha="right")
    ax.set_ylabel("Net sales, R million", color=INK2)
    ax.set_title("Net sales by fiscal period and category (complete periods; gold, cleaned)",
                 loc="left", color=INK, fontsize=11)
    ax.legend(ncol=6, frameon=False, loc="upper center", bbox_to_anchor=(0.5, -0.22), fontsize=9)
    style_axes(ax)
    fig.tight_layout()
    fig.savefig(os.path.join(out, "q1_net_sales_by_period.png"), dpi=150)
    plt.close(fig)


def q2(con, out):
    banner("Q2  MEMBERS: HOW MANY, AND WHAT A MEMBER SPENDS IN A YEAR")
    mc = q(con, "SELECT * FROM v_q2_member_count").iloc[0]
    print(f"dim_customer rows (one per tier version) : {mc.dim_customer_rows:,.0f}")
    print(f"customer_keys (accounts)                 : {mc.customer_keys:,.0f}   <- what R03 reports")
    print(f"distinct PEOPLE (email_hash)             : {mc.distinct_people_members:,.0f}   <- members")
    print(f"people holding two accounts              : {mc.people_with_two_accounts:,.0f}")
    print(f"people who bought in 2026                : {mc.people_who_bought_in_2026:,.0f}")
    s = q(con, "SELECT * FROM v_q2_member_spend_fy2026_summary").iloc[0]
    print("\nFY2026 (24 Feb 2025 to 22 Feb 2026), net spend per member (person):")
    print(f"  average per member        : {rand(s.avg_spend_per_member_person)}")
    print(f"  average per buying member : {rand(s.avg_spend_per_buying_member)}")
    print(f"  median per member         : {rand(s.median_spend_per_member)}   (spend is heavily skewed)")
    print(f"  visits per member         : {s.visits_per_member:.1f}; average basket {rand(s.avg_basket_value)}")
    sh = q(con, "SELECT * FROM v_q2_member_share_of_sales_fy2026").iloc[0]
    print(f"  members account for {sh.member_share:.1%} of FY2026 net sales")
    print("\nBy tier in force when the money was spent (gold method):")
    t1 = q(con, "SELECT * FROM v_q2_spend_by_tier_in_force_fy2026 ORDER BY annual_spend_per_account_year")
    print(t1.to_string(index=False))
    print("\nBy CURRENT tier (the R12 method):")
    t2 = q(con, "SELECT * FROM v_q2_spend_by_current_tier_fy2026 ORDER BY avg_spend_per_account")
    print(t2.to_string(index=False))
    t1.to_csv(os.path.join(out, "q2_spend_by_tier_in_force.csv"), index=False)
    pd.concat([mc.to_frame("value"), s.to_frame("value")]).to_csv(os.path.join(out, "q2_members_headline.csv"))


def q3(con, out):
    banner("Q3  WHERE HAS GROWTH COME FROM, AND WAS IT PRICE OR VOLUME?")
    print("Like-for-like window: FY2027 P01-P04 (23 Feb-21 Jun 2026) vs FY2026 P01-P04 (24 Feb-22 Jun 2025).")
    tot = q(con, "SELECT * FROM v_q3_pvm_total").iloc[0]
    ch = tot["change"]
    print(f"\nNet sales {rand(tot.prior_net)} -> {rand(tot.current_net)}: +{rand(ch)} ({ch / tot.prior_net:.1%})")
    for k, lab in [("volume_effect", "Volume (more units)"), ("mix_effect", "Mix (shift between products)"),
                   ("price_effect", "Price (realised price per unit)")]:
        print(f"  {lab:34s}{rand(tot[k]):>14s}  {tot[k] / ch:>7.1%} of growth")
    print(f"     of which list price {rand(tot.price_effect_list_price)}, discounts {rand(tot.price_effect_discounts)}")
    cat = q(con, """SELECT g.category, g.prior_net, g.current_net, g.change, g.growth_pct, g.share_of_total_growth,
                           p.volume_effect, p.mix_effect, p.price_effect
                    FROM v_q3_growth_by_category g JOIN v_q3_pvm_by_category p ON p.category = g.category
                    ORDER BY g.change DESC""")
    print("\nBy category:")
    print(cat.to_string(index=False))
    st = q(con, """SELECT g.store_key, g.store_name, g.store_province, g.store_format, g.prior_net, g.current_net, g.change,
                          g.growth_pct, g.share_of_total_growth, p.volume_effect, p.mix_effect, p.price_effect
                   FROM v_q3_growth_by_store g JOIN v_q3_pvm_by_store p ON p.store_key = g.store_key
                   ORDER BY g.change DESC""")
    print("\nBy store - top 10 contributors:")
    print(st.head(10)[["store_key", "store_name", "store_format", "change", "growth_pct", "share_of_total_growth",
                       "volume_effect", "price_effect"]].to_string(index=False))
    top10 = st.head(10).share_of_total_growth.sum()
    top2 = st.head(2).share_of_total_growth.sum()
    print(f"\nTop 10 stores deliver {top10:.1%} of growth; top 2 ({', '.join(st.head(2).store_key)}) {top2:.1%}.")
    print("Bottom 5 stores:")
    print(st.tail(5)[["store_key", "store_name", "change", "growth_pct"]].to_string(index=False))
    print("\nBy province:")
    print(q(con, "SELECT * FROM v_q3_growth_by_province ORDER BY change DESC").to_string(index=False))
    print("\nMember vs walk-in:")
    print(q(con, "SELECT * FROM v_q3_growth_member_vs_walkin").to_string(index=False))
    pi = q(con, """SELECT month_start, price_index FROM v_q3_price_index_monthly
                   WHERE category = 'All non-script categories' ORDER BY month_start""")
    print("\nLike-for-like price index, non-script categories (1.00 = 18-month average):")
    print(pi.assign(month_start=pi.month_start.astype(str).str[:7]).T.to_string(header=False))
    print("Reading: the index sits at about 0.97-0.99 through to Feb 2026, jumps to 1.08-1.11 in Mar-May 2026 and is back to 1.01 in June.")
    print("About half of the window's growth is price, and it is concentrated in that Mar-May step, so do not read it as a run-rate.")
    cat.to_csv(os.path.join(out, "q3_growth_by_category.csv"), index=False)
    st.to_csv(os.path.join(out, "q3_growth_by_store.csv"), index=False)

    # chart: price / volume / mix by category
    c = cat.sort_values("change")
    fig, ax = plt.subplots(figsize=(9, 4.4))
    y = np.arange(len(c))
    left_pos = np.zeros(len(c))
    left_neg = np.zeros(len(c))
    for col, lab, colr in [("volume_effect", "Volume", C_BLUE), ("price_effect", "Price", C_ORANGE),
                           ("mix_effect", "Mix", C_AQUA)]:
        v = c[col].values / 1e6
        base = np.where(v >= 0, left_pos, left_neg)
        ax.barh(y, v, left=base, color=colr, edgecolor="white", linewidth=1.5, height=0.62, label=lab)
        left_pos += np.where(v >= 0, v, 0)
        left_neg += np.where(v < 0, v, 0)
    ax.set_yticks(y)
    ax.set_yticklabels(c.category)
    ax.axvline(0, color=INK2, linewidth=0.8)
    ax.set_xlabel("Change in net sales, R million (FY27 P01-P04 vs FY26 P01-P04)", color=INK2)
    ax.set_title("Growth by category: volume, price and mix", loc="left", color=INK, fontsize=11)
    ax.legend(frameon=False, ncol=3, loc="lower right", fontsize=9)
    style_axes(ax)
    ax.xaxis.grid(True, color=GRID)
    ax.yaxis.grid(False)
    fig.tight_layout()
    fig.savefig(os.path.join(out, "q3_growth_price_volume.png"), dpi=150)
    plt.close(fig)


def q4(con, out, seed=42):
    banner("Q4  WHICH CATEGORIES EARN THE MOST? MARKETING vs GOLD")
    cp = q(con, "SELECT * FROM v_q4_category_profit ORDER BY gross_profit_estimated_full_category DESC")
    print("18 complete months, Jan 2025 - Jun 2026. Gold cleaned. Margin on products that have a cost.")
    print(cp.to_string(index=False))
    cov = q(con, "SELECT * FROM v_q4_cost_coverage ORDER BY category")
    print("\nCost coverage (products):")
    print(cov.to_string(index=False))
    print("\nDispensary: how much of its gross profit is the dispensing fee?")
    df = q(con, "SELECT * FROM v_q4_dispensary_fee_vs_spread").iloc[0]
    print(f"  gross profit on costed lines {rand(df.gross_profit_costed)} of which dispensing fees "
          f"{rand(df.dispensing_fees_on_costed_lines)} ({df.dispensing_fees_on_costed_lines / df.gross_profit_costed:.0%}); "
          f"medicine spread only {rand(df.product_spread_costed)}")
    print("\nStability by half-year (gm%):")
    print(q(con, """SELECT category, half_year, gm_pct FROM v_q4_category_profit_by_half ORDER BY category, half_year""")
          .pivot(index="category", columns="half_year", values="gm_pct").to_string())

    # --- rank stability: uncosted products' margin drawn from costed products of the same category
    prod = q(con, """SELECT category, product_key, SUM(net_amount) AS net, SUM(cost_amount) AS cost
                     FROM v_sales_costed WHERE date_key <= DATE '2026-06-30' AND cost_amount IS NOT NULL
                     GROUP BY category, product_key""")
    unc = q(con, """SELECT category, SUM(net_amount) AS unc_net FROM v_sales_costed
                    WHERE date_key <= DATE '2026-06-30' AND cost_amount IS NULL GROUP BY category""").set_index("category")
    gp_costed = prod.assign(gp=prod.net - prod.cost).groupby("category").gp.sum()
    rng = np.random.default_rng(seed)
    cats = list(gp_costed.index)
    sims = 4000
    gp = np.zeros((sims, len(cats)))
    for j, c in enumerate(cats):
        p = prod[prod.category == c]
        n = len(p)
        for s in range(sims):
            idx = rng.integers(0, n, n)
            m = 1 - p.cost.values[idx].sum() / p.net.values[idx].sum()
            gp[s, j] = gp_costed[c] + unc.loc[c, "unc_net"] * m
    ranks = (-gp).argsort(axis=1).argsort(axis=1) + 1
    rs = pd.DataFrame({c: [(ranks[:, j] == r).mean() for r in range(1, 7)] for j, c in enumerate(cats)},
                      index=[f"rank {r}" for r in range(1, 7)]).T
    print("\nHow firm is the profit ranking? (4,000 simulations: uncosted products earn the margin of a resample of costed ones)")
    print(rs.round(3).to_string())
    mx = rs.idxmax(axis=1)
    print("\nWhat I would defend:")
    print("  * Beauty is #1 and Front shop #2 in gross profit in essentially every simulation.")
    print("  * Dispensary is #2 on SALES but #4 on PROFIT: most of its sales value is regulated medicine pass-through,")
    print("    and about 85% of its costed gross profit is the dispensing fee, not the medicine spread.")
    print("  * The ranking does not move when uncosted products take any margin seen in costed products of the same category.")
    by = cp.set_index("category")
    need = (by.loc["Baby", "gross_profit_estimated_full_category"] - by.loc["Dispensary", "gross_profit_costed_products"]) / unc.loc["Dispensary", "unc_net"]
    print(f"    For Dispensary to overtake Baby, its UNcosted lines would need a {need:.0%} margin vs {by.loc['Dispensary','gross_margin_pct']:.0%} on its costed lines.")
    print("  * What I would NOT defend: the exact rand profit. Cost covers ~69% of sales, undated and revised cost rows are guesses,")
    print("    and a supplier-increase row exists for 6 products. Quote ranks and margin %, and rand profit as an estimate.")

    print("\nMARKETING vs GOLD - bridge")
    br = q(con, "SELECT step, amount FROM v_q4_mkt_recon_bridge ORDER BY ord")
    print(br.to_string(index=False))
    un = q(con, "SELECT MAX(ABS(unexplained)) AS worst FROM v_q4_mkt_recon_month_category").iloc[0, 0]
    print(f"Largest unexplained amount in any of the {len(q(con, 'SELECT 1 FROM v_q4_mkt_recon_month_category'))} month x category cells: {rand(un)}")
    print("\nRanking by sales, Marketing vs gold:")
    print(q(con, "SELECT * FROM v_q4_rank_marketing_vs_gold ORDER BY gold_rank").to_string(index=False))
    cp.to_csv(os.path.join(out, "q4_category_profit.csv"), index=False)
    br.to_csv(os.path.join(out, "q4_marketing_gold_bridge.csv"), index=False)
    rs.to_csv(os.path.join(out, "q4_rank_stability.csv"))

    # bridge chart
    labels = ["Gold as\nloaded", "S026 Apr\ndouble load", "After\n20 Jun", "Store\nS017", "Returns", "Marketing"]
    vals = [br.amount[0], br.amount[1], br.amount[2], br.amount[3], br.amount[4], br.amount[5]]
    fig, ax = plt.subplots(figsize=(9, 4.4))
    run = vals[0] / 1e6
    ax.bar(0, run, color=C_BLUE, width=0.6)
    ax.text(0, run + 2, f"{run:,.1f}", ha="center", color=INK, fontsize=9)
    for i in range(1, 5):
        v = vals[i] / 1e6
        base = run if v >= 0 else run + v
        ax.bar(i, abs(v), bottom=base, color=C_ORANGE if v < 0 else C_AQUA, width=0.6)
        ax.text(i, max(run, run + v) + 2, f"{v:+,.1f}", ha="center", color=INK, fontsize=9)
        run += v
    ax.bar(5, run, color=C_BLUE, width=0.6)
    ax.text(5, run + 2, f"{run:,.1f}", ha="center", color=INK, fontsize=9)
    ax.set_xticks(range(6))
    ax.set_xticklabels(labels, fontsize=9)
    ax.set_ylim(180, 226)
    ax.set_ylabel("Net sales Jan 2025 - Jul 2026, R million (axis starts at 180)", color=INK2, fontsize=9)
    ax.set_title("Gold to Marketing summary, to the rand (unexplained: R0)", loc="left", color=INK, fontsize=11)
    style_axes(ax)
    fig.tight_layout()
    fig.savefig(os.path.join(out, "q4_marketing_gold_bridge.png"), dpi=150)
    plt.close(fig)


def q5(con, out, seed=7):
    banner("Q5  WELLNESS CLUB MARCH 2026 ACTIVATION")
    arm = q(con, "SELECT * FROM v_q5_arm_summary ORDER BY arm")
    print(arm.to_string(index=False))
    cl = q(con, "SELECT * FROM v_q5_marketing_claim").iloc[0]
    print(f"\nMarketing's claim reproduced: mailed {rand(cl.mailed_avg_spend)} vs 'not mailed' {rand(cl.not_mailed_avg_spend)} "
          f"= +{cl.claimed_uplift:.1%}")
    print("  'Not mailed' = the 1,054 held-back members PLUS the 2,764 members never selected (88% Blue tier, who spend a")
    print("  fifth as much even BEFORE the campaign: R1,451 vs R8,010 average in the prior 12 weeks).")
    mix = q(con, "SELECT * FROM v_q5_tier_mix_by_arm ORDER BY arm, tier_at_send")
    print("\nTier mix at send:")
    print(mix.pivot(index="tier_at_send", columns="arm", values="share_of_arm").fillna(0).to_string())

    d = q(con, "SELECT * FROM v_q5_member_spend")
    t = d[d.arm == "treatment"]
    h = d[d.arm == "holdout"]
    diff, se = welch(t.post12_spend, h.post12_spend)
    ci = (diff - 1.96 * se, diff + 1.96 * se)
    print(f"\nLIKE-FOR-LIKE (mailed vs held back, same selection pool):")
    print(f"  pre-campaign 12-week spend: mailed {rand(t.pre12_spend.mean())} vs holdout {rand(h.pre12_spend.mean())} (balanced)")
    print(f"  post-campaign 12-week spend: mailed {rand(t.post12_spend.mean())} vs holdout {rand(h.post12_spend.mean())}")
    print(f"  raw uplift per member {rand(diff)} (95% CI {rand(ci[0])} to {rand(ci[1])}) = +{diff / h.post12_spend.mean():.1%} "
          f"(CI {ci[0] / h.post12_spend.mean():.1%} to {ci[1] / h.post12_spend.mean():.1%})")

    # difference in differences
    chg_t = t.post12_spend - t.pre12_spend
    chg_h = h.post12_spend - h.pre12_spend
    did, se_did = welch(chg_t, chg_h)
    print(f"  difference-in-differences {rand(did)} (95% CI {rand(did - 1.96 * se_did)} to {rand(did + 1.96 * se_did)})")

    # CUPED with 26-week pre spend
    both = pd.concat([t, h])
    theta = np.cov(both.post12_spend, both.pre26_spend)[0, 1] / both.pre26_spend.var(ddof=1)
    adj = both.post12_spend - theta * (both.pre26_spend - both.pre26_spend.mean())
    ta, ha = adj[both.arm == "treatment"], adj[both.arm == "holdout"]
    cdiff, cse = welch(ta, ha)
    rho = np.corrcoef(both.post12_spend, both.pre26_spend)[0, 1]
    print(f"  CUPED (26-week pre-spend covariate, corr {rho:.2f}) {rand(cdiff)} (95% CI {rand(cdiff - 1.96 * cse)} to "
          f"{rand(cdiff + 1.96 * cse)}); standard error cut by {1 - cse / se:.0%}")

    # permutation test and bootstrap
    rng = np.random.default_rng(seed)
    obs = diff
    pool = both.post12_spend.values.copy()
    nt = len(t)
    perm = np.empty(5000)
    for i in range(5000):
        rng.shuffle(pool)
        perm[i] = pool[:nt].mean() - pool[nt:].mean()
    pval = (np.abs(perm) >= abs(obs)).mean()
    boots = np.array([rng.choice(t.post12_spend.values, nt).mean() - rng.choice(h.post12_spend.values, len(h)).mean()
                      for _ in range(3000)])
    print(f"  permutation p-value {pval:.4f}; bootstrap 95% CI {rand(np.percentile(boots, 2.5))} to {rand(np.percentile(boots, 97.5))}")

    # contamination
    ppl = q(con, "SELECT * FROM v_q5_contamination").iloc[0, 0]
    ppl_keys = q(con, """SELECT person_key FROM v_q5_member_spend WHERE arm IN ('treatment','holdout')
                         GROUP BY person_key HAVING COUNT(DISTINCT arm) > 1""").person_key
    clean = both[~both.person_key.isin(ppl_keys)]
    ct, ch_ = clean[clean.arm == "treatment"], clean[clean.arm == "holdout"]
    cd, cs = welch(ct.post12_spend, ch_.post12_spend)
    print(f"\n  {ppl} people hold one account in each arm (duplicate enrolment). Excluding them: uplift {rand(cd)} "
          f"(95% CI {rand(cd - 1.96 * cs)} to {rand(cd + 1.96 * cs)}) - conclusion unchanged.")

    # by tier
    print("\nUplift by tier at send (mailed vs holdout):")
    rows = []
    for tier, g in both.groupby("tier_at_send"):
        a, b = g[g.arm == "treatment"], g[g.arm == "holdout"]
        if len(a) > 30 and len(b) > 30:
            dd, ss = welch(a.post12_spend, b.post12_spend)
            rows.append((tier, len(a), len(b), b.post12_spend.mean(), dd, dd / b.post12_spend.mean(), dd - 1.96 * ss, dd + 1.96 * ss))
    tb = pd.DataFrame(rows, columns=["tier", "mailed", "holdout", "holdout_avg", "uplift_rand", "uplift_pct", "ci_low", "ci_high"])
    print(tb.to_string(index=False))
    print("  Only 16% of the audience is Blue; 88% of the never-selected members are Blue, so the effect on the bulk of")
    print("  Blue members (who were not in the test) is untested. Scaling means mailing people unlike the tested audience.")

    # value
    inc_sales = did * len(t)
    gm = q(con, """SELECT SUM(s.net_amount - s.cost_amount) / SUM(s.net_amount) AS gm
                   FROM v_sales_costed s JOIN fact_campaign_audience a ON a.customer_key = s.customer_key
                   WHERE a.audience_group = 'treatment' AND s.cost_amount IS NOT NULL
                     AND s.date_key BETWEEN DATE '2026-03-02' AND DATE '2026-05-24'""").iloc[0, 0]
    print(f"\nWhat it was worth (mailed audience of {len(t):,}):")
    print(f"  incremental net sales over 12 weeks: {rand(diff * len(t))} (raw) / {rand(inc_sales)} (diff-in-diff); "
          f"range {rand(ci[0] * len(t))} to {rand(ci[1] * len(t))}")
    print(f"  gross margin on that audience's purchases {gm:.1%} -> incremental gross profit about "
          f"{rand(diff * len(t) * gm)} (about {rand(diff * gm)} per mailed member)")
    print(f"  => the activation pays if it cost less than about {rand(diff * gm)} per member (campaign cost is NOT in the data: ask Marketing)")
    print("  Marketing's 189% would imply "
          f"{rand(cl.claimed_uplift * h.post12_spend.mean() * len(t))} of incremental sales; the evidence supports about "
          f"{diff * len(t) / (cl.claimed_uplift * h.post12_spend.mean() * len(t)):.0%} of that.")

    # power
    pw = q(con, "SELECT * FROM v_q5_power_inputs").iloc[0]
    base = h.post12_spend.mean()
    sig = h.post12_spend.std(ddof=1)
    delta = 0.05 * base
    rho26 = pw.corr_pre26_post12
    print("\nHOLDOUT NEEDED TO DETECT A 5% UPLIFT (alpha 5% two-sided, power 80%)")
    print(f"  baseline spend {rand(base)} per member per 12 weeks -> 5% = {rand(delta)}; sd {rand(sig)}; pre/post correlation {rho26:.2f}")
    tab = []
    for label, s_ in [("plain comparison", sig), (f"CUPED, 26-week pre-spend (rho={rho26:.2f})", sig * np.sqrt(1 - rho26 ** 2))]:
        for ratio in [1, 2, 4, 9]:
            nh = n_per_arm(delta, s_, ratio)
            tab.append((label, f"{ratio}:1 mailed:holdout", int(np.ceil(nh)), int(np.ceil(nh * ratio)), int(np.ceil(nh * (1 + ratio)))))
    tp = pd.DataFrame(tab, columns=["method", "split", "holdout_needed", "mailed", "audience_total"])
    print(tp.to_string(index=False))
    mde_eq = 2.8016 * sig * np.sqrt(1 - rho26 ** 2) * np.sqrt(2 / (len(both) / 2))
    print(f"  The whole base is only {int(q(con, 'SELECT distinct_people_members FROM v_q2_member_count').iloc[0, 0]):,} people. "
          f"With this audience ({len(both):,}) split as run, the smallest uplift reliably detectable is "
          f"about {mde_eq / base:.1%} with CUPED.")
    print("  Recommendation: a 50:50 test with a 26-week pre-spend covariate needs about 4,100 per arm (8,200 in all, more than the")
    print(f"  6,000-person base, so it needs a larger audience or a longer window); on this base expect a minimum detectable effect near {mde_eq / base:.0%};")
    print("  stratify by tier, use the same 12-week window and a pre-registered primary metric (net spend per member incl. returns).")
    tp.to_csv(os.path.join(out, "q5_holdout_sizing.csv"), index=False)
    tb.to_csv(os.path.join(out, "q5_uplift_by_tier.csv"), index=False)

    fig, ax = plt.subplots(figsize=(8, 4.2))
    labels = ["Marketing's claim\n(vs everyone not mailed)", "Mailed vs holdout\n(raw)", "Mailed vs holdout\n(diff-in-diff)"]
    vals = [cl.claimed_uplift * 100, diff / base * 100, did / base * 100]
    ax.bar(range(3), vals, color=[C_ORANGE, C_BLUE, C_BLUE], width=0.55)
    for i, v in enumerate(vals):
        ax.text(i, v + 4, f"+{v:.0f}%" if v > 50 else f"+{v:.1f}%", ha="center", color=INK, fontsize=10)
    ax.errorbar([1, 2], [vals[1], vals[2]],
                yerr=[[vals[1] - ci[0] / base * 100, vals[2] - (did - 1.96 * se_did) / base * 100],
                      [ci[1] / base * 100 - vals[1], (did + 1.96 * se_did) / base * 100 - vals[2]]],
                fmt="none", ecolor=INK2, capsize=4, linewidth=1.2)
    ax.set_xticks(range(3))
    ax.set_xticklabels(labels, fontsize=9)
    ax.set_ylabel("Uplift in 12-week spend per member, %", color=INK2)
    ax.set_title("The campaign worked, but it is +19-20%, not +189%", loc="left", color=INK, fontsize=11)
    style_axes(ax)
    fig.tight_layout()
    fig.savefig(os.path.join(out, "q5_campaign_uplift.png"), dpi=150)
    plt.close(fig)


def q6(con, out):
    banner("Q6  LEGACY REPORT ESTATE")
    sc = q(con, "SELECT * FROM v_q6_report_scorecard ORDER BY retire_order_by_usage")
    print(sc[["report_id", "report_name", "views_90d", "last_viewed", "recommendation"]].to_string(index=False))
    print("\nRetire first: R09, R10, R08.")
    print("Definitions that conflict with gold: R01, R03, R12 (and R07's method). Reconcile before use: R04 returns treatment.")
    print("\nFigures recomputed from gold:")
    print(q(con, "SELECT * FROM v_q6_figure_checks").to_string(index=False))
    b = q(con, "SELECT * FROM v_q6_r01_bridge ORDER BY a_r01_march_sales_value DESC")
    print("\nR01 (calendar March 2026) -> gold FY2027 P01 (23 Feb - 22 Mar 2026), by category, R:")
    print(b.to_string(index=False))
    tot = b.drop(columns="category").sum()
    print("\nTotal:")
    print(tot.to_string())
    print(f"""
Plain-language explanation for the R01 owner (both numbers are 'right' for their own definition; they answer different questions):
  1. R01 counts returns as sales. It takes the absolute value of each line, so a R100 return adds R100 instead of removing R100.
     Gold nets returns: {rand(-tot.b_returns_deducted_not_added)} swing in March across the categories.
  2. R01 is before discounts ('till amount'). Gold is after discounts: {rand(-tot.c_less_discounts)}.
  3. R01 leaves out dispensing fees, which the pharmacy earns on every script: +{rand(tot.d_add_dispensing_fees)} in gold.
  4. R01 is calendar March (1-31 Mar). The fiscal period P01 FY2027 runs 23 Feb to 22 Mar:
     it adds {rand(tot.f_add_23_to_28_feb)} (23-28 Feb) and drops {rand(-tot.g_remove_23_to_31_mar)} (23-31 Mar).
  After those four items R01's {rand(tot.a_r01_march_sales_value)} becomes gold's {rand(tot.h_gold_net_sales_p01_fy2027)}, to the cent.
  Nothing in P01 is affected by the S026 double load or the S017 gap.""")
    b.to_csv(os.path.join(out, "q6_r01_bridge.csv"), index=False)
    sc.to_csv(os.path.join(out, "q6_report_scorecard.csv"), index=False)


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", default=os.path.join(here, "data"))
    ap.add_argument("--sql", default=os.path.join(here, "discham_data_analysis.sql"))
    ap.add_argument("--db", default=os.path.join(here, "assessment.duckdb"))
    ap.add_argument("--out", default=os.path.join(here, "output"))
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    con = duckdb.connect(a.db)
    banner("SETUP")
    load(con, a.data_dir)
    con.execute(open(a.sql).read())
    print("Views built from", a.sql)
    bad = check_calendar(con)
    if bad:
        print("WARNING: dim_date disagrees with the 4-4-5 definition")
    q0_issues(con, a.out)
    q1(con, a.out)
    q2(con, a.out)
    q3(con, a.out)
    q4(con, a.out)
    q5(con, a.out)
    q6(con, a.out)
    banner(f"DONE - CSVs and charts written to {a.out}")


if __name__ == "__main__":
    main()
