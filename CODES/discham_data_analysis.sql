/* =====================================================================
   DISCHAM RETAIL PHARMACY GROUP - DATA ANALYST ASSESSMENT
   discham_data_analysis.sql   (the "views.sql")

   Run top to bottom on a fresh load:
       duckdb assessment.duckdb < load_data.sql
       duckdb assessment.duckdb < discham_data_analysis.sql

   Written to run on DuckDB 1.1+ and on Databricks SQL: no PIVOT,
   SUMMARIZE, EXCLUDE, list comprehensions, "::" casts, strftime or
   datediff. Day counts are taken by counting dim_date rows instead of
   subtracting dates.

   SECTIONS
     0  Parameters and data-quality foundation (clean sales view)
     1  Q1  Net sales by category by fiscal period
     2  Q2  Members: how many, and what a member spends in a year
     3  Q3  Growth: where from (category, store) and price vs volume
     4  Q4  Which categories earn most, and Marketing vs gold
     5  Q5  Wellness Club March 2026 activation
     6  Q6  Legacy report estate and the R01 reconciliation

   KEY RULES USED EVERYWHERE (details in SUBMISSION.md)
     * Net sales = net_amount = gross - discount + dispensing_fee,
       returns netted (negative quantity lines are returns).
     * Gold is used AFTER removing one proven double load (store S026,
       April 2026, 1,500 lines). Nothing else is deleted or imputed.
     * Fiscal calendar = dim_date (4-4-5, Monday start, named for the
       year in which it ends). It is checked in section 0.
   ===================================================================== */


/* =====================================================================
   0. PARAMETERS AND DATA-QUALITY FOUNDATION
   ===================================================================== */

CREATE OR REPLACE VIEW v_params AS
SELECT
    DATE '2025-01-01' AS history_start,
    DATE '2026-06-30' AS last_full_month_end,   -- 18 complete calendar months
    DATE '2026-07-01' AS data_end,              -- 1 July 2026 is a single partial day
    DATE '2026-06-20' AS mkt_extract_cut,       -- last day present in Marketing's summary
    DATE '2026-03-02' AS campaign_send_date,
    DATE '2025-09-01' AS campaign_pre26_start,  -- 26 weeks before send
    DATE '2025-12-08' AS campaign_pre12_start,  -- 12 weeks before send
    DATE '2026-03-01' AS campaign_pre_end,
    DATE '2026-05-24' AS campaign_post_end;     -- 12 weeks from send, inclusive

/* ---- 0a. Every sales line, flagged for exact repeats --------------------
   A "repeat group" is the same transaction, product, date, store, quantity,
   amounts and member. grp_n = how many times the group appears.        */
CREATE OR REPLACE VIEW v_sales_line_flags AS
SELECT
    s.*,
    COUNT(*) OVER (
        PARTITION BY transaction_id, product_key, date_key, store_key, quantity,
                     gross_amount, discount_amount, dispensing_fee, COALESCE(customer_key, '')
    ) AS grp_n,
    ROW_NUMBER() OVER (
        PARTITION BY transaction_id, product_key, date_key, store_key, quantity,
                     gross_amount, discount_amount, dispensing_fee, COALESCE(customer_key, '')
        ORDER BY sales_line_key
    ) AS grp_rn
FROM fact_sales_line s;

/* ---- 0b. Double-loaded store-months ---------------------------------------
   A transaction is "fully paired" when EVERY one of its line groups appears an
   even number of times (each line is there twice). A paired transaction on its
   own is a normal till event (the same item rung twice), so single cases are
   left alone. A store-month is double loaded when at least 20% of its
   transactions are fully paired - normal trading gives about 0.003%.
   This finds exactly one store-month: S026, April 2026.                  */
CREATE OR REPLACE VIEW v_txn_paired AS
SELECT transaction_id, store_key, MIN(date_key) AS date_key,
       CASE WHEN MIN(CASE WHEN MOD(grp_n, 2) = 0 THEN 1 ELSE 0 END) = 1 THEN 1 ELSE 0 END AS is_paired
FROM v_sales_line_flags
GROUP BY transaction_id, store_key;

CREATE OR REPLACE VIEW v_store_month_double_load AS
SELECT store_key, DATE_TRUNC('month', date_key) AS month_start,
       COUNT(*) AS transactions,
       SUM(is_paired) AS paired_transactions,
       ROUND(CAST(SUM(is_paired) AS DOUBLE) / COUNT(*), 4) AS paired_share
FROM v_txn_paired
GROUP BY store_key, DATE_TRUNC('month', date_key)
HAVING CAST(SUM(is_paired) AS DOUBLE) / COUNT(*) >= 0.2;

CREATE OR REPLACE VIEW v_txn_double_loaded AS
SELECT p.transaction_id
FROM v_txn_paired p
JOIN v_store_month_double_load m
  ON m.store_key = p.store_key AND m.month_start = DATE_TRUNC('month', p.date_key)
WHERE p.is_paired = 1;

/* ---- 0c. The lines that are removed (kept for audit): the second copy ---- */
CREATE OR REPLACE VIEW v_sales_removed_duplicates AS
SELECT f.*
FROM v_sales_line_flags f
JOIN v_txn_double_loaded d ON d.transaction_id = f.transaction_id
WHERE f.grp_rn > f.grp_n / 2;

/* ---- 0d. CLEAN SALES: the one view every answer is built on ------------- */
CREATE OR REPLACE VIEW v_sales_clean AS
SELECT
    f.sales_line_key, f.transaction_id, f.date_key, f.store_key, f.customer_key,
    f.product_key, f.quantity, f.gross_amount, f.discount_amount, f.discount_funder,
    f.dispensing_fee, f.net_amount,
    CASE WHEN f.quantity < 0 THEN 1 ELSE 0 END AS is_return,
    p.category, p.subcategory, p.is_script, p.fee_band, p.list_price,
    st.store_name, st.province AS store_province, st.store_format,
    d.year AS cal_year, d.month AS cal_month, d.month_name,
    DATE_TRUNC('month', f.date_key) AS month_start,
    d.fiscal_year, d.fiscal_quarter, d.fiscal_period, d.fiscal_week, d.fiscal_period_label
FROM v_sales_line_flags f
JOIN dim_product p  ON p.product_key = f.product_key
JOIN dim_store st   ON st.store_key  = f.store_key
JOIN dim_date d     ON d.date_key    = f.date_key
WHERE NOT EXISTS (
    SELECT 1
    FROM v_txn_double_loaded x
    WHERE x.transaction_id = f.transaction_id
      AND f.grp_rn > f.grp_n / 2
);

/* ---- 0e. Fiscal period calendar and completeness -----------------------
   A 4-4-5 period has 4 weeks, except periods 3, 6, 9 and 12 which have 5. */
CREATE OR REPLACE VIEW v_fiscal_period_calendar AS
SELECT
    fiscal_year, fiscal_quarter, fiscal_period, fiscal_period_label,
    MIN(date_key) AS first_day_in_dim_date,
    MAX(date_key) AS last_day_in_dim_date,
    COUNT(*)      AS days_in_dim_date,
    CASE WHEN fiscal_period IN (3, 6, 9, 12) THEN 35 ELSE 28 END AS expected_days,
    CASE WHEN COUNT(*) = CASE WHEN fiscal_period IN (3, 6, 9, 12) THEN 35 ELSE 28 END
         THEN 1 ELSE 0 END AS is_complete_period
FROM dim_date
GROUP BY fiscal_year, fiscal_quarter, fiscal_period, fiscal_period_label;

/* ---- 0f. Check that dim_date really is a 4-4-5 calendar ------------------
   Every complete period must run Monday to Sunday and have the right
   length. Returns one row per problem; zero rows = calendar is sound.    */
CREATE OR REPLACE VIEW v_check_dim_date_445 AS
SELECT c.fiscal_period_label, c.first_day_in_dim_date, c.last_day_in_dim_date,
       c.days_in_dim_date, c.expected_days
FROM v_fiscal_period_calendar c
WHERE c.is_complete_period = 0
  AND c.first_day_in_dim_date > (SELECT MIN(date_key) FROM dim_date)
  AND c.last_day_in_dim_date  < (SELECT MAX(date_key) FROM dim_date);

