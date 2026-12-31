/* =====================================================================
   RavenStack: cohort retention and MRR at risk
   Author: Sandra
   Run sql/sandra_staging_to_mart.sql first, then this whole file (F5).
   Creates 2 views for Power BI and changes no data. Safe to run again.
   "Null value is eliminated by an aggregate" in Messages is expected.

   DEFINITIONS
   Cohort          = calendar month a subscription started. Paid and trial are
                     kept apart; trials carry no MRR, so their MRR columns are NULL.
   Retained        = still open at the end of the month (same rule as
                     mart.v_kpi_churn_monthly). Month 0 is the start month.
   MRR retention   = starting MRR still open / starting MRR. It cannot exceed
                     100%: the data has one MRR value per subscription, so
                     upgrades cannot be measured.
   MRR at risk     = open paid MRR held by accounts that have already lost 2 or
                     more paid subscriptions. It is money to review, not a forecast.
   Recent loss     = the account's last paid loss was in the 90 days before the
                     as-of date (the last date in the data, never today's date).

   READ RESULTS 4 AND 4b FIRST: end dates look artificially generated, so a newer cohort
   looks worse here even if customers did not behave differently.
   ===================================================================== */
USE RavenStack;
GO
SET NOCOUNT ON;
IF NOT EXISTS (SELECT 1 FROM mart.fact_subscription)
    THROW 50003, 'The mart is empty. Run sandra_staging_to_mart.sql first.', 1;
GO

/* ---------- View 1. One row per cohort month, type and month since start ----------
   Only months that are complete in the data appear, so newer cohorts have fewer rows.
   To combine cohorts, divide the summed counts. Never average the percentages. */
CREATE OR ALTER VIEW mart.v_cohort_retention AS
WITH m AS (SELECT DISTINCT month_start, month_end FROM mart.dim_date),
     s AS (SELECT DATEFROMPARTS(YEAR(start_date), MONTH(start_date), 1) AS cohort_month, end_date, mrr_amount,
                  CASE WHEN is_trial = 1 THEN 'Trial' ELSE 'Paid' END AS subscription_type
           FROM mart.fact_subscription),
     k AS (SELECT s.cohort_month, s.subscription_type, m.month_end, DATEDIFF(month, s.cohort_month, m.month_start) AS months_since_start,
                  COUNT(*) AS subs_started,
                  SUM(CASE WHEN s.end_date IS NULL OR s.end_date > m.month_end THEN 1 ELSE 0 END) AS subs_retained,
                  SUM(s.mrr_amount) AS mrr_started,
                  SUM(CASE WHEN s.end_date IS NULL OR s.end_date > m.month_end THEN s.mrr_amount ELSE 0 END) AS mrr_retained
           FROM s JOIN m ON m.month_start >= s.cohort_month
           GROUP BY s.cohort_month, s.subscription_type, m.month_start, m.month_end)
SELECT cohort_month, subscription_type, months_since_start, month_end, subs_started, subs_retained,
       CAST(1.0 * subs_retained / subs_started AS decimal(9,4)) AS subscription_retention,
       CASE WHEN subscription_type = 'Paid' THEN mrr_started  END AS mrr_started,
       CASE WHEN subscription_type = 'Paid' THEN mrr_retained END AS mrr_retained,
       CASE WHEN subscription_type = 'Paid' THEN CAST(mrr_retained / NULLIF(mrr_started, 0) AS decimal(9,4)) END AS mrr_retention
FROM k;
GO

/* ---------- View 2. One row per account: open MRR and review tier ----------
   Tiers do not overlap, so open_mrr adds up safely across them.
   LEAKAGE: the loss columns come from churn itself. Use them for a review list,
   never as inputs to a churn model scored on the same dates. */
CREATE OR ALTER VIEW mart.v_mrr_at_risk AS
WITH d AS (SELECT MAX(date_key) AS as_of_date FROM mart.dim_date),
     s AS (SELECT account_id,
                  SUM(CASE WHEN is_churned = 0 THEN 1 ELSE 0 END) AS open_paid_subs,
                  SUM(CASE WHEN is_churned = 0 THEN mrr_amount ELSE 0 END) AS open_mrr,
                  SUM(CASE WHEN is_churned = 0 AND auto_renew_flag = 0 THEN mrr_amount ELSE 0 END) AS open_mrr_auto_renew_off,
                  SUM(CASE WHEN is_churned = 1 THEN 1 ELSE 0 END) AS paid_subs_lost,
                  SUM(CASE WHEN is_churned = 1 THEN mrr_amount ELSE 0 END) AS mrr_lost,
                  MAX(end_date) AS last_loss_date
           FROM mart.fact_subscription WHERE is_trial = 0 GROUP BY account_id)
