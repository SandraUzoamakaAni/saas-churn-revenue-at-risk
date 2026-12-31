/* =====================================================================
   RavenStack: queries behind the README Key Findings
   Author: Sandra
   Run sql/sandra_staging_to_mart.sql first. Read-only: changes nothing.
   Paid subscriptions only, as of 31 Dec 2024. Trials carry no MRR.
   ===================================================================== */
USE RavenStack;
GO
SET NOCOUNT ON;
DECLARE @all int, @paid int, @joined int, @msg varchar(200);

/* ---------- 0. Row counts before and after the filter and the join ---------- */
SELECT @all = COUNT(*) FROM mart.fact_subscription;
SELECT @paid = COUNT(*) FROM mart.fact_subscription WHERE is_trial = 0;
SELECT @joined = COUNT(*) FROM mart.fact_subscription s JOIN mart.dim_account a ON a.account_id = s.account_id WHERE s.is_trial = 0;
SET @msg = CONCAT('all subscriptions ', @all, ' | paid only ', @paid, ' | paid after join to accounts ', @joined);
PRINT @msg;
IF @paid = 0 OR @joined <> @paid THROW 50002, 'Mart is empty or the account join changed the row count.', 1;

DROP TABLE IF EXISTS #paid;
SELECT s.subscription_id, s.account_id, s.plan_tier, s.billing_frequency, s.auto_renew_flag, a.industry, a.country, a.referral_source,
       s.end_date, CAST(s.is_churned AS int) AS ended,
       CASE WHEN s.is_churned = 1 THEN s.mrr_amount ELSE 0 END AS mrr_lost,
       CASE WHEN s.is_churned = 0 THEN s.mrr_amount ELSE 0 END AS mrr_open
INTO #paid
FROM mart.fact_subscription s JOIN mart.dim_account a ON a.account_id = s.account_id
WHERE s.is_trial = 0;

/* ---------- 1. MRR lost and open, by plan ---------- */
SELECT plan_tier, COUNT(*) AS paid_subs, SUM(ended) AS ended,
       CAST(100.0 * SUM(ended) / COUNT(*) AS decimal(5,1)) AS pct_ended,
       SUM(mrr_lost) AS mrr_lost, CAST(100 * SUM(mrr_lost) / SUM(SUM(mrr_lost)) OVER () AS decimal(5,1)) AS pct_of_mrr_lost,
       SUM(mrr_open) AS mrr_open, CAST(100 * SUM(mrr_open) / SUM(SUM(mrr_open)) OVER () AS decimal(5,1)) AS pct_of_mrr_open
FROM #paid GROUP BY plan_tier ORDER BY mrr_lost DESC;

/* ---------- 2. When the losses happened (last 6 months, and share of all time) ---------- */
SELECT month_start, opening_subs, ended_subs, subscription_churn_rate, mrr_lost, mrr_churn_rate,
       CAST(100 * mrr_lost / (SELECT SUM(mrr_lost) FROM #paid) AS decimal(5,1)) AS pct_of_all_mrr_lost
FROM mart.v_kpi_churn_monthly
WHERE subscription_type = 'Paid' AND month_start >= '2024-07-01' ORDER BY month_start;

/* ---------- 3. How concentrated open MRR is: accounts in tenths, largest first ---------- */
WITH a AS (SELECT account_id, SUM(mrr_open) AS m FROM #paid GROUP BY account_id),
     d AS (SELECT m, NTILE(10) OVER (ORDER BY m DESC, account_id) AS tenth FROM a)
SELECT tenth, COUNT(*) AS accounts, SUM(m) AS mrr_open, CAST(100 * SUM(m) / SUM(SUM(m)) OVER () AS decimal(5,1)) AS pct_of_mrr_open
FROM d GROUP BY tenth ORDER BY tenth;

/* ---------- 4. Watch list: accounts by number of paid subscriptions already lost ----------
   A review list, not a forecast: accounts with more subscriptions have more to lose. */
WITH a AS (SELECT account_id, SUM(ended) AS ended, SUM(mrr_lost) AS mrr_lost, SUM(mrr_open) AS mrr_open FROM #paid GROUP BY account_id)
SELECT CASE WHEN ended >= 2 THEN '2 or more' ELSE CAST(ended AS varchar(9)) END AS paid_subs_lost, COUNT(*) AS accounts,
       SUM(mrr_lost) AS mrr_lost, SUM(mrr_open) AS mrr_open,
       CAST(100 * SUM(mrr_open) / SUM(SUM(mrr_open)) OVER () AS decimal(5,1)) AS pct_of_mrr_open
FROM a GROUP BY CASE WHEN ended >= 2 THEN '2 or more' ELSE CAST(ended AS varchar(9)) END ORDER BY paid_subs_lost;

/* ---------- 5. Do any segments churn more than chance would explain? ----------
   Chi-square test on ended vs open. Below critical_5pct = no reliable difference. */
WITH g AS (
    SELECT v.segment, v.val, COUNT(*) AS n, SUM(p.ended) AS ended
    FROM #paid p CROSS APPLY (VALUES ('plan', p.plan_tier), ('industry', p.industry), ('country', p.country), ('referral source', p.referral_source),
                                     ('billing', p.billing_frequency), ('auto-renew', CAST(p.auto_renew_flag AS varchar(50)))) v(segment, val)
    GROUP BY v.segment, v.val),
e AS (SELECT *, 1.0 * n * SUM(ended) OVER (PARTITION BY segment) / SUM(n) OVER (PARTITION BY segment) AS expected FROM g),
c AS (SELECT segment, SUM(n) AS rows_counted, COUNT(*) - 1 AS df, CAST(MIN(100.0 * ended / n) AS decimal(5,1)) AS lowest_pct, CAST(MAX(100.0 * ended / n) AS decimal(5,1)) AS highest_pct,
             CAST(SUM(POWER(CAST(ended - expected AS float), 2) / expected + POWER(CAST(ended - expected AS float), 2) / (n - expected)) AS decimal(9,2)) AS chi_square
      FROM e GROUP BY segment)
SELECT c.segment, c.rows_counted, c.lowest_pct, c.highest_pct, c.chi_square, k.critical_5pct,
       CASE WHEN c.chi_square > k.critical_5pct THEN 'differs' ELSE 'no reliable difference' END AS result
FROM c JOIN (VALUES (1, 3.84), (2, 5.99), (4, 9.49), (6, 12.59)) k(df, critical_5pct) ON k.df = c.df
ORDER BY c.segment;
GO