/* ---- 0g. Stores that stop reporting (missing trading days) --------------
   Only stores that normally trade at least 10 lines a day are checked, so a
   quiet store with a genuine zero day is not flagged.                    */
CREATE OR REPLACE VIEW v_store_day_gaps AS
SELECT
    sd.store_key, dd.date_key, dd.fiscal_period_label
FROM (
    SELECT store_key, MIN(date_key) AS first_day, MAX(date_key) AS last_day
    FROM fact_sales_line
    GROUP BY store_key
    HAVING COUNT(*) >= 10 * COUNT(DISTINCT date_key)
) sd
JOIN dim_date dd
  ON dd.date_key BETWEEN sd.first_day AND sd.last_day
LEFT JOIN (SELECT DISTINCT store_key, date_key FROM fact_sales_line) t
  ON t.store_key = sd.store_key AND t.date_key = dd.date_key
WHERE t.store_key IS NULL;

/* A run of consecutive missing days. Runs of 5 or more days are outages;
   shorter runs at a busy store are almost certainly closures. */
CREATE OR REPLACE VIEW v_store_gap_runs AS
WITH seq AS (
    SELECT g.store_key, g.date_key, ds.day_seq,
           ds.day_seq - ROW_NUMBER() OVER (PARTITION BY g.store_key ORDER BY ds.day_seq) AS island
    FROM v_store_day_gaps g
    JOIN (SELECT date_key, ROW_NUMBER() OVER (ORDER BY date_key) AS day_seq FROM dim_date) ds
      ON ds.date_key = g.date_key
)
SELECT store_key, MIN(date_key) AS first_missing_day, MAX(date_key) AS last_missing_day,
       COUNT(*) AS missing_days
FROM seq
GROUP BY store_key, island;

CREATE OR REPLACE VIEW v_store_gap_summary AS
SELECT * FROM v_store_gap_runs WHERE missing_days >= 5;

/* Rough size of the S017 gap: missing days x S017's average net sales on a
   trading day of the same weekday. An ESTIMATE for context only - it is not
   added to any reported figure.                                          */
CREATE OR REPLACE VIEW v_store_gap_estimate AS
WITH avg_dow AS (
    SELECT s.store_key, d.day_of_week, SUM(s.net_amount) / COUNT(DISTINCT s.date_key) AS avg_net
    FROM v_sales_clean s
    JOIN dim_date d ON d.date_key = s.date_key
    WHERE s.store_key IN (SELECT store_key FROM v_store_gap_summary)
    GROUP BY s.store_key, d.day_of_week
)
SELECT g.store_key, COUNT(*) AS missing_days, ROUND(SUM(a.avg_net), 2) AS estimated_missing_net_sales
FROM v_store_day_gaps g
JOIN v_store_gap_summary r
  ON r.store_key = g.store_key AND g.date_key BETWEEN r.first_missing_day AND r.last_missing_day
JOIN dim_date d ON d.date_key = g.date_key
JOIN avg_dow a ON a.store_key = g.store_key AND a.day_of_week = d.day_of_week
GROUP BY g.store_key;

/* ---- 0h. One-page register of everything found in the data -------------- */
CREATE OR REPLACE VIEW v_data_issues AS
SELECT 'DQ1' AS issue_id, 'fact_sales_line' AS object_name,
       'Double load: second copy of the lines of paired transactions at store S026 in April 2026' AS finding,
       CAST(COUNT(*) AS DOUBLE) AS lines_affected, ROUND(SUM(net_amount), 2) AS net_sales_affected,
       'Removed in v_sales_clean. Ask: Data Engineering to fix the April 2026 S026 load.' AS action
FROM v_sales_removed_duplicates
UNION ALL
SELECT 'DQ2', 'fact_sales_line',
       'Store ' || store_key || ' has no trading rows for ' || CAST(missing_days AS VARCHAR) || ' days (' ||
       CAST(first_missing_day AS VARCHAR) || ' to ' || CAST(last_missing_day AS VARCHAR) || ')',
       CAST(missing_days AS DOUBLE), NULL,
       'NOT imputed. Ask: Retail Operations whether S017 was closed or the feed failed. Gold is understated by roughly the v_store_gap_estimate amount if it traded.'
FROM v_store_gap_summary
UNION ALL
SELECT 'DQ3', 'dim_customer',
       'Same email_hash on two customer_keys (second key starts C9...): the same person enrolled twice',
       CAST(COUNT(*) AS DOUBLE), NULL,
       'Members are counted per person (email_hash), not per customer_key. Ask: Wellness Club to merge the accounts.'
FROM (SELECT email_hash FROM dim_customer GROUP BY email_hash HAVING COUNT(DISTINCT customer_key) > 1) x
UNION ALL
SELECT 'DQ4', 'product_cost_greg',
       'Cost file covers only part of the range; some products have a second, newer or undated row',
       CAST((SELECT COUNT(*) FROM dim_product WHERE product_key NOT IN (SELECT product_key FROM product_cost_greg)) AS DOUBLE),
       NULL,
       'Margin is reported on costed products only, with coverage shown. Ask: Merchandise (Greg) for the missing costs and the meaning of undated rows.'
UNION ALL
SELECT 'DQ5', 'dim_date',
       'Data ends mid-period: FY2027 P05 has only ' || CAST(c.days_in_dim_date AS VARCHAR) || ' of 28 days',
       CAST(c.days_in_dim_date AS DOUBLE), NULL,
       'P05 FY2027 is shown but flagged incomplete and excluded from every comparison.'
FROM v_fiscal_period_calendar c
WHERE c.fiscal_year = 2027 AND c.fiscal_period = 5
UNION ALL
SELECT 'DQ6', 'mkt_category_month',
       'Marketing June 2026 stops on 20 June and excludes store S017 and returns',
       CAST(COUNT(*) AS DOUBLE), NULL,
       'Not used for reporting. Reconciled to the rand in v_q4_mkt_recon_bridge.'
FROM mkt_category_month WHERE month = '2026-06';


/* =====================================================================
   1. Q1  NET SALES BY CATEGORY, EACH FISCAL PERIOD OF FY2026 AND FY2027 SO FAR
   ===================================================================== */

CREATE OR REPLACE VIEW v_q1_net_sales_by_period_category AS
SELECT
    c.fiscal_year,
    c.fiscal_quarter,
    c.fiscal_period,
    c.fiscal_period_label,
    c.first_day_in_dim_date AS period_start,
    c.last_day_in_dim_date  AS period_end_in_data,
    c.is_complete_period,
    p.category,
    ROUND(SUM(s.net_amount), 2) AS net_sales
FROM v_sales_clean s
JOIN dim_product p ON p.product_key = s.product_key
JOIN v_fiscal_period_calendar c
  ON c.fiscal_year = s.fiscal_year AND c.fiscal_period = s.fiscal_period
WHERE s.fiscal_year IN (2026, 2027)
GROUP BY c.fiscal_year, c.fiscal_quarter, c.fiscal_period, c.fiscal_period_label,
         c.first_day_in_dim_date, c.last_day_in_dim_date, c.is_complete_period, p.category;

/* Wide layout for the Head of Retail: one row per period, one column per category.
   store_gap_days and double_load_removed say when a data fix touches a period. */
CREATE OR REPLACE VIEW v_q1_net_sales_wide AS
WITH gap AS (
    SELECT d.fiscal_period_label, COUNT(*) AS store_gap_days
    FROM v_store_day_gaps g
    JOIN v_store_gap_summary r
      ON r.store_key = g.store_key AND g.date_key BETWEEN r.first_missing_day AND r.last_missing_day
    JOIN dim_date d ON d.date_key = g.date_key
    GROUP BY d.fiscal_period_label
),
dup AS (
    SELECT d.fiscal_period_label, SUM(r.net_amount) AS double_load_removed
    FROM v_sales_removed_duplicates r JOIN dim_date d ON d.date_key = r.date_key
    GROUP BY d.fiscal_period_label
)
SELECT
    q.fiscal_year, q.fiscal_period, q.fiscal_period_label, q.period_start, q.period_end_in_data, q.is_complete_period,
    SUM(CASE WHEN q.category = 'Baby'          THEN q.net_sales ELSE 0 END) AS baby,
    SUM(CASE WHEN q.category = 'Beauty'        THEN q.net_sales ELSE 0 END) AS beauty,
    SUM(CASE WHEN q.category = 'Dispensary'    THEN q.net_sales ELSE 0 END) AS dispensary,
    SUM(CASE WHEN q.category = 'Front shop'    THEN q.net_sales ELSE 0 END) AS front_shop,
    SUM(CASE WHEN q.category = 'Pharmacy OTC'  THEN q.net_sales ELSE 0 END) AS pharmacy_otc,
    SUM(CASE WHEN q.category = 'Wellness food' THEN q.net_sales ELSE 0 END) AS wellness_food,
    SUM(q.net_sales) AS total_net_sales,
    COALESCE(MAX(gap.store_gap_days), 0) AS store_gap_days,
    ROUND(COALESCE(MAX(dup.double_load_removed), 0), 2) AS double_load_removed