SELECT a.account_id, a.account_name, a.industry, a.country, d.as_of_date, s.open_paid_subs, s.open_mrr, s.open_mrr_auto_renew_off,
       s.paid_subs_lost, s.mrr_lost, s.last_loss_date, DATEDIFF(day, s.last_loss_date, d.as_of_date) AS days_since_last_loss,
       CASE WHEN s.paid_subs_lost >= 2 AND s.last_loss_date > DATEADD(day, -90, d.as_of_date) THEN '1 Repeat loss, recent'
            WHEN s.paid_subs_lost >= 2 THEN '2 Repeat loss, older'
            WHEN s.last_loss_date > DATEADD(day, -90, d.as_of_date) THEN '3 One loss, recent'
            WHEN s.paid_subs_lost = 1 THEN '4 One loss, older'
            ELSE '5 No paid loss' END AS review_tier,
       CASE WHEN s.paid_subs_lost >= 2 THEN s.open_mrr ELSE 0 END AS mrr_at_risk
FROM s JOIN mart.dim_account a ON a.account_id = s.account_id CROSS JOIN d;
GO

/* ---------- Checks: every join and filter, logged in dq.row_count_log ---------- */
SET NOCOUNT ON; SET XACT_ABORT ON;
DECLARE @b int, @a int, @x int;
DELETE dq.row_count_log WHERE step LIKE 'cohort:%' OR step LIKE 'risk:%';     -- only this file's own old rows

SELECT @b = COUNT(*) FROM mart.fact_subscription;
SELECT @a = SUM(subs_started) FROM mart.v_cohort_retention WHERE months_since_start = 0;
EXEC dq.check_rows 'cohort: subscriptions in all cohorts', @b, @a, @b, 'INVARIANT';
SELECT @a = SUM(subs_started) FROM mart.v_cohort_retention WHERE months_since_start = 0 AND subscription_type = 'Paid';
EXEC dq.check_rows 'cohort: paid subscriptions', @b, @a, 4222;
SELECT @a = SUM(subs_started) FROM mart.v_cohort_retention WHERE months_since_start = 0 AND subscription_type = 'Trial';
EXEC dq.check_rows 'cohort: trial subscriptions', @b, @a, 778;
-- every month, the cohorts must add up to the open subscriptions and MRR in the monthly KPI view
-- (no trial started in January 2023, so that month has no trial cohort: LEFT JOIN, counted as 0)
SELECT @b = COUNT(*) FROM mart.v_kpi_churn_monthly;
SELECT @a = COUNT(*), @x = SUM(CASE WHEN ISNULL(c.subs, 0) <> k.closing_subs OR ISNULL(c.mrr, 0) <> k.closing_mrr THEN 1 ELSE 0 END)
FROM mart.v_kpi_churn_monthly k
LEFT JOIN (SELECT month_end, subscription_type, SUM(subs_retained) AS subs, SUM(mrr_retained) AS mrr FROM mart.v_cohort_retention GROUP BY month_end, subscription_type) c
       ON c.month_end = EOMONTH(k.month_start) AND c.subscription_type = k.subscription_type;
EXEC dq.check_rows 'cohort: months compared with v_kpi_churn_monthly', @b, @a, @b, 'INVARIANT';
EXEC dq.check_rows 'cohort: months that disagree with v_kpi_churn_monthly', @a, @x, 0, 'INVARIANT';

SELECT @b = COUNT(*) FROM mart.fact_subscription; SELECT @a = COUNT(*) FROM mart.fact_subscription WHERE is_trial = 0;
EXEC dq.check_rows 'risk: filter to paid subscriptions', @b, @a, 4222;
SELECT @b = COUNT(DISTINCT account_id) FROM mart.fact_subscription WHERE is_trial = 0; SELECT @a = COUNT(*) FROM mart.v_mrr_at_risk;
EXEC dq.check_rows 'risk: one row per account with a paid subscription', @b, @a, @b, 'INVARIANT';
SELECT @a = COUNT(*) FROM mart.v_mrr_at_risk WHERE paid_subs_lost >= 2;
EXEC dq.check_rows 'risk: accounts with 2 or more paid losses', @b, @a, 94;
SELECT @x = COUNT(*) FROM (SELECT SUM(open_mrr) AS o, SUM(mrr_lost) AS l FROM mart.v_mrr_at_risk) r JOIN mart.v_kpi_churn_summary y ON y.subscription_type = 'Paid'
WHERE r.o <> y.mrr_open OR r.l <> y.mrr_lost;
EXEC dq.check_rows 'risk: totals that disagree with v_kpi_churn_summary', 1, @x, 0, 'INVARIANT';
SELECT log_id, step, check_type, rows_before, rows_after, rows_expected, status FROM dq.row_count_log WHERE step LIKE 'cohort:%' OR step LIKE 'risk:%' ORDER BY log_id;
GO