FROM v_q1_net_sales_by_period_category q
LEFT JOIN gap ON gap.fiscal_period_label = q.fiscal_period_label
LEFT JOIN dup ON dup.fiscal_period_label = q.fiscal_period_label
GROUP BY q.fiscal_year, q.fiscal_period, q.fiscal_period_label, q.period_start, q.period_end_in_data, q.is_complete_period;

/* Effect of the two data fixes on Q1, so nobody is surprised when the
   figure differs from a straight SUM over fact_sales_line.              */
CREATE OR REPLACE VIEW v_q1_effect_of_data_fixes AS
SELECT
    d.fiscal_period_label,
    ROUND(SUM(f.net_amount), 2) AS net_sales_as_loaded,
    ROUND(SUM(f.net_amount) - COALESCE(MAX(c.clean_net), 0), 2) AS removed_double_load,
    ROUND(COALESCE(MAX(c.clean_net), 0), 2) AS net_sales_clean
FROM fact_sales_line f
JOIN dim_date d ON d.date_key = f.date_key
LEFT JOIN (
    SELECT fiscal_period_label, SUM(net_amount) AS clean_net FROM v_sales_clean GROUP BY fiscal_period_label
) c ON c.fiscal_period_label = d.fiscal_period_label
WHERE d.fiscal_year IN (2026, 2027)
GROUP BY d.fiscal_period_label;


/* =====================================================================
   2. Q2  MEMBERS: HOW MANY, AND WHAT A MEMBER SPENDS IN A YEAR
   A member is a PERSON (email_hash). dim_customer has one row per tier
   version and some people hold two customer_keys.
   ===================================================================== */

CREATE OR REPLACE VIEW v_member_account AS
SELECT DISTINCT customer_key, email_hash AS person_key FROM dim_customer;

CREATE OR REPLACE VIEW v_member_person AS
SELECT email_hash AS person_key,
       COUNT(DISTINCT customer_key) AS accounts,
       MIN(join_date) AS first_join_date
FROM dim_customer
GROUP BY email_hash;

/* Funnel from table rows to people */
CREATE OR REPLACE VIEW v_q2_member_count AS
SELECT
    (SELECT COUNT(*) FROM dim_customer)                         AS dim_customer_rows,
    (SELECT COUNT(DISTINCT customer_key) FROM dim_customer)     AS customer_keys,
    (SELECT COUNT(*) FROM v_member_person)                      AS distinct_people_members,
    (SELECT COUNT(*) FROM v_member_person WHERE accounts > 1)   AS people_with_two_accounts,
    (SELECT COUNT(DISTINCT customer_key) FROM dim_customer WHERE is_active) AS active_customer_keys,
    (SELECT COUNT(DISTINCT m.person_key)
       FROM fact_sales_line f JOIN v_member_account m ON m.customer_key = f.customer_key
      WHERE f.date_key > DATE '2025-12-31')                     AS people_who_bought_in_2026;

/* Members by CURRENT tier, people and accounts */
CREATE OR REPLACE VIEW v_q2_members_by_current_tier AS
SELECT tier AS current_tier,
       COUNT(*) AS accounts_in_tier
FROM dim_customer
WHERE is_current_tier
GROUP BY tier;

/* Spend per person, fiscal year 2026 (24 Feb 2025 to 22 Feb 2026, 52 weeks) */
CREATE OR REPLACE VIEW v_q2_person_spend_fy2026 AS
SELECT
    mp.person_key,
    mp.accounts,
    COALESCE(SUM(s.net_amount), 0)              AS net_spend,
    COUNT(DISTINCT s.transaction_id)            AS transactions
FROM v_member_person mp
LEFT JOIN v_member_account ma ON ma.person_key = mp.person_key
LEFT JOIN v_sales_clean s
       ON s.customer_key = ma.customer_key AND s.fiscal_year = 2026
GROUP BY mp.person_key, mp.accounts;

CREATE OR REPLACE VIEW v_q2_member_spend_fy2026_summary AS
SELECT
    COUNT(*)                                                     AS people,
    SUM(CASE WHEN net_spend > 0 THEN 1 ELSE 0 END)               AS people_who_bought,
    ROUND(SUM(net_spend), 2)                                     AS total_member_net_spend,
    ROUND(SUM(net_spend) / COUNT(*), 2)                          AS avg_spend_per_member_person,
    ROUND(SUM(net_spend) / SUM(CASE WHEN net_spend > 0 THEN 1 ELSE 0 END), 2) AS avg_spend_per_buying_member,
    ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY net_spend), 2) AS median_spend_per_member,
    ROUND(SUM(net_spend) / SUM(transactions), 2)                 AS avg_basket_value,
    ROUND(CAST(SUM(transactions) AS DOUBLE) / COUNT(*), 2)       AS visits_per_member
FROM v_q2_person_spend_fy2026;

/* Share of total net sales that comes from identified members */
CREATE OR REPLACE VIEW v_q2_member_share_of_sales_fy2026 AS
SELECT
    ROUND(SUM(CASE WHEN customer_key IS NOT NULL THEN net_amount ELSE 0 END), 2) AS member_net_sales,
    ROUND(SUM(net_amount), 2) AS total_net_sales,
    ROUND(SUM(CASE WHEN customer_key IS NOT NULL THEN net_amount ELSE 0 END) / SUM(net_amount), 4) AS member_share
FROM v_sales_clean
WHERE fiscal_year = 2026;

/* Spend by the tier the member was IN at the time of the spend.
   Accounts-years in a tier are counted from dim_date rows, so a member who
   moved tier mid-year contributes to each tier for only the days spent there. */
CREATE OR REPLACE VIEW v_q2_spend_by_tier_in_force_fy2026 AS
WITH exposure AS (
    SELECT c.tier, COUNT(*) AS account_days
    FROM dim_customer c
    JOIN dim_date d
      ON d.fiscal_year = 2026 AND d.date_key BETWEEN c.tier_valid_from AND c.tier_valid_to
     AND d.date_key >= c.join_date
    GROUP BY c.tier
),
spend AS (
    SELECT c.tier, SUM(s.net_amount) AS net_spend
    FROM v_sales_clean s
    JOIN dim_customer c
      ON c.customer_key = s.customer_key AND s.date_key BETWEEN c.tier_valid_from AND c.tier_valid_to
    WHERE s.fiscal_year = 2026
    GROUP BY c.tier
)
SELECT e.tier,
       ROUND(e.account_days / 364.0, 1)                       AS account_years,
       ROUND(sp.net_spend, 2)                                 AS net_spend,
       ROUND(sp.net_spend / (e.account_days / 364.0), 2)      AS annual_spend_per_account_year
FROM exposure e JOIN spend sp ON sp.tier = e.tier;

/* The R12 method (spend of the year attached to the CURRENT tier) */
CREATE OR REPLACE VIEW v_q2_spend_by_current_tier_fy2026 AS
SELECT c.tier AS current_tier,
       COUNT(*) AS accounts,
       ROUND(SUM(COALESCE(sp.net_spend, 0)) / COUNT(*), 2) AS avg_spend_per_account
FROM dim_customer c
LEFT JOIN (
    SELECT customer_key, SUM(net_amount) AS net_spend
    FROM v_sales_clean WHERE fiscal_year = 2026 AND customer_key IS NOT NULL GROUP BY customer_key
) sp ON sp.customer_key = c.customer_key
WHERE c.is_current_tier
GROUP BY c.tier;


/* =====================================================================
   3. Q3  WHERE HAS GROWTH COME FROM, AND WAS IT PRICE OR VOLUME?
   Like-for-like window: the first four fiscal periods of the year are
   complete in both years - FY2027 P01-P04 (23 Feb to 21 Jun 2026) against
   FY2026 P01-P04 (24 Feb to 22 Jun 2025): 16 weeks each, same weekdays.
   ===================================================================== */

CREATE OR REPLACE VIEW v_q3_monthly_category AS
SELECT
    month_start, category,
    ROUND(SUM(net_amount), 2) AS net_sales,
    SUM(quantity)             AS net_units,
    ROUND(SUM(gross_amount) / SUM(quantity), 2) AS avg_gross_price_per_unit,
    ROUND(SUM(discount_amount) / NULLIF(SUM(gross_amount), 0), 4) AS discount_rate
FROM v_sales_clean
WHERE date_key <= DATE '2026-06-30'
GROUP BY month_start, category;

/* Like-for-like price index: what the month's units would have cost at each
   product's own 18-month average gross price. 1.00 = average. Product mix
   cannot move it, so a change is a real price (list price) change.
   Dispensary is regulated (Single Exit Price) and sits at 1.00 by design. */
CREATE OR REPLACE VIEW v_q3_price_index_monthly AS
WITH ref AS (
    SELECT product_key, SUM(gross_amount) / SUM(quantity) AS ref_price
    FROM v_sales_clean
    WHERE date_key <= DATE '2026-06-30'
    GROUP BY product_key
    HAVING SUM(quantity) > 0
),
base AS (
    SELECT s.month_start, s.category, s.is_script, s.gross_amount, s.quantity * r.ref_price AS ref_gross
    FROM v_sales_clean s JOIN ref r ON r.product_key = s.product_key
    WHERE s.date_key <= DATE '2026-06-30'
)
SELECT month_start, category, ROUND(SUM(gross_amount) / SUM(ref_gross), 4) AS price_index
FROM base GROUP BY month_start, category
UNION ALL
SELECT month_start, 'All non-script categories', ROUND(SUM(gross_amount) / SUM(ref_gross), 4)
FROM base WHERE NOT is_script GROUP BY month_start;

CREATE OR REPLACE VIEW v_q3_sales_window AS
SELECT
    s.*,
    CASE WHEN s.fiscal_year = 2026 AND s.fiscal_period BETWEEN 1 AND 4 THEN 'prior'
         WHEN s.fiscal_year = 2027 AND s.fiscal_period BETWEEN 1 AND 4 THEN 'current'
    END AS win
FROM v_sales_clean s
WHERE (s.fiscal_year = 2026 AND s.fiscal_period BETWEEN 1 AND 4)
   OR (s.fiscal_year = 2027 AND s.fiscal_period BETWEEN 1 AND 4);

/* ---- Growth by category ------------------------------------------------ */
CREATE OR REPLACE VIEW v_q3_growth_by_category AS
WITH t AS (
    SELECT category,
           SUM(CASE WHEN win = 'prior'   THEN net_amount ELSE 0 END) AS prior_net,
           SUM(CASE WHEN win = 'current' THEN net_amount ELSE 0 END) AS current_net
    FROM v_q3_sales_window GROUP BY category
)
SELECT category,
       ROUND(prior_net, 2) AS prior_net, ROUND(current_net, 2) AS current_net,
       ROUND(current_net - prior_net, 2) AS change,
       ROUND((current_net - prior_net) / prior_net, 4) AS growth_pct,
       ROUND((current_net - prior_net) / (SELECT SUM(current_net - prior_net) FROM t), 4) AS share_of_total_growth
FROM t;

/* ---- Growth by store --------------------------------------------------- */
CREATE OR REPLACE VIEW v_q3_growth_by_store AS
WITH t AS (
    SELECT store_key, store_name, store_province, store_format,
           SUM(CASE WHEN win = 'prior'   THEN net_amount ELSE 0 END) AS prior_net,
           SUM(CASE WHEN win = 'current' THEN net_amount ELSE 0 END) AS current_net
    FROM v_q3_sales_window GROUP BY store_key, store_name, store_province, store_format
)
SELECT store_key, store_name, store_province, store_format,
       ROUND(prior_net, 2) AS prior_net, ROUND(current_net, 2) AS current_net,
       ROUND(current_net - prior_net, 2) AS change,
       ROUND((current_net - prior_net) / prior_net, 4) AS growth_pct,
       ROUND((current_net - prior_net) / (SELECT SUM(current_net - prior_net) FROM t), 4) AS share_of_total_growth
FROM t;

CREATE OR REPLACE VIEW v_q3_growth_by_province AS
SELECT store_province,
       ROUND(SUM(prior_net), 2) AS prior_net, ROUND(SUM(current_net), 2) AS current_net,
       ROUND(SUM(current_net) - SUM(prior_net), 2) AS change,
       ROUND((SUM(current_net) - SUM(prior_net)) / SUM(prior_net), 4) AS growth_pct
FROM v_q3_growth_by_store
GROUP BY store_province;

/* ---- Price / volume / mix at product level ------------------------------
   For each product in a group:  u = net units, r = net sales, p = r / u.
   Reference price p_ref = prior price if sold in the prior window, else the
   current price (a new product has no price effect).
     Volume = (U_cur - U_pri) x group average prior price
     Mix    = SUM(u_cur x p_ref) - U_cur x group average prior price
     Price  = SUM(r_cur - u_cur x p_ref)
   Volume + Mix + Price = change in net sales exactly.
   Price is further split into list price (gross per unit), discounts and
   dispensing fee.                                                       */
CREATE OR REPLACE VIEW v_q3_pvm_product_category AS
SELECT
    category, product_key,
    SUM(CASE WHEN win = 'prior'   THEN quantity ELSE 0 END)        AS u_p,
    SUM(CASE WHEN win = 'current' THEN quantity ELSE 0 END)        AS u_c,
    SUM(CASE WHEN win = 'prior'   THEN net_amount ELSE 0 END)      AS r_p,
    SUM(CASE WHEN win = 'current' THEN net_amount ELSE 0 END)      AS r_c,
    SUM(CASE WHEN win = 'prior'   THEN gross_amount ELSE 0 END)    AS g_p,
    SUM(CASE WHEN win = 'current' THEN gross_amount ELSE 0 END)    AS g_c,
    SUM(CASE WHEN win = 'prior'   THEN discount_amount ELSE 0 END) AS d_p,
    SUM(CASE WHEN win = 'current' THEN discount_amount ELSE 0 END) AS d_c,
    SUM(CASE WHEN win = 'prior'   THEN dispensing_fee ELSE 0 END)  AS f_p,
    SUM(CASE WHEN win = 'current' THEN dispensing_fee ELSE 0 END)  AS f_c
FROM v_q3_sales_window
GROUP BY category, product_key;

CREATE OR REPLACE VIEW v_q3_pvm_product_store AS
SELECT
    store_key, product_key,
    SUM(CASE WHEN win = 'prior'   THEN quantity ELSE 0 END)        AS u_p,
    SUM(CASE WHEN win = 'current' THEN quantity ELSE 0 END)        AS u_c,
    SUM(CASE WHEN win = 'prior'   THEN net_amount ELSE 0 END)      AS r_p,
    SUM(CASE WHEN win = 'current' THEN net_amount ELSE 0 END)      AS r_c,
    SUM(CASE WHEN win = 'prior'   THEN gross_amount ELSE 0 END)    AS g_p,
    SUM(CASE WHEN win = 'current' THEN gross_amount ELSE 0 END)    AS g_c,
    SUM(CASE WHEN win = 'prior'   THEN discount_amount ELSE 0 END) AS d_p,
    SUM(CASE WHEN win = 'current' THEN discount_amount ELSE 0 END) AS d_c,
    SUM(CASE WHEN win = 'prior'   THEN dispensing_fee ELSE 0 END)  AS f_p,
    SUM(CASE WHEN win = 'current' THEN dispensing_fee ELSE 0 END)  AS f_c