/* ---------- Result 2. Paid retention grid: % of each cohort still open after N months ---------- */
SELECT cohort_month, subs_started, [0] AS m0, [1] AS m1, [2] AS m2, [3] AS m3, [4] AS m4, [5] AS m5, [6] AS m6, [9] AS m9, [12] AS m12, [18] AS m18
FROM (SELECT cohort_month, subs_started, months_since_start, CAST(100 * subscription_retention AS decimal(5,1)) AS pct
      FROM mart.v_cohort_retention WHERE subscription_type = 'Paid') x
PIVOT (MAX(pct) FOR months_since_start IN ([0], [1], [2], [3], [4], [5], [6], [9], [12], [18])) p
ORDER BY cohort_month;

/* ---------- Result 3. Retention curve, all cohorts old enough to reach each month ----------
   The mix of cohorts changes from row to row, so the line can move for that reason alone. */
SELECT subscription_type, months_since_start, COUNT(*) AS cohorts, SUM(subs_started) AS subs_started, SUM(subs_retained) AS subs_retained,
       CAST(100.0 * SUM(subs_retained) / SUM(subs_started) AS decimal(5,1)) AS pct_subs_retained,
       CAST(100 * SUM(mrr_retained) / NULLIF(SUM(mrr_started), 0) AS decimal(5,1)) AS pct_mrr_retained
FROM mart.v_cohort_retention
WHERE months_since_start IN (0, 1, 2, 3, 6, 9, 12, 18)
GROUP BY subscription_type, months_since_start ORDER BY subscription_type, months_since_start;

/* ---------- Result 4. DATA QUALITY: are the end dates believable? ----------
   Real churn builds up with time, so older subscriptions should have ended more often.
   Position = how far between its start and the last date in the data a subscription ended
   (0 = at once, 1 = on the last day). An average near 0.5 in every row means the end
   dates look like random picks from whatever time was left. */
WITH d AS (SELECT MAX(date_key) AS as_of_date FROM mart.dim_date),
     p AS (SELECT s.start_date, 1.0 * s.is_churned AS ended, 1.0 * DATEDIFF(day, s.start_date, d.as_of_date) AS days_observed,
                  1.0 * DATEDIFF(day, s.start_date, s.end_date) / NULLIF(DATEDIFF(day, s.start_date, d.as_of_date), 0) AS position
           FROM mart.fact_subscription s CROSS JOIN d WHERE s.is_trial = 0)
SELECT CONCAT(YEAR(start_date), ' Q', DATEPART(quarter, start_date)) AS started_in, COUNT(*) AS paid_subs, CAST(AVG(days_observed) AS decimal(6,0)) AS avg_days_observed,
       CAST(SUM(ended) AS int) AS ended, CAST(100 * AVG(ended) AS decimal(5,1)) AS pct_ended, CAST(AVG(position) AS decimal(5,2)) AS avg_position
FROM p GROUP BY YEAR(start_date), DATEPART(quarter, start_date) ORDER BY YEAR(start_date), DATEPART(quarter, start_date);

/* ---------- Result 4b. Monthly paid ends: actual against a purely random pattern ----------
   expected_if_random gives every subscription the same overall chance of ending, on a
   random day between its start and the last date in the data. If it tracks actual_ended,
   the rise in late 2024 needs no business explanation. */
WITH d AS (SELECT MAX(date_key) AS as_of_date FROM mart.dim_date),
     m AS (SELECT DISTINCT month_start, month_end FROM mart.dim_date),
     s AS (SELECT s.start_date, s.end_date, d.as_of_date, AVG(1.0 * s.is_churned) OVER () AS overall_rate FROM mart.fact_subscription s CROSS JOIN d WHERE s.is_trial = 0)
SELECT m.month_start, SUM(CASE WHEN s.end_date BETWEEN m.month_start AND m.month_end THEN 1 ELSE 0 END) AS actual_ended,
       CAST(SUM(s.overall_rate * (DATEDIFF(day, CASE WHEN s.start_date > m.month_start THEN s.start_date ELSE m.month_start END, m.month_end) + 1)
                / (DATEDIFF(day, s.start_date, s.as_of_date) + 1)) AS decimal(6,1)) AS expected_if_random
FROM m JOIN s ON s.start_date <= m.month_end
WHERE m.month_start >= '2024-01-01'
GROUP BY m.month_start ORDER BY m.month_start;