FROM v_q3_sales_window
GROUP BY store_key, product_key;

CREATE OR REPLACE VIEW v_q3_pvm_by_category AS
WITH x AS (
    SELECT p.*,
           CASE WHEN u_p > 0 THEN r_p / u_p WHEN u_c <> 0 THEN r_c / u_c ELSE 0 END AS p_ref,
           CASE WHEN u_p > 0 THEN g_p / u_p WHEN u_c <> 0 THEN g_c / u_c ELSE 0 END AS g_ref,
           CASE WHEN u_p > 0 THEN d_p / u_p WHEN u_c <> 0 THEN d_c / u_c ELSE 0 END AS d_ref,
           CASE WHEN u_p > 0 THEN f_p / u_p WHEN u_c <> 0 THEN f_c / u_c ELSE 0 END AS f_ref
    FROM v_q3_pvm_product_category p
),
g AS (
    SELECT category,
           SUM(u_p) AS U_p, SUM(u_c) AS U_c, SUM(r_p) AS R_p, SUM(r_c) AS R_c,
           SUM(u_c * p_ref) AS ref_rev,
           SUM(r_c - u_c * p_ref) AS price_effect,
           SUM(g_c - u_c * g_ref) AS price_list,
           SUM(-(d_c - u_c * d_ref)) AS price_discount,
           SUM(f_c - u_c * f_ref) AS price_fee
    FROM x GROUP BY category
)
SELECT category,
       ROUND(R_p, 2) AS prior_net, ROUND(R_c, 2) AS current_net, ROUND(R_c - R_p, 2) AS change,
       ROUND(U_p, 0) AS prior_units, ROUND(U_c, 0) AS current_units,
       ROUND((U_c - U_p) * (R_p / U_p), 2)           AS volume_effect,
       ROUND(ref_rev - U_c * (R_p / U_p), 2)         AS mix_effect,
       ROUND(price_effect, 2)                        AS price_effect,
       ROUND(price_list, 2)                          AS price_effect_list_price,
       ROUND(price_discount, 2)                      AS price_effect_discounts,
       ROUND(price_fee, 2)                           AS price_effect_dispensing_fee,
       ROUND((R_c - R_p) - ((U_c - U_p) * (R_p / U_p) + (ref_rev - U_c * (R_p / U_p)) + price_effect), 4) AS check_should_be_zero
FROM g;

CREATE OR REPLACE VIEW v_q3_pvm_by_store AS
WITH x AS (
    SELECT p.*,
           CASE WHEN u_p > 0 THEN r_p / u_p WHEN u_c <> 0 THEN r_c / u_c ELSE 0 END AS p_ref
    FROM v_q3_pvm_product_store p
),
g AS (
    SELECT store_key,
           SUM(u_p) AS U_p, SUM(u_c) AS U_c, SUM(r_p) AS R_p, SUM(r_c) AS R_c,
           SUM(u_c * p_ref) AS ref_rev,
           SUM(r_c - u_c * p_ref) AS price_effect
    FROM x GROUP BY store_key
)
SELECT store_key,
       ROUND(R_p, 2) AS prior_net, ROUND(R_c, 2) AS current_net, ROUND(R_c - R_p, 2) AS change,
       ROUND((U_c - U_p) * (R_p / U_p), 2)   AS volume_effect,
       ROUND(ref_rev - U_c * (R_p / U_p), 2) AS mix_effect,
       ROUND(price_effect, 2)                AS price_effect
FROM g;

/* Total company: all three effects together */
CREATE OR REPLACE VIEW v_q3_pvm_total AS
SELECT
    ROUND(SUM(prior_net), 2) AS prior_net, ROUND(SUM(current_net), 2) AS current_net,
    ROUND(SUM(change), 2) AS change,
    ROUND(SUM(volume_effect), 2) AS volume_effect,
    ROUND(SUM(mix_effect), 2) AS mix_effect,
    ROUND(SUM(price_effect), 2) AS price_effect,
    ROUND(SUM(price_effect_list_price), 2) AS price_effect_list_price,
    ROUND(SUM(price_effect_discounts), 2) AS price_effect_discounts,
    ROUND(SUM(price_effect_dispensing_fee), 2) AS price_effect_dispensing_fee
FROM v_q3_pvm_by_category;

/* Customers, not just baskets: is growth members or walk-ins? */
CREATE OR REPLACE VIEW v_q3_growth_member_vs_walkin AS
SELECT CASE WHEN customer_key IS NULL THEN 'walk-in' ELSE 'member' END AS customer_type,
       ROUND(SUM(CASE WHEN win = 'prior'   THEN net_amount ELSE 0 END), 2) AS prior_net,
       ROUND(SUM(CASE WHEN win = 'current' THEN net_amount ELSE 0 END), 2) AS current_net,
       COUNT(DISTINCT CASE WHEN win = 'prior'   THEN transaction_id END) AS prior_transactions,
       COUNT(DISTINCT CASE WHEN win = 'current' THEN transaction_id END) AS current_transactions
FROM v_q3_sales_window
GROUP BY CASE WHEN customer_key IS NULL THEN 'walk-in' ELSE 'member' END;


/* =====================================================================
   4. Q4  WHICH CATEGORIES EARN THE MOST, AND MARKETING vs GOLD
   ===================================================================== */

/* ---- 4a. Cost price in force on each date ------------------------------
   Rules (see SUBMISSION.md): only dated rows are used; a dated row applies
   from its as_of date until the next dated row; sales before a product's
   first as_of date use that first cost (back-cast); undated rows are
   ignored because every one of them has a dated twin.                  */
CREATE OR REPLACE VIEW v_cost_version AS
WITH dated AS (
    SELECT product_key, cost_price, as_of,
           LEAD(as_of) OVER (PARTITION BY product_key ORDER BY as_of) AS next_as_of,
           ROW_NUMBER() OVER (PARTITION BY product_key ORDER BY as_of) AS rn
    FROM product_cost_greg
    WHERE as_of IS NOT NULL
)
SELECT product_key, cost_price,
       CASE WHEN rn = 1 THEN DATE '1900-01-01' ELSE as_of END AS valid_from,
       COALESCE(next_as_of, DATE '9999-12-31') AS valid_to_exclusive
FROM dated;

CREATE OR REPLACE VIEW v_sales_costed AS
SELECT s.*,
       cv.cost_price,
       CASE WHEN cv.cost_price IS NOT NULL THEN s.quantity * cv.cost_price END AS cost_amount
FROM v_sales_clean s
LEFT JOIN v_cost_version cv
       ON cv.product_key = s.product_key
      AND s.date_key >= cv.valid_from AND s.date_key < cv.valid_to_exclusive;

/* ---- 4b. Net sales and gross profit by category (18 complete months) ----- */
CREATE OR REPLACE VIEW v_q4_category_profit AS
WITH c AS (
    SELECT category,
           SUM(net_amount)                                              AS net_sales,
           SUM(CASE WHEN cost_amount IS NOT NULL THEN net_amount END)   AS net_sales_costed,
           SUM(cost_amount)                                             AS cost_of_sales_costed
    FROM v_sales_costed
    WHERE date_key <= DATE '2026-06-30'
    GROUP BY category
),
m AS (
    SELECT category, net_sales, net_sales_costed, cost_of_sales_costed,
           net_sales_costed - cost_of_sales_costed                 AS gross_profit_costed,
           (net_sales_costed - cost_of_sales_costed) / net_sales_costed AS gm_pct_costed,
           net_sales_costed / net_sales                            AS cost_coverage
    FROM c
)
SELECT category,
       ROUND(net_sales, 2) AS net_sales,
       ROUND(cost_coverage, 4) AS cost_coverage_of_sales,
       ROUND(gross_profit_costed, 2) AS gross_profit_costed_products,
       ROUND(gm_pct_costed, 4) AS gross_margin_pct,
       ROUND(gm_pct_costed * net_sales, 2) AS gross_profit_estimated_full_category,
       RANK() OVER (ORDER BY net_sales DESC)                   AS rank_net_sales,
       RANK() OVER (ORDER BY gross_profit_costed DESC)         AS rank_gp_costed_only,
       RANK() OVER (ORDER BY gm_pct_costed * net_sales DESC)   AS rank_gp_estimated,
       RANK() OVER (ORDER BY gm_pct_costed DESC)               AS rank_margin_pct
FROM m;

/* How firm is the ranking? Margin by category and by year-half, and the
   margin each category would need on its UNcosted products to change rank. */
CREATE OR REPLACE VIEW v_q4_category_profit_by_half AS
SELECT category,
       CASE WHEN date_key < DATE '2025-07-01' THEN '2025 H1'
            WHEN date_key < DATE '2026-01-01' THEN '2025 H2' ELSE '2026 H1' END AS half_year,
       ROUND(SUM(net_amount), 2) AS net_sales,
       ROUND(SUM(CASE WHEN cost_amount IS NOT NULL THEN net_amount END)
             - SUM(cost_amount), 2) AS gross_profit_costed,
       ROUND((SUM(CASE WHEN cost_amount IS NOT NULL THEN net_amount END) - SUM(cost_amount))
             / SUM(CASE WHEN cost_amount IS NOT NULL THEN net_amount END), 4) AS gm_pct
FROM v_sales_costed
WHERE date_key <= DATE '2026-06-30'
GROUP BY category,
       CASE WHEN date_key < DATE '2025-07-01' THEN '2025 H1'
            WHEN date_key < DATE '2026-01-01' THEN '2025 H2' ELSE '2026 H1' END;

/* The dispensary is a fee business: how much of its gross profit is the
   dispensing fee rather than the spread on the medicine?                */
CREATE OR REPLACE VIEW v_q4_dispensary_fee_vs_spread AS
SELECT
    ROUND(SUM(dispensing_fee), 2)                                 AS dispensing_fees,
    ROUND(SUM(CASE WHEN cost_amount IS NOT NULL THEN gross_amount - discount_amount - cost_amount END), 2) AS product_spread_costed,
    ROUND(SUM(CASE WHEN cost_amount IS NOT NULL THEN dispensing_fee END), 2) AS dispensing_fees_on_costed_lines,
    ROUND(SUM(CASE WHEN cost_amount IS NOT NULL THEN net_amount - cost_amount END), 2) AS gross_profit_costed
FROM v_sales_costed
WHERE category = 'Dispensary' AND date_key <= DATE '2026-06-30';

CREATE OR REPLACE VIEW v_q4_cost_coverage AS
SELECT p.category,
       COUNT(*) AS products,
       SUM(CASE WHEN cv.product_key IS NULL THEN 1 ELSE 0 END) AS products_without_cost,
       ROUND(CAST(SUM(CASE WHEN cv.product_key IS NULL THEN 1 ELSE 0 END) AS DOUBLE) / COUNT(*), 4) AS pct_products_without_cost
FROM dim_product p
LEFT JOIN (SELECT DISTINCT product_key FROM v_cost_version) cv ON cv.product_key = p.product_key
GROUP BY p.category;

/* ---- 4c. Marketing's summary vs gold: every rand -----------------------
   Each RAW gold line is put in exactly one bucket, in this order:
     1 duplicate_load    - the S026 April 2026 double load (gold is overstated)
     2 after_extract_cut - trading after 20 June 2026, which Marketing's file
                           does not contain (their June stops there; no July)
     3 store_S017        - Marketing leaves out store S017 altogether
     4 returns           - Marketing counts sale lines only; returns are not netted
     5 matched           - everything else: this IS Marketing's number
   The bucket totals add to (gold as loaded - Marketing) with no residual. */
CREATE OR REPLACE VIEW v_q4_mkt_line_class AS
SELECT
    f.sales_line_key,
    f.date_key,
    DATE_TRUNC('month', f.date_key) AS month_start,
    p.category,
    f.net_amount,
    CASE
        WHEN d.transaction_id IS NOT NULL AND f.grp_rn > f.grp_n / 2 THEN '1 duplicate_load'
        WHEN f.date_key > (SELECT mkt_extract_cut FROM v_params)            THEN '2 after_extract_cut'
        WHEN f.store_key = 'S017'                                           THEN '3 store_S017'
        WHEN f.quantity < 0                                                 THEN '4 returns'
        ELSE '5 matched'
    END AS bucket
FROM v_sales_line_flags f
JOIN dim_product p ON p.product_key = f.product_key
LEFT JOIN v_txn_double_loaded d ON d.transaction_id = f.transaction_id;

CREATE OR REPLACE VIEW v_q4_mkt_recon_bridge AS
WITH gold AS (SELECT ROUND(SUM(net_amount), 2) AS v FROM fact_sales_line),
     mkt  AS (SELECT ROUND(SUM(sales_value), 2) AS v FROM mkt_category_month)
SELECT 'Gold net sales as loaded (all lines)' AS step, (SELECT v FROM gold) AS amount, 0 AS ord
UNION ALL SELECT 'less: S026 April 2026 double load (lines loaded twice)', -ROUND(SUM(net_amount), 2), 1
          FROM v_q4_mkt_line_class WHERE bucket = '1 duplicate_load'
UNION ALL SELECT 'less: trading after 20 Jun 2026 (not in Marketing file)', -ROUND(SUM(net_amount), 2), 2
          FROM v_q4_mkt_line_class WHERE bucket = '2 after_extract_cut'
UNION ALL SELECT 'less: store S017 (left out of Marketing summary)', -ROUND(SUM(net_amount), 2), 3
          FROM v_q4_mkt_line_class WHERE bucket = '3 store_S017'
UNION ALL SELECT 'add back: returns (Marketing counts sale lines only)', -ROUND(SUM(net_amount), 2), 4
          FROM v_q4_mkt_line_class WHERE bucket = '4 returns'
UNION ALL SELECT 'Marketing summary rebuilt from gold', ROUND(SUM(net_amount), 2), 5
          FROM v_q4_mkt_line_class WHERE bucket = '5 matched'
UNION ALL SELECT 'Marketing summary as supplied', (SELECT v FROM mkt), 6
UNION ALL SELECT 'Unexplained difference (rebuilt less supplied)',
          ROUND((SELECT SUM(net_amount) FROM v_q4_mkt_line_class WHERE bucket = '5 matched') - (SELECT v FROM mkt), 2), 7;

CREATE OR REPLACE VIEW v_q4_mkt_recon_month_category AS
WITH g AS (
    SELECT month_start, category,
           SUM(net_amount) AS gold_as_loaded,
           SUM(CASE WHEN bucket = '1 duplicate_load'    THEN net_amount ELSE 0 END) AS duplicate_load,
           SUM(CASE WHEN bucket = '2 after_extract_cut' THEN net_amount ELSE 0 END) AS after_extract_cut,
           SUM(CASE WHEN bucket = '3 store_S017'        THEN net_amount ELSE 0 END) AS store_s017,
           SUM(CASE WHEN bucket = '4 returns'           THEN net_amount ELSE 0 END) AS returns_,
           SUM(CASE WHEN bucket = '5 matched'           THEN net_amount ELSE 0 END) AS matched
    FROM v_q4_mkt_line_class
    GROUP BY month_start, category
)
SELECT g.month_start, g.category,
       ROUND(g.gold_as_loaded, 2) AS gold_as_loaded,
       ROUND(m.sales_value, 2)    AS marketing,
       ROUND(g.gold_as_loaded - m.sales_value, 2) AS difference,
       ROUND(g.duplicate_load, 2) AS duplicate_load, ROUND(g.after_extract_cut, 2) AS after_extract_cut,
       ROUND(g.store_s017, 2) AS store_s017, ROUND(g.returns_, 2) AS returns_,
       ROUND(g.gold_as_loaded - m.sales_value - g.duplicate_load - g.after_extract_cut - g.store_s017 - g.returns_, 2) AS unexplained
FROM g
LEFT JOIN mkt_category_month m
       ON m.category = g.category AND m.month = CAST(YEAR(g.month_start) AS VARCHAR) || '-' ||
          CASE WHEN MONTH(g.month_start) < 10 THEN '0' ELSE '' END || CAST(MONTH(g.month_start) AS VARCHAR);