/* ---------- Result 5. Open MRR by review tier (tiers 1 and 2 are the MRR at risk) ---------- */
SELECT review_tier, COUNT(*) AS accounts, SUM(open_paid_subs) AS open_paid_subs, SUM(open_mrr) AS open_mrr,
       CAST(100 * SUM(open_mrr) / SUM(SUM(open_mrr)) OVER () AS decimal(5,1)) AS pct_of_open_mrr,
       SUM(mrr_at_risk) AS mrr_at_risk, SUM(open_mrr_auto_renew_off) AS open_mrr_auto_renew_off, SUM(mrr_lost) AS mrr_already_lost
FROM mart.v_mrr_at_risk GROUP BY review_tier ORDER BY review_tier;

/* ---------- Result 6. Review list: the 94 accounts, recent losses first, then largest open MRR ---------- */
SELECT ROW_NUMBER() OVER (ORDER BY review_tier, open_mrr DESC, account_id) AS review_order, account_id, account_name, industry, country, review_tier,
       open_paid_subs, open_mrr, paid_subs_lost, mrr_lost, last_loss_date
FROM mart.v_mrr_at_risk WHERE paid_subs_lost >= 2 ORDER BY review_order;

/* ---------- Result 7. Does the rule predict losses? ----------
   Stand at each past date, group accounts using only losses known by then, and
   measure what they lost in the next 3 months. Compare rows within one date. */
DROP TABLE IF EXISTS #backtest;
WITH snap AS (SELECT CAST(v.d AS date) AS snapshot_date, EOMONTH(v.d, 3) AS window_end FROM (VALUES ('2024-03-31'), ('2024-06-30'), ('2024-09-30')) v(d)),
     prior_loss AS (SELECT n.snapshot_date, s.account_id, COUNT(*) AS losses
                    FROM snap n JOIN mart.fact_subscription s ON s.is_trial = 0 AND s.end_date <= n.snapshot_date GROUP BY n.snapshot_date, s.account_id),
     o AS (SELECT n.snapshot_date, s.account_id, s.mrr_amount, CASE WHEN s.end_date <= n.window_end THEN 1 ELSE 0 END AS lost,
                  CASE WHEN p.losses >= 2 THEN '2 or more' WHEN p.losses = 1 THEN '1' ELSE '0' END AS paid_losses_before
           FROM snap n JOIN mart.fact_subscription s ON s.is_trial = 0 AND s.start_date <= n.snapshot_date AND (s.end_date IS NULL OR s.end_date > n.snapshot_date)
           LEFT JOIN prior_loss p ON p.snapshot_date = n.snapshot_date AND p.account_id = s.account_id)
SELECT * INTO #backtest FROM o;
DECLARE @b int, @a int;
SELECT @b = SUM(closing_subs) FROM mart.v_kpi_churn_monthly WHERE subscription_type = 'Paid' AND month_start IN ('2024-03-01', '2024-06-01', '2024-09-01');
SELECT @a = COUNT(*) FROM #backtest;
DELETE dq.row_count_log WHERE step LIKE 'backtest:%';
EXEC dq.check_rows 'backtest: open paid subs at the 3 dates, after joins', @b, @a, @b, 'INVARIANT';
SELECT snapshot_date, paid_losses_before, COUNT(DISTINCT account_id) AS accounts, COUNT(*) AS open_subs, SUM(lost) AS subs_lost_next_3m,
       CAST(100.0 * SUM(lost) / COUNT(*) AS decimal(5,1)) AS pct_subs_lost,
       CAST(100 * SUM(CASE WHEN lost = 1 THEN mrr_amount ELSE 0 END) / SUM(mrr_amount) AS decimal(5,1)) AS pct_mrr_lost
FROM #backtest GROUP BY snapshot_date, paid_losses_before ORDER BY snapshot_date, paid_losses_before;

/* ---------- Result 8. What one month of losses would cost at past rates ----------
   Scenarios, not forecasts. Result 4b is the reason not to rely on the December row. */
WITH r AS (SELECT v.scenario, v.sort_no, SUM(k.mrr_lost_from_opening) / SUM(k.opening_mrr) AS rate
           FROM (VALUES (1, 'Average of Dec 2023 to Nov 2024', '2023-12-01', '2024-11-01'), (2, 'Average of Sep to Nov 2024', '2024-09-01', '2024-11-01'),
                        (3, 'December 2024 only', '2024-12-01', '2024-12-01')) v(sort_no, scenario, first_month, last_month)
           JOIN mart.v_kpi_churn_monthly k ON k.subscription_type = 'Paid' AND k.month_start BETWEEN v.first_month AND v.last_month
           GROUP BY v.scenario, v.sort_no)
SELECT r.scenario, CAST(100 * r.rate AS decimal(5,2)) AS monthly_mrr_churn_pct, y.mrr_open, CAST(y.mrr_open * r.rate AS decimal(12,0)) AS mrr_lost_in_one_month
FROM r JOIN mart.v_kpi_churn_summary y ON y.subscription_type = 'Paid' ORDER BY r.sort_no;
GO