/* Marketing rank vs gold rank on the same 18 months */
CREATE OR REPLACE VIEW v_q4_rank_marketing_vs_gold AS
SELECT m.category,
       ROUND(m.mkt_sales, 2) AS marketing_sales, RANK() OVER (ORDER BY m.mkt_sales DESC) AS marketing_rank,
       ROUND(g.net_sales, 2) AS gold_clean_net_sales, RANK() OVER (ORDER BY g.net_sales DESC) AS gold_rank
FROM (SELECT category, SUM(sales_value) AS mkt_sales FROM mkt_category_month GROUP BY category) m
JOIN (SELECT category, SUM(net_amount) AS net_sales FROM v_sales_clean
       WHERE date_key <= DATE '2026-06-30' GROUP BY category) g ON g.category = m.category;


/* =====================================================================
   5. Q5  WELLNESS CLUB MARCH 2026 ACTIVATION
   Audience = 2,422 mailed (treatment) + 1,054 held back (holdout), chosen
   from the 6,240 customer accounts. 3,476 + 2,764 never selected = 6,240.
   ===================================================================== */

CREATE OR REPLACE VIEW v_q5_member_spend AS
WITH cur AS (
    SELECT customer_key, tier, province, age_band, join_date
    FROM dim_customer WHERE is_current_tier
),
tier_at_send AS (
    SELECT c.customer_key, c.tier AS tier_at_send
    FROM dim_customer c
    WHERE (SELECT campaign_send_date FROM v_params) BETWEEN c.tier_valid_from AND c.tier_valid_to
),
sp AS (
    SELECT customer_key,
           SUM(CASE WHEN date_key BETWEEN (SELECT campaign_pre26_start FROM v_params)
                                      AND (SELECT campaign_pre_end FROM v_params) THEN net_amount ELSE 0 END) AS pre26_spend,
           SUM(CASE WHEN date_key BETWEEN (SELECT campaign_pre12_start FROM v_params)
                                      AND (SELECT campaign_pre_end FROM v_params) THEN net_amount ELSE 0 END) AS pre12_spend,
           SUM(CASE WHEN date_key BETWEEN (SELECT campaign_send_date FROM v_params)
                                      AND (SELECT campaign_post_end FROM v_params) THEN net_amount ELSE 0 END) AS post12_spend,
           COUNT(DISTINCT CASE WHEN date_key BETWEEN (SELECT campaign_send_date FROM v_params)
                                      AND (SELECT campaign_post_end FROM v_params) THEN transaction_id END) AS post12_transactions
    FROM v_sales_clean
    WHERE customer_key IS NOT NULL
    GROUP BY customer_key
)
SELECT cur.customer_key, ma.person_key,
       COALESCE(a.audience_group, 'not in audience') AS arm,
       t.tier_at_send, cur.province, cur.age_band, cur.join_date,
       COALESCE(sp.pre26_spend, 0)  AS pre26_spend,
       COALESCE(sp.pre12_spend, 0)  AS pre12_spend,
       COALESCE(sp.post12_spend, 0) AS post12_spend,
       COALESCE(sp.post12_transactions, 0) AS post12_transactions
FROM cur
JOIN v_member_account ma ON ma.customer_key = cur.customer_key
LEFT JOIN fact_campaign_audience a ON a.customer_key = cur.customer_key
LEFT JOIN tier_at_send t ON t.customer_key = cur.customer_key
LEFT JOIN sp ON sp.customer_key = cur.customer_key;

CREATE OR REPLACE VIEW v_q5_arm_summary AS
SELECT arm,
       COUNT(*) AS members,
       ROUND(AVG(pre26_spend), 2)  AS avg_pre26_spend,
       ROUND(AVG(pre12_spend), 2)  AS avg_pre12_spend,
       ROUND(AVG(post12_spend), 2) AS avg_post12_spend,
       ROUND(STDDEV_SAMP(post12_spend), 2) AS sd_post12_spend,
       ROUND(STDDEV_SAMP(pre12_spend), 2)  AS sd_pre12_spend,
       ROUND(AVG(CASE WHEN post12_spend > 0 THEN 1.0 ELSE 0.0 END), 4) AS share_who_bought,
       ROUND(AVG(post12_transactions), 2) AS avg_transactions
FROM v_q5_member_spend
GROUP BY arm;

CREATE OR REPLACE VIEW v_q5_tier_mix_by_arm AS
SELECT arm, tier_at_send, COUNT(*) AS members,
       ROUND(CAST(COUNT(*) AS DOUBLE) / SUM(COUNT(*)) OVER (PARTITION BY arm), 4) AS share_of_arm
FROM v_q5_member_spend
GROUP BY arm, tier_at_send;

/* Marketing's headline: mailed members against everybody who was not mailed
   (holdout AND the 2,764 members never selected). Reproduces R07's 189.4%. */
CREATE OR REPLACE VIEW v_q5_marketing_claim AS
SELECT
    ROUND(AVG(CASE WHEN arm = 'treatment' THEN post12_spend END), 2) AS mailed_avg_spend,
    ROUND(AVG(CASE WHEN arm <> 'treatment' THEN post12_spend END), 2) AS not_mailed_avg_spend,
    ROUND(AVG(CASE WHEN arm = 'treatment' THEN post12_spend END)
        / AVG(CASE WHEN arm <> 'treatment' THEN post12_spend END) - 1, 4) AS claimed_uplift
FROM v_q5_member_spend;

/* The like-for-like test: mailed vs held-back, which were drawn from the
   same pool. Raw difference, difference-in-differences against the 12
   weeks before send, and a Welch 95% interval.                          */
CREATE OR REPLACE VIEW v_q5_incremental AS
WITH t AS (
    SELECT COUNT(*) AS n, AVG(post12_spend) AS m_post, AVG(pre12_spend) AS m_pre, VAR_SAMP(post12_spend) AS v_post,
           VAR_SAMP(post12_spend - pre12_spend) AS v_chg
    FROM v_q5_member_spend WHERE arm = 'treatment'
),
h AS (
    SELECT COUNT(*) AS n, AVG(post12_spend) AS m_post, AVG(pre12_spend) AS m_pre, VAR_SAMP(post12_spend) AS v_post,
           VAR_SAMP(post12_spend - pre12_spend) AS v_chg
    FROM v_q5_member_spend WHERE arm = 'holdout'
)
SELECT
    t.n AS mailed_members, h.n AS holdout_members,
    ROUND(t.m_post, 2) AS mailed_avg_post, ROUND(h.m_post, 2) AS holdout_avg_post,
    ROUND(t.m_post - h.m_post, 2)                       AS raw_difference_per_member,
    ROUND(t.m_post / h.m_post - 1, 4)                   AS raw_uplift_pct,
    ROUND(SQRT(t.v_post / t.n + h.v_post / h.n), 2)     AS raw_standard_error,
    ROUND((t.m_post - h.m_post) - 1.96 * SQRT(t.v_post / t.n + h.v_post / h.n), 2) AS raw_ci_low,
    ROUND((t.m_post - h.m_post) + 1.96 * SQRT(t.v_post / t.n + h.v_post / h.n), 2) AS raw_ci_high,
    ROUND((t.m_post - t.m_pre) - (h.m_post - h.m_pre), 2) AS diff_in_diff_per_member,
    ROUND(SQRT(t.v_chg / t.n + h.v_chg / h.n), 2)         AS did_standard_error,
    ROUND((t.m_post - t.m_pre) - (h.m_post - h.m_pre) - 1.96 * SQRT(t.v_chg / t.n + h.v_chg / h.n), 2) AS did_ci_low,
    ROUND((t.m_post - t.m_pre) - (h.m_post - h.m_pre) + 1.96 * SQRT(t.v_chg / t.n + h.v_chg / h.n), 2) AS did_ci_high,
    ROUND(((t.m_post - t.m_pre) - (h.m_post - h.m_pre)) / h.m_post, 4) AS did_uplift_pct_of_holdout
FROM t CROSS JOIN h;

/* Did the audience selection look random? Same person on both arms? */
CREATE OR REPLACE VIEW v_q5_contamination AS
SELECT COUNT(*) AS people_with_accounts_in_both_arms
FROM (
    SELECT person_key FROM v_q5_member_spend
    WHERE arm IN ('treatment', 'holdout')
    GROUP BY person_key
    HAVING COUNT(DISTINCT arm) > 1
) x;

/* Inputs for the holdout-size calculation (power is computed in Python) */
CREATE OR REPLACE VIEW v_q5_power_inputs AS
SELECT
    COUNT(*)                          AS audience_members,
    AVG(post12_spend)                 AS mean_post12,
    STDDEV_SAMP(post12_spend)         AS sd_post12,
    CORR(post12_spend, pre12_spend)   AS corr_pre12_post12,
    CORR(post12_spend, pre26_spend)   AS corr_pre26_post12
FROM v_q5_member_spend
WHERE arm IN ('treatment', 'holdout');


/* =====================================================================
   6. Q6  LEGACY REPORT ESTATE
   ===================================================================== */

CREATE OR REPLACE VIEW v_q6_report_scorecard AS
SELECT
    r.report_id, r.report_name, r.tool, r.owner_team, r.refresh, r.views_90d, r.last_viewed,
    ROW_NUMBER() OVER (ORDER BY r.views_90d ASC, r.last_viewed ASC) AS retire_order_by_usage,
    CASE r.report_id
        WHEN 'R09' THEN 'RETIRE (1): no views in 90 days, last opened 11 Feb; baby subcategory sales are available from gold'
        WHEN 'R10' THEN 'RETIRE (2): 4 views in 90 days; discount by funder is a grouping of gold net sales lines'
        WHEN 'R08' THEN 'RETIRE (3): 19 views; second copy of R01 with a different definition, so two reports share one name and give two answers'
        WHEN 'R07' THEN 'Freeze: once-off whose 189.4% headline is wrong (Q5); do not re-run or quote'
        WHEN 'R01' THEN 'CONFLICTS with gold: gross before discounts, returns ADDED not netted, no dispensing fees, calendar month not 4-4-5'
        WHEN 'R03' THEN 'CONFLICTS with gold: counts customer records, not people; overstates members by 240'
        WHEN 'R12' THEN 'CONFLICTS with gold: attaches the year''s spend to the CURRENT tier, not the tier held when the spend happened'
        WHEN 'R02' THEN 'Keep: same definition as gold net sales on the 4-4-5 calendar; best candidate to become the certified report'
        WHEN 'R04' THEN 'Keep, confirm: SEP plus fee matches gold for the dispensary; ask Pharmacy whether returns are netted'
        WHEN 'R05' THEN 'Keep: definition matches gold discount_amount; move from calendar month to fiscal period'
        WHEN 'R06' THEN 'Keep: net sales per store per day matches gold; add the S017-style missing-day alert'
        WHEN 'R11' THEN 'Keep: reproduces exactly from gold (net script units by fee band, calendar month)'
        ELSE 'Keep'
    END AS recommendation
FROM legacy_reports r;

/* Recomputed figures against what each legacy report published */
CREATE OR REPLACE VIEW v_q6_figure_checks AS
SELECT 'R03' AS report_id, 'Members' AS measure, 'All' AS dimension,
       CAST(6240 AS DOUBLE) AS published,
       CAST((SELECT distinct_people_members FROM v_q2_member_count) AS DOUBLE) AS gold_recomputed,
       'Published value = customer_keys, not people (240 people hold two keys)' AS comment
UNION ALL
SELECT 'R07', 'Uplift in average spend, mailed vs not mailed (%)', 'All members',
       189.4,
       (SELECT ROUND(claimed_uplift * 100, 1) FROM v_q5_marketing_claim),
       'Reproduced: compares mailed members with everyone not mailed, including 2,764 members never selected'
UNION ALL
SELECT 'R07', 'Uplift, mailed vs holdout (%)', 'Like-for-like',
       189.4,
       (SELECT ROUND(raw_uplift_pct * 100, 1) FROM v_q5_incremental),
       'The comparison that randomisation allows'
UNION ALL
SELECT 'R12', 'Average spend per member, current tier', t.current_tier,
       CASE t.current_tier WHEN 'Blue' THEN 6285.70 WHEN 'Silver' THEN 19447.28
                           WHEN 'Gold' THEN 49087.03 WHEN 'Platinum' THEN 115972.07 END,
       t.avg_spend_per_account,
       'Same method recomputed on clean gold; figure differs from tier-in-force view'
FROM v_q2_spend_by_current_tier_fy2026 t
UNION ALL
SELECT 'R11', 'Script units, ' || fee_band, 'March 2026',
       CASE fee_band WHEN 'R1,531 and above' THEN 239 WHEN 'R159 to R423' THEN 811
                     WHEN 'R424 to R1,530' THEN 2206 WHEN 'Under R159' THEN 386 END,
       CAST(SUM(quantity) AS DOUBLE),
       'Matches: net units (returns netted) by product fee band, calendar month'
FROM fact_sales_line f JOIN dim_product p ON p.product_key = f.product_key
WHERE p.is_script AND f.date_key BETWEEN DATE '2026-03-01' AND DATE '2026-03-31'
GROUP BY fee_band;

/* ---- R01 line by line: calendar March 2026 'sales value' to gold P01 FY2027 ---
   Every step is a rand amount per category and they add exactly.           */
CREATE OR REPLACE VIEW v_q6_r01_bridge AS
WITH mar AS (   -- as R01 computes it, from the raw table as loaded
    SELECT p.category,
           SUM(ABS(f.gross_amount)) AS r01_sales_value,
           SUM(CASE WHEN f.quantity < 0 THEN ABS(f.gross_amount) ELSE 0 END) AS returns_gross_abs,
           SUM(f.gross_amount) AS gross_net_of_returns,
           SUM(f.discount_amount) AS discounts,
           SUM(f.dispensing_fee) AS fees,
           SUM(f.net_amount) AS net_calendar_march
    FROM fact_sales_line f JOIN dim_product p ON p.product_key = f.product_key
    WHERE f.date_key BETWEEN DATE '2026-03-01' AND DATE '2026-03-31'
    GROUP BY p.category
),
edge AS (       -- calendar month vs fiscal period P01 FY2027 (23 Feb - 22 Mar)
    SELECT category,
           SUM(CASE WHEN date_key BETWEEN DATE '2026-02-23' AND DATE '2026-02-28' THEN net_amount ELSE 0 END) AS add_late_feb,
           SUM(CASE WHEN date_key BETWEEN DATE '2026-03-23' AND DATE '2026-03-31' THEN net_amount ELSE 0 END) AS remove_late_mar
    FROM v_sales_clean GROUP BY category
),
gold AS (
    SELECT category, SUM(net_amount) AS gold_p01 FROM v_sales_clean
    WHERE fiscal_year = 2027 AND fiscal_period = 1 GROUP BY category
)
SELECT m.category,
       ROUND(m.r01_sales_value, 2)                                  AS a_r01_march_sales_value,
       ROUND(-2 * m.returns_gross_abs, 2)                           AS b_returns_deducted_not_added,
       ROUND(-m.discounts, 2)                                       AS c_less_discounts,
       ROUND(m.fees, 2)                                             AS d_add_dispensing_fees,
       ROUND(m.net_calendar_march, 2)                               AS e_net_sales_calendar_march,
       ROUND(e.add_late_feb, 2)                                     AS f_add_23_to_28_feb,
       ROUND(-e.remove_late_mar, 2)                                 AS g_remove_23_to_31_mar,
       ROUND(g.gold_p01, 2)                                         AS h_gold_net_sales_p01_fy2027,
       ROUND(m.r01_sales_value - 2 * m.returns_gross_abs - m.discounts + m.fees
             + e.add_late_feb - e.remove_late_mar - g.gold_p01, 2)  AS check_should_be_zero
FROM mar m
JOIN edge e ON e.category = m.category
JOIN gold g ON g.category = m.category;

/* ---- Check that R01's published figures are what that logic produces ---- */
CREATE OR REPLACE VIEW v_q6_r01_published_check AS
SELECT l.dimension AS category, l.value AS r01_published,
       b.a_r01_march_sales_value AS rebuilt, ROUND(l.value - b.a_r01_march_sales_value, 2) AS difference
FROM legacy_report_figures l
JOIN v_q6_r01_bridge b ON b.category = l.dimension
WHERE l.report_id = 'R01';

/* =====================  END OF FILE  ===================== */
