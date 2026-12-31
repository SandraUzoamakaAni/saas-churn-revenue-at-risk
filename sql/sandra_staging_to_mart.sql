/* =====================================================================
   RavenStack: raw CSV -> staging -> quarantine -> mart
   Author: Sandra
   Needs SQL Server 2017 or later. Run the whole file in SSMS (F5).

   BEFORE YOU RUN
   1. Set the CSV folder in the last batch (@folder). The SQL Server SERVICE
      account must be able to read it, so C:\Data\RavenStack\ is safer than
      Downloads or OneDrive.
   2. The script works only in its own database, RavenStack, and rebuilds the
      raw, stg, dq and mart tables there on every run.

   HOW IT FAILS
   Every load, join, filter and dedupe goes through dq.check_rows, which logs
   before / after / expected and stops the run on a mismatch. The mart is
   emptied first, so a failed run never leaves old numbers in place.

   Expected counts come from audit/audit_output.txt (30 Dec 2026).
   ===================================================================== */
IF DB_ID(N'RavenStack') IS NULL CREATE DATABASE RavenStack;
GO
USE RavenStack;
GO
SET NOCOUNT ON;
GO
IF SCHEMA_ID('raw')  IS NULL EXEC('CREATE SCHEMA raw');
IF SCHEMA_ID('stg')  IS NULL EXEC('CREATE SCHEMA stg');
IF SCHEMA_ID('dq')   IS NULL EXEC('CREATE SCHEMA dq');
IF SCHEMA_ID('mart') IS NULL EXEC('CREATE SCHEMA mart');
GO

/* ---------- 0. Settings and row-count log ---------- */
DROP TABLE IF EXISTS dq.setting;
CREATE TABLE dq.setting (
    strict_snapshot bit         NOT NULL   -- 1 = stop if a count differs from the audit
);
INSERT dq.setting VALUES (1);

DROP TABLE IF EXISTS dq.row_count_log;
CREATE TABLE dq.row_count_log (
    log_id        int IDENTITY PRIMARY KEY,
    step          varchar(120) NOT NULL,
    check_type    varchar(10)  NOT NULL,   -- INVARIANT = always true; SNAPSHOT = true for the audited files
    rows_before   int NULL,
    rows_after    int NOT NULL,
    rows_expected int NOT NULL,
    status        varchar(4) NOT NULL,
    logged_at     datetime2(0) NOT NULL DEFAULT SYSDATETIME()
);
GO
CREATE OR ALTER PROCEDURE dq.check_rows
    @step varchar(120), @before int, @after int, @expected int, @type varchar(10) = 'SNAPSHOT'
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @ok bit = CASE WHEN @after = @expected THEN 1 ELSE 0 END;
    DECLARE @strict bit = (SELECT strict_snapshot FROM dq.setting);
    DECLARE @status varchar(4) = CASE WHEN @ok = 1 THEN 'PASS'
                                      WHEN @type = 'SNAPSHOT' AND @strict = 0 THEN 'WARN'
                                      ELSE 'FAIL' END;
    INSERT dq.row_count_log (step, check_type, rows_before, rows_after, rows_expected, status)
    VALUES (@step, @type, @before, @after, @expected, @status);

    DECLARE @msg nvarchar(400) = CONCAT(@status, ' | ', @step, ' | before ', COALESCE(CAST(@before AS varchar(12)), '-'),
                                        ' | after ', @after, ' | expected ', @expected);
    PRINT @msg;
    IF @status = 'FAIL' THROW 50001, @msg, 1;
END;
GO

/* ---------- 1. Trust register: what to exclude or flag ----------
   EXCLUDE    = column stays in staging, never reaches the mart
   QUARANTINE = rows go to dq.quarantine_*, not the mart
   FLAG       = kept in the mart with a warning column or a usage rule
   leakage    = known only at or after churn, or is churn itself: never a predictor */
DROP TABLE IF EXISTS dq.trust_register;
CREATE TABLE dq.trust_register (
    table_name varchar(30) NOT NULL, column_name varchar(60) NOT NULL,
    action varchar(10) NOT NULL CHECK (action IN ('EXCLUDE','QUARANTINE','FLAG')),
    leakage bit NOT NULL, evidence varchar(200) NOT NULL, rule_applied varchar(200) NOT NULL,
    PRIMARY KEY (table_name, column_name)
);
INSERT dq.trust_register VALUES
('accounts','churn_flag','EXCLUDE',1,'110 accounts flagged; churn_events has 352, churned subscriptions 312','Do not use as churn or as a predictor'),
('accounts','plan_tier','EXCLUDE',0,'Differs from the first subscription plan for 336 of 500 accounts','Use subscriptions.plan_tier'),
('accounts','seats','EXCLUDE',0,'Matches no subscription for 21 of 500 accounts','Use subscriptions.seats'),
('accounts','is_trial','EXCLUDE',0,'All 97 trial accounts also hold a paid subscription','Use subscriptions.is_trial'),
('accounts','country','FLAG',0,'58 rows say UK; the ISO-2 code is GB','Kept as is; map UK to GB if a map visual needs it'),
('subscriptions','churn_flag, end_date','FLAG',1,'churn_flag is true exactly when end_date is set (486 rows)','These define churn; never predictors'),
('subscriptions','is_trial','FLAG',0,'778 trials, all with MRR 0; 78 of the 486 ended subscriptions are trials','Report paid and trial churn separately'),
('subscriptions','start_date = end_date','FLAG',0,'13 subscriptions start and end on the same day','is_zero_day'),
('subscriptions','upgrade_flag, downgrade_flag','FLAG',0,'Both true on 23 rows','is_up_and_down'),
('subscriptions','all except subscription_id','FLAG',0,'4 extra rows identical to another apart from the ID','is_possible_duplicate; kept, MRR effect reported'),
('feature_usage','usage_id','FLAG',0,'21 IDs each used for 2 different events (42 rows)','usage_sk is the key; is_reused_usage_id'),
('feature_usage','usage_date','QUARANTINE',0,'19142 rows before subscription start, 290 after end','dq.quarantine_feature_usage'),
('feature_usage','is_beta_feature','FLAG',0,'All 40 features appear as both beta and non-beta','Attribute of the event, not of the feature'),
('feature_usage','error_count','FLAG',0,'17 rows have more errors than uses','is_error_gt_usage'),
('support_tickets','submitted_at','QUARANTINE',0,'1077 of 2000 tickets are dated before account signup','dq.quarantine_support_ticket'),
('support_tickets','satisfaction_score','FLAG',0,'825 of 2000 are blank; only 3, 4 and 5 occur','Leave NULL; report response count beside any average'),
('support_tickets','first_response_time_minutes','FLAG',0,'36 tickets were answered after they were closed','is_response_after_close'),
('churn_events','churn_date','QUARANTINE',1,'53 events precede the first subscription; only 6 of 600 match a subscription end','dq.quarantine_churn_event'),
('churn_events','preceding_upgrade_flag','EXCLUDE',1,'123 true, 34 backed by an upgrade in the prior 90 days','Recompute from subscriptions if needed'),
('churn_events','preceding_downgrade_flag','EXCLUDE',1,'53 true, 8 backed by a downgrade in the prior 90 days','Recompute from subscriptions if needed'),
('churn_events','is_reactivation','FLAG',1,'26 of 61 reactivations have no earlier churn event','is_reactivation_unbacked'),
('churn_events','reason_code, feedback_text','FLAG',1,'Reason and comment do not line up; 95 unknown, 148 blank comments','Never combine; do not rank churn causes from them'),
('churn_events','refund_amount_usd','FLAG',1,'Recorded with the churn event itself','Descriptive only');
GO

/* ---------- 2. Raw: every column as text, exactly as in the file ---------- */
DROP TABLE IF EXISTS raw.accounts, raw.subscriptions, raw.feature_usage, raw.support_tickets, raw.churn_events;
CREATE TABLE raw.accounts (account_id varchar(50), account_name varchar(200), industry varchar(50), country varchar(50),
    signup_date varchar(50), referral_source varchar(50), plan_tier varchar(50), seats varchar(50), is_trial varchar(50), churn_flag varchar(50));
CREATE TABLE raw.subscriptions (subscription_id varchar(50), account_id varchar(50), start_date varchar(50), end_date varchar(50),
    plan_tier varchar(50), seats varchar(50), mrr_amount varchar(50), arr_amount varchar(50), is_trial varchar(50), upgrade_flag varchar(50),
    downgrade_flag varchar(50), churn_flag varchar(50), billing_frequency varchar(50), auto_renew_flag varchar(50));
CREATE TABLE raw.feature_usage (usage_id varchar(50), subscription_id varchar(50), usage_date varchar(50), feature_name varchar(50),
    usage_count varchar(50), usage_duration_secs varchar(50), error_count varchar(50), is_beta_feature varchar(50));
CREATE TABLE raw.support_tickets (ticket_id varchar(50), account_id varchar(50), submitted_at varchar(50), closed_at varchar(50),
    resolution_time_hours varchar(50), priority varchar(50), first_response_time_minutes varchar(50), satisfaction_score varchar(50), escalation_flag varchar(50));
CREATE TABLE raw.churn_events (churn_event_id varchar(50), account_id varchar(50), churn_date varchar(50), reason_code varchar(50),
    refund_amount_usd varchar(50), preceding_upgrade_flag varchar(50), preceding_downgrade_flag varchar(50), is_reactivation varchar(50), feedback_text varchar(400));
GO
CREATE OR ALTER PROCEDURE raw.load_all @folder nvarchar(400) AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @t sysname, @expected int, @n int, @sql nvarchar(max);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR
        SELECT t, n FROM (VALUES ('accounts',500),('subscriptions',5000),('feature_usage',25000),('support_tickets',2000),('churn_events',600)) v(t, n);
    OPEN c; FETCH NEXT FROM c INTO @t, @expected;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @sql = N'TRUNCATE TABLE raw.' + QUOTENAME(@t) + N';
            BULK INSERT raw.' + QUOTENAME(@t) + N' FROM ''' + REPLACE(@folder + N'ravenstack_' + @t + N'.csv', '''', '''''') + N'''
            WITH (FORMAT = ''CSV'', FIRSTROW = 2, ROWTERMINATOR = ''0x0d0a'', KEEPNULLS, TABLOCK, MAXERRORS = 0);
            SELECT @n = COUNT(*) FROM raw.' + QUOTENAME(@t) + N';';
        EXEC sp_executesql @sql, N'@n int OUTPUT', @n OUTPUT;
        DECLARE @step varchar(120) = 'load raw.' + @t;
        EXEC dq.check_rows @step, NULL, @n, @expected;
        FETCH NEXT FROM c INTO @t, @expected;
    END;
END;
GO

/* ---------- 3. Staging: types, exact-row dedupe, flags, window status ---------- */
CREATE OR ALTER PROCEDURE stg.build_all AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @b int, @a int, @x int;

    /* 3a. DEDUPE RULE: remove a row only if EVERY column matches another row.
           SELECT DISTINCT over all columns does exactly that. The audit found
           none, so expected removals are 0 in all five tables. */
    DROP TABLE IF EXISTS stg.accounts, stg.subscriptions, stg.feature_usage, stg.support_tickets, stg.churn_events;

    SELECT account_id, account_name, industry, country, TRY_CONVERT(date, signup_date, 23) AS signup_date, referral_source, plan_tier,
           TRY_CAST(seats AS int) AS seats, TRY_CAST(is_trial AS bit) AS is_trial, TRY_CAST(churn_flag AS bit) AS churn_flag
    INTO stg.accounts FROM (SELECT DISTINCT * FROM raw.accounts) r;
    SELECT @b = COUNT(*) FROM raw.accounts; SELECT @a = COUNT(*) FROM stg.accounts;
    EXEC dq.check_rows 'dedupe accounts (exact rows)', @b, @a, 500;

    SELECT r.subscription_id, r.account_id, TRY_CONVERT(date, r.start_date, 23) AS start_date, TRY_CONVERT(date, r.end_date, 23) AS end_date,
           r.plan_tier, TRY_CAST(r.seats AS int) AS seats, TRY_CAST(r.mrr_amount AS decimal(12,2)) AS mrr_amount,
           TRY_CAST(r.arr_amount AS decimal(12,2)) AS arr_amount, TRY_CAST(r.is_trial AS bit) AS is_trial,
           TRY_CAST(r.upgrade_flag AS bit) AS upgrade_flag, TRY_CAST(r.downgrade_flag AS bit) AS downgrade_flag,
           TRY_CAST(r.churn_flag AS bit) AS churn_flag, r.billing_frequency, TRY_CAST(r.auto_renew_flag AS bit) AS auto_renew_flag,
           -- 2nd and later rows that match another row on everything except subscription_id
           CAST(CASE WHEN ROW_NUMBER() OVER (PARTITION BY r.account_id, r.start_date, r.end_date, r.plan_tier, r.seats, r.mrr_amount,
                r.arr_amount, r.is_trial, r.upgrade_flag, r.downgrade_flag, r.churn_flag, r.billing_frequency, r.auto_renew_flag
                ORDER BY r.subscription_id) > 1 THEN 1 ELSE 0 END AS bit) AS is_possible_duplicate
    INTO stg.subscriptions FROM (SELECT DISTINCT * FROM raw.subscriptions) r;
    SELECT @b = COUNT(*) FROM raw.subscriptions; SELECT @a = COUNT(*) FROM stg.subscriptions;
    EXEC dq.check_rows 'dedupe subscriptions (exact rows)', @b, @a, 5000;

    SELECT IDENTITY(int, 1, 1) AS usage_sk,          -- usage_id is not unique, so it cannot be the key
           r.usage_id, r.subscription_id, TRY_CONVERT(date, r.usage_date, 23) AS usage_date, r.feature_name,
           TRY_CAST(r.usage_count AS int) AS usage_count, TRY_CAST(r.usage_duration_secs AS int) AS usage_duration_secs,
           TRY_CAST(r.error_count AS int) AS error_count, TRY_CAST(r.is_beta_feature AS bit) AS is_beta_feature,
           CAST(CASE WHEN COUNT(*) OVER (PARTITION BY r.usage_id) > 1 THEN 1 ELSE 0 END AS bit) AS is_reused_usage_id,
           CAST(NULL AS varchar(30)) AS quarantine_reason
    INTO stg.feature_usage FROM (SELECT DISTINCT * FROM raw.feature_usage) r;
    SELECT @b = COUNT(*) FROM raw.feature_usage; SELECT @a = COUNT(*) FROM stg.feature_usage;
    EXEC dq.check_rows 'dedupe feature_usage (exact rows, NOT usage_id)', @b, @a, 25000;

    SELECT ticket_id, account_id, TRY_CONVERT(date, submitted_at, 23) AS submitted_date, TRY_CONVERT(datetime2(0), closed_at, 120) AS closed_at,
           TRY_CAST(resolution_time_hours AS decimal(6,1)) AS resolution_time_hours, priority,
           TRY_CAST(first_response_time_minutes AS int) AS first_response_time_minutes,
           TRY_CAST(TRY_CAST(satisfaction_score AS decimal(3,1)) AS tinyint) AS satisfaction_score,   -- text is '4.0'; a direct cast to int gives NULL
           TRY_CAST(escalation_flag AS bit) AS escalation_flag, CAST(NULL AS varchar(30)) AS quarantine_reason
    INTO stg.support_tickets FROM (SELECT DISTINCT * FROM raw.support_tickets) r;
    SELECT @b = COUNT(*) FROM raw.support_tickets; SELECT @a = COUNT(*) FROM stg.support_tickets;
    EXEC dq.check_rows 'dedupe support_tickets (exact rows)', @b, @a, 2000;

    SELECT churn_event_id, account_id, TRY_CONVERT(date, churn_date, 23) AS churn_date, reason_code,
           TRY_CAST(refund_amount_usd AS decimal(10,2)) AS refund_amount_usd, TRY_CAST(preceding_upgrade_flag AS bit) AS preceding_upgrade_flag,
           TRY_CAST(preceding_downgrade_flag AS bit) AS preceding_downgrade_flag, TRY_CAST(is_reactivation AS bit) AS is_reactivation, feedback_text,
           CAST(CASE WHEN ROW_NUMBER() OVER (PARTITION BY account_id, churn_date ORDER BY churn_event_id) > 1 THEN 1 ELSE 0 END AS bit) AS is_same_day_repeat,
           -- date order, counted before quarantine
           ROW_NUMBER() OVER (PARTITION BY account_id ORDER BY churn_date, churn_event_id) AS event_no,
           CAST(NULL AS varchar(30)) AS quarantine_reason
    INTO stg.churn_events FROM (SELECT DISTINCT * FROM raw.churn_events) r;
    SELECT @b = COUNT(*) FROM raw.churn_events; SELECT @a = COUNT(*) FROM stg.churn_events;
    EXEC dq.check_rows 'dedupe churn_events (exact rows)', @b, @a, 600;

    /* 3b. No value may be lost in type conversion (text present, typed value NULL). */
    SELECT @x = COUNT(*) FROM stg.accounts WHERE signup_date IS NULL OR seats IS NULL OR is_trial IS NULL OR churn_flag IS NULL;
    EXEC dq.check_rows 'accounts: failed conversions', 500, @x, 0, 'INVARIANT';
    SELECT @x = COUNT(*) FROM stg.subscriptions s JOIN raw.subscriptions r ON r.subscription_id = s.subscription_id
    WHERE s.start_date IS NULL OR (r.end_date IS NOT NULL AND s.end_date IS NULL) OR s.seats IS NULL OR s.mrr_amount IS NULL OR s.arr_amount IS NULL
       OR s.is_trial IS NULL OR s.upgrade_flag IS NULL OR s.downgrade_flag IS NULL OR s.churn_flag IS NULL OR s.auto_renew_flag IS NULL;
    EXEC dq.check_rows 'subscriptions: failed conversions', 5000, @x, 0, 'INVARIANT';
    SELECT @x = COUNT(*) FROM stg.feature_usage WHERE usage_date IS NULL OR usage_count IS NULL OR usage_duration_secs IS NULL OR error_count IS NULL OR is_beta_feature IS NULL;
    EXEC dq.check_rows 'feature_usage: failed conversions', 25000, @x, 0, 'INVARIANT';
    SELECT @x = COUNT(*) FROM stg.support_tickets t JOIN raw.support_tickets r ON r.ticket_id = t.ticket_id
    WHERE t.submitted_date IS NULL OR t.closed_at IS NULL OR t.resolution_time_hours IS NULL OR t.first_response_time_minutes IS NULL
       OR t.escalation_flag IS NULL OR (r.satisfaction_score IS NOT NULL AND t.satisfaction_score IS NULL);
    EXEC dq.check_rows 'support_tickets: failed conversions', 2000, @x, 0, 'INVARIANT';
    SELECT @x = COUNT(*) FROM stg.churn_events WHERE churn_date IS NULL OR refund_amount_usd IS NULL OR preceding_upgrade_flag IS NULL OR preceding_downgrade_flag IS NULL OR is_reactivation IS NULL;
    EXEC dq.check_rows 'churn_events: failed conversions', 600, @x, 0, 'INVARIANT';

    /* 3c. Keys: unique where the audit says so, and joins neither drop nor multiply rows. */
    SELECT @a = COUNT(DISTINCT account_id) FROM stg.accounts;           EXEC dq.check_rows 'distinct account_id', 500, @a, 500;
    SELECT @a = COUNT(DISTINCT subscription_id) FROM stg.subscriptions; EXEC dq.check_rows 'distinct subscription_id', 5000, @a, 5000;
    SELECT @a = COUNT(DISTINCT ticket_id) FROM stg.support_tickets;     EXEC dq.check_rows 'distinct ticket_id', 2000, @a, 2000;
    SELECT @a = COUNT(DISTINCT churn_event_id) FROM stg.churn_events;   EXEC dq.check_rows 'distinct churn_event_id', 600, @a, 600;
    SELECT @a = COUNT(DISTINCT usage_id) FROM stg.feature_usage;        EXEC dq.check_rows 'distinct usage_id (21 fewer than rows)', 25000, @a, 24979;
    SELECT @b = COUNT(*) FROM stg.subscriptions;   SELECT @a = COUNT(*) FROM stg.subscriptions s JOIN stg.accounts a ON a.account_id = s.account_id;
    EXEC dq.check_rows 'join subscriptions -> accounts', @b, @a, @b, 'INVARIANT';
    SELECT @b = COUNT(*) FROM stg.feature_usage;   SELECT @a = COUNT(*) FROM stg.feature_usage u JOIN stg.subscriptions s ON s.subscription_id = u.subscription_id;
    EXEC dq.check_rows 'join feature_usage -> subscriptions', @b, @a, @b, 'INVARIANT';
    SELECT @b = COUNT(*) FROM stg.support_tickets; SELECT @a = COUNT(*) FROM stg.support_tickets t JOIN stg.accounts a ON a.account_id = t.account_id;
    EXEC dq.check_rows 'join support_tickets -> accounts', @b, @a, @b, 'INVARIANT';
    SELECT @b = COUNT(*) FROM stg.churn_events;    SELECT @a = COUNT(*) FROM stg.churn_events c JOIN stg.accounts a ON a.account_id = c.account_id;
    EXEC dq.check_rows 'join churn_events -> accounts', @b, @a, @b, 'INVARIANT';

    /* 3d. DATE-WINDOW RULES. Boundary days are inside the window. */
    UPDATE u SET quarantine_reason = CASE WHEN u.usage_date < s.start_date THEN 'BEFORE_SUB_START'
                                          WHEN u.usage_date > s.end_date   THEN 'AFTER_SUB_END' END   -- open sub: end_date NULL, so no upper limit
    FROM stg.feature_usage u JOIN stg.subscriptions s ON s.subscription_id = u.subscription_id;

    UPDATE t SET quarantine_reason = CASE WHEN t.submitted_date < a.signup_date THEN 'BEFORE_SIGNUP' END
    FROM stg.support_tickets t JOIN stg.accounts a ON a.account_id = t.account_id;

    UPDATE c SET quarantine_reason = CASE WHEN c.churn_date < f.first_start THEN 'BEFORE_FIRST_SUB' END
    FROM stg.churn_events c JOIN (SELECT account_id, MIN(start_date) AS first_start FROM stg.subscriptions GROUP BY account_id) f ON f.account_id = c.account_id;

    SELECT @a = COUNT(*) FROM stg.feature_usage   WHERE quarantine_reason = 'BEFORE_SUB_START'; EXEC dq.check_rows 'usage before subscription start', 25000, @a, 19142;
    SELECT @a = COUNT(*) FROM stg.feature_usage   WHERE quarantine_reason = 'AFTER_SUB_END';    EXEC dq.check_rows 'usage after subscription end', 25000, @a, 290;
    SELECT @a = COUNT(*) FROM stg.support_tickets WHERE quarantine_reason = 'BEFORE_SIGNUP';    EXEC dq.check_rows 'tickets before signup', 2000, @a, 1077;
    SELECT @a = COUNT(*) FROM stg.churn_events    WHERE quarantine_reason = 'BEFORE_FIRST_SUB'; EXEC dq.check_rows 'churn events before first subscription', 600, @a, 53;
    SELECT @a = COUNT(*) FROM stg.subscriptions s JOIN stg.accounts a ON a.account_id = s.account_id WHERE s.start_date < a.signup_date OR s.end_date < s.start_date;
    EXEC dq.check_rows 'subscriptions with impossible dates', 5000, @a, 0;

    /* 3e. Flag counts: rows kept, but marked. */
    SELECT @a = COUNT(*) FROM stg.feature_usage WHERE is_reused_usage_id = 1;      EXEC dq.check_rows 'flag: usage rows sharing a usage_id', 25000, @a, 42;
    SELECT @a = COUNT(*) FROM stg.feature_usage WHERE error_count > usage_count;   EXEC dq.check_rows 'flag: more errors than uses', 25000, @a, 17;
    SELECT @a = COUNT(*) FROM stg.subscriptions WHERE is_possible_duplicate = 1;   EXEC dq.check_rows 'flag: possible duplicate subscriptions', 5000, @a, 4;
    SELECT @a = COUNT(*) FROM stg.subscriptions WHERE end_date = start_date;       EXEC dq.check_rows 'flag: zero-day subscriptions', 5000, @a, 13;
    SELECT @a = COUNT(*) FROM stg.subscriptions WHERE upgrade_flag = 1 AND downgrade_flag = 1; EXEC dq.check_rows 'flag: upgrade and downgrade together', 5000, @a, 23;
    SELECT @a = COUNT(*) FROM stg.support_tickets WHERE first_response_time_minutes > resolution_time_hours * 60; EXEC dq.check_rows 'flag: first response after close', 2000, @a, 36;
    SELECT @a = COUNT(*) FROM stg.support_tickets WHERE satisfaction_score IS NULL; EXEC dq.check_rows 'flag: blank satisfaction score', 2000, @a, 825;
    SELECT @a = COUNT(*) FROM stg.churn_events WHERE is_same_day_repeat = 1;       EXEC dq.check_rows 'flag: repeat churn event, same account and day', 600, @a, 1;
    SELECT @a = COUNT(*) FROM stg.churn_events WHERE is_reactivation = 1 AND event_no = 1; EXEC dq.check_rows 'flag: reactivation with no earlier churn', 600, @a, 26;

    /* 3f. Churn sources: these must still disagree exactly as audited. */
    SELECT @a = COUNT(*) FROM stg.accounts WHERE churn_flag = 1;                        EXEC dq.check_rows 'churned accounts: accounts.churn_flag', 500, @a, 110;
    SELECT @a = COUNT(DISTINCT account_id) FROM stg.churn_events;                       EXEC dq.check_rows 'churned accounts: churn_events', 500, @a, 352;
    SELECT @a = COUNT(DISTINCT account_id) FROM stg.subscriptions WHERE churn_flag = 1; EXEC dq.check_rows 'churned accounts: subscriptions', 500, @a, 312;
    SELECT @a = COUNT(*) FROM stg.subscriptions WHERE churn_flag = 1;                   EXEC dq.check_rows 'churned subscriptions', 5000, @a, 486;
    SELECT @a = COUNT(*) FROM stg.subscriptions WHERE churn_flag = 1 AND is_trial = 1;  EXEC dq.check_rows 'churned subscriptions that are trials', 486, @a, 78;
    SELECT @a = COUNT(*) FROM stg.subscriptions WHERE (churn_flag = 1 AND end_date IS NULL) OR (churn_flag = 0 AND end_date IS NOT NULL);
    EXEC dq.check_rows 'churn_flag disagrees with end_date', 5000, @a, 0;
    SELECT @a = COUNT(DISTINCT account_id) FROM stg.subscriptions WHERE end_date IS NULL; EXEC dq.check_rows 'accounts that still have an open subscription', 500, @a, 500;
END;
GO

/* ---------- 4. Mart ---------- */
DROP VIEW IF EXISTS mart.v_kpi_churn_monthly, mart.v_kpi_churn_summary, mart.v_churn;
DROP TABLE IF EXISTS mart.fact_feature_usage, mart.fact_support_ticket, mart.fact_churn_event, mart.fact_subscription, mart.dim_account, mart.dim_date;
CREATE TABLE mart.dim_date (date_key date PRIMARY KEY, year_no smallint NOT NULL, month_no tinyint NOT NULL, month_start date NOT NULL, month_end date NOT NULL);
CREATE TABLE mart.dim_account (account_id varchar(50) PRIMARY KEY, account_name varchar(200) NOT NULL, industry varchar(50) NOT NULL,
    country varchar(50) NOT NULL, referral_source varchar(50) NOT NULL, signup_date date NOT NULL REFERENCES mart.dim_date,
    signup_cohort_month date NOT NULL);
CREATE TABLE mart.fact_subscription (subscription_id varchar(50) PRIMARY KEY, account_id varchar(50) NOT NULL REFERENCES mart.dim_account,
    start_date date NOT NULL REFERENCES mart.dim_date, end_date date NULL REFERENCES mart.dim_date, plan_tier varchar(50) NOT NULL, seats int NOT NULL,
    mrr_amount decimal(12,2) NOT NULL, arr_amount decimal(12,2) NOT NULL, billing_frequency varchar(50) NOT NULL, auto_renew_flag bit NOT NULL,
    is_trial bit NOT NULL, upgrade_flag bit NOT NULL, downgrade_flag bit NOT NULL, is_churned bit NOT NULL,
    is_zero_day bit NOT NULL, is_up_and_down bit NOT NULL, is_possible_duplicate bit NOT NULL);
CREATE TABLE mart.fact_feature_usage (usage_sk int PRIMARY KEY, usage_id varchar(50) NOT NULL, subscription_id varchar(50) NOT NULL REFERENCES mart.fact_subscription,
    account_id varchar(50) NOT NULL REFERENCES mart.dim_account, usage_date date NOT NULL REFERENCES mart.dim_date, feature_name varchar(50) NOT NULL,
    usage_count int NOT NULL, usage_duration_secs int NOT NULL, error_count int NOT NULL, is_beta_feature bit NOT NULL,
    is_reused_usage_id bit NOT NULL, is_error_gt_usage bit NOT NULL);
CREATE TABLE mart.fact_support_ticket (ticket_id varchar(50) PRIMARY KEY, account_id varchar(50) NOT NULL REFERENCES mart.dim_account,
    submitted_date date NOT NULL REFERENCES mart.dim_date, closed_at datetime2(0) NOT NULL, resolution_time_hours decimal(6,1) NOT NULL, priority varchar(50) NOT NULL,
    first_response_time_minutes int NOT NULL, satisfaction_score tinyint NULL, escalation_flag bit NOT NULL, is_response_after_close bit NOT NULL);
CREATE TABLE mart.fact_churn_event (churn_event_id varchar(50) PRIMARY KEY, account_id varchar(50) NOT NULL REFERENCES mart.dim_account,
    churn_date date NOT NULL REFERENCES mart.dim_date, reason_code varchar(50) NOT NULL, feedback_text varchar(400) NULL, refund_amount_usd decimal(10,2) NOT NULL,
    is_reactivation bit NOT NULL, is_reactivation_unbacked bit NOT NULL, is_same_day_repeat bit NOT NULL);
GO
/* OFFICIAL CHURN SOURCE (confirmed 31 Dec 2026): subscriptions, churn_flag with end_date.
   It counts lost subscriptions, not lost customers. churn_events is descriptive only.

   PAID / TRIAL: every KPI view carries subscription_type. Do not add the two together:
   a trial end has no MRR, and the data does not say whether the trial converted. */
CREATE VIEW mart.v_churn AS
SELECT subscription_id, account_id, CASE WHEN is_trial = 1 THEN 'Trial' ELSE 'Paid' END AS subscription_type,
       end_date AS churn_date, plan_tier, mrr_amount AS mrr_lost, is_zero_day
FROM mart.fact_subscription
WHERE is_churned = 1;
GO
-- One row per type, all time. accounts_with_an_end overlaps between types, so never sum it.
CREATE VIEW mart.v_kpi_churn_summary AS
SELECT CASE WHEN is_trial = 1 THEN 'Trial' ELSE 'Paid' END AS subscription_type,
       COUNT(*) AS subscriptions_started,
       SUM(CASE WHEN is_churned = 1 THEN 1 ELSE 0 END) AS subscriptions_ended,
       SUM(CASE WHEN is_churned = 0 THEN 1 ELSE 0 END) AS subscriptions_open,
       COUNT(DISTINCT CASE WHEN is_churned = 1 THEN account_id END) AS accounts_with_an_end,
       SUM(CASE WHEN is_churned = 1 THEN mrr_amount ELSE 0 END) AS mrr_lost,
       SUM(CASE WHEN is_churned = 0 THEN mrr_amount ELSE 0 END) AS mrr_open
FROM mart.fact_subscription
GROUP BY CASE WHEN is_trial = 1 THEN 'Trial' ELSE 'Paid' END;
GO
/* One row per month and type. opening + new - ended = closing.
   Open at month end = started on or before that day and not ended by it.
   Churn rate = ended in the month AND open when it began / opening count, so a
   subscription that starts and ends in the same month is in ended_subs but not the rate.
   MRR rates are NULL for trials, which have no MRR. */
CREATE VIEW mart.v_kpi_churn_monthly AS
WITH m AS (SELECT DISTINCT month_start, month_end FROM mart.dim_date),
     t AS (SELECT subscription_type FROM (VALUES ('Paid'), ('Trial')) v(subscription_type)),
     s AS (SELECT start_date, end_date, mrr_amount, CASE WHEN is_trial = 1 THEN 'Trial' ELSE 'Paid' END AS subscription_type FROM mart.fact_subscription),
     k AS (
        SELECT m.month_start, t.subscription_type,
               COUNT(CASE WHEN s.start_date < m.month_start AND (s.end_date IS NULL OR s.end_date >= m.month_start) THEN 1 END) AS opening_subs,
               COUNT(CASE WHEN s.start_date BETWEEN m.month_start AND m.month_end THEN 1 END) AS new_subs,
               COUNT(CASE WHEN s.end_date   BETWEEN m.month_start AND m.month_end THEN 1 END) AS ended_subs,
               COUNT(CASE WHEN s.end_date   BETWEEN m.month_start AND m.month_end AND s.start_date < m.month_start THEN 1 END) AS ended_from_opening,
               COUNT(CASE WHEN s.start_date <= m.month_end AND (s.end_date IS NULL OR s.end_date > m.month_end) THEN 1 END) AS closing_subs,
               SUM(CASE WHEN s.start_date < m.month_start AND (s.end_date IS NULL OR s.end_date >= m.month_start) THEN s.mrr_amount ELSE 0 END) AS opening_mrr,
               SUM(CASE WHEN s.end_date BETWEEN m.month_start AND m.month_end THEN s.mrr_amount ELSE 0 END) AS mrr_lost,
               SUM(CASE WHEN s.end_date BETWEEN m.month_start AND m.month_end AND s.start_date < m.month_start THEN s.mrr_amount ELSE 0 END) AS mrr_lost_from_opening,
               SUM(CASE WHEN s.start_date <= m.month_end AND (s.end_date IS NULL OR s.end_date > m.month_end) THEN s.mrr_amount ELSE 0 END) AS closing_mrr
        FROM m CROSS JOIN t JOIN s ON s.subscription_type = t.subscription_type
        GROUP BY m.month_start, t.subscription_type)
SELECT month_start, subscription_type, opening_subs, new_subs, ended_subs, ended_from_opening, closing_subs,
       CAST(1.0 * ended_from_opening / NULLIF(opening_subs, 0) AS decimal(9,4)) AS subscription_churn_rate,
       opening_mrr, mrr_lost, mrr_lost_from_opening, closing_mrr,
       CAST(mrr_lost_from_opening / NULLIF(opening_mrr, 0) AS decimal(9,4)) AS mrr_churn_rate
FROM k;
GO
CREATE OR ALTER PROCEDURE mart.clear_all AS
BEGIN
    SET NOCOUNT ON;
    DELETE mart.fact_feature_usage; DELETE mart.fact_support_ticket; DELETE mart.fact_churn_event;
    DELETE mart.fact_subscription;  DELETE mart.dim_account;         DELETE mart.dim_date;
END;
GO
CREATE OR ALTER PROCEDURE mart.build_all AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @b int, @a int, @q int, @s int;

    INSERT mart.dim_date
    SELECT d, YEAR(d), MONTH(d), DATEFROMPARTS(YEAR(d), MONTH(d), 1), EOMONTH(d)
    FROM (SELECT DATEADD(day, n, CAST('2023-01-01' AS date)) AS d
          FROM (SELECT TOP (731) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS n FROM sys.all_objects a CROSS JOIN sys.all_objects b) x) y;
    SELECT @a = COUNT(*) FROM mart.dim_date;
    EXEC dq.check_rows 'mart.dim_date (2023-01-01 to 2024-12-31)', NULL, @a, 731;

    INSERT mart.dim_account
    SELECT account_id, account_name, industry, country, referral_source, signup_date, DATEFROMPARTS(YEAR(signup_date), MONTH(signup_date), 1) FROM stg.accounts;
    SELECT @b = COUNT(*) FROM stg.accounts; SELECT @a = COUNT(*) FROM mart.dim_account;
    EXEC dq.check_rows 'mart.dim_account', @b, @a, 500;

    INSERT mart.fact_subscription
    SELECT subscription_id, account_id, start_date, end_date, plan_tier, seats, mrr_amount, arr_amount, billing_frequency, auto_renew_flag,
           is_trial, upgrade_flag, downgrade_flag, churn_flag,
           CASE WHEN end_date = start_date THEN 1 ELSE 0 END, CASE WHEN upgrade_flag = 1 AND downgrade_flag = 1 THEN 1 ELSE 0 END, is_possible_duplicate
    FROM stg.subscriptions;
    SELECT @b = COUNT(*) FROM stg.subscriptions; SELECT @a = COUNT(*) FROM mart.fact_subscription;
    EXEC dq.check_rows 'mart.fact_subscription', @b, @a, 5000;

    /* Quarantine tables keep every column plus the reason. Nothing is deleted. */
    DROP TABLE IF EXISTS dq.quarantine_feature_usage, dq.quarantine_support_ticket, dq.quarantine_churn_event;
    SELECT * INTO dq.quarantine_feature_usage  FROM stg.feature_usage   WHERE quarantine_reason IS NOT NULL;
    SELECT * INTO dq.quarantine_support_ticket FROM stg.support_tickets WHERE quarantine_reason IS NOT NULL;
    SELECT * INTO dq.quarantine_churn_event    FROM stg.churn_events    WHERE quarantine_reason IS NOT NULL;

    INSERT mart.fact_feature_usage
    SELECT u.usage_sk, u.usage_id, u.subscription_id, s.account_id, u.usage_date, u.feature_name, u.usage_count, u.usage_duration_secs, u.error_count,
           u.is_beta_feature, u.is_reused_usage_id, CASE WHEN u.error_count > u.usage_count THEN 1 ELSE 0 END
    FROM stg.feature_usage u JOIN stg.subscriptions s ON s.subscription_id = u.subscription_id
    WHERE u.quarantine_reason IS NULL;
    SELECT @b = COUNT(*) FROM stg.feature_usage; SELECT @a = COUNT(*) FROM mart.fact_feature_usage; SELECT @q = COUNT(*) FROM dq.quarantine_feature_usage;
    SET @s = @a + @q;
    EXEC dq.check_rows 'mart.fact_feature_usage', @b, @a, 5568;
    EXEC dq.check_rows 'dq.quarantine_feature_usage', @b, @q, 19432;
    EXEC dq.check_rows 'usage: mart + quarantine = staging', @b, @s, @b, 'INVARIANT';

    INSERT mart.fact_support_ticket
    SELECT ticket_id, account_id, submitted_date, closed_at, resolution_time_hours, priority, first_response_time_minutes, satisfaction_score, escalation_flag,
           CASE WHEN first_response_time_minutes > resolution_time_hours * 60 THEN 1 ELSE 0 END
    FROM stg.support_tickets WHERE quarantine_reason IS NULL;
    SELECT @b = COUNT(*) FROM stg.support_tickets; SELECT @a = COUNT(*) FROM mart.fact_support_ticket; SELECT @q = COUNT(*) FROM dq.quarantine_support_ticket;
    SET @s = @a + @q;
    EXEC dq.check_rows 'mart.fact_support_ticket', @b, @a, 923;
    EXEC dq.check_rows 'dq.quarantine_support_ticket', @b, @q, 1077;
    EXEC dq.check_rows 'tickets: mart + quarantine = staging', @b, @s, @b, 'INVARIANT';

    INSERT mart.fact_churn_event
    SELECT churn_event_id, account_id, churn_date, reason_code, feedback_text, refund_amount_usd, is_reactivation,
           CASE WHEN is_reactivation = 1 AND event_no = 1 THEN 1 ELSE 0 END, is_same_day_repeat
    FROM stg.churn_events WHERE quarantine_reason IS NULL;
    SELECT @b = COUNT(*) FROM stg.churn_events; SELECT @a = COUNT(*) FROM mart.fact_churn_event; SELECT @q = COUNT(*) FROM dq.quarantine_churn_event;
    SET @s = @a + @q;
    EXEC dq.check_rows 'mart.fact_churn_event', @b, @a, 547;
    EXEC dq.check_rows 'dq.quarantine_churn_event', @b, @q, 53;
    EXEC dq.check_rows 'churn events: mart + quarantine = staging', @b, @s, @b, 'INVARIANT';

    /* KPI views: paid and trial stay separate and reconcile to the fact table. */
    SELECT @a = COUNT(*) FROM mart.v_churn;                                      EXEC dq.check_rows 'v_churn: all ended subscriptions', 5000, @a, 486;
    SELECT @a = COUNT(*) FROM mart.v_churn WHERE subscription_type = 'Paid';     EXEC dq.check_rows 'v_churn: paid', 486, @a, 408;
    SELECT @a = COUNT(*) FROM mart.v_churn WHERE subscription_type = 'Trial';    EXEC dq.check_rows 'v_churn: trial', 486, @a, 78;
    SELECT @a = COUNT(*) FROM mart.v_churn WHERE subscription_type = 'Trial' AND mrr_lost <> 0; EXEC dq.check_rows 'v_churn: trial ends carrying MRR', 78, @a, 0;
    SELECT @a = subscriptions_ended FROM mart.v_kpi_churn_summary WHERE subscription_type = 'Paid';  EXEC dq.check_rows 'summary: paid ended', 486, @a, 408;
    SELECT @a = subscriptions_ended FROM mart.v_kpi_churn_summary WHERE subscription_type = 'Trial'; EXEC dq.check_rows 'summary: trial ended', 486, @a, 78;
    SELECT @a = COUNT(*) FROM mart.v_kpi_churn_monthly;                          EXEC dq.check_rows 'monthly: 24 months x 2 types', NULL, @a, 48;
    SELECT @a = SUM(ended_subs) FROM mart.v_kpi_churn_monthly WHERE subscription_type = 'Paid';  EXEC dq.check_rows 'monthly: paid ended, all months', 486, @a, 408;
    SELECT @a = SUM(ended_subs) FROM mart.v_kpi_churn_monthly WHERE subscription_type = 'Trial'; EXEC dq.check_rows 'monthly: trial ended, all months', 486, @a, 78;
    SELECT @a = COUNT(*) FROM mart.v_kpi_churn_monthly WHERE opening_subs + new_subs - ended_subs <> closing_subs;
    EXEC dq.check_rows 'monthly: rows where opening + new - ended <> closing', 48, @a, 0, 'INVARIANT';
    -- last month must land on what is open now, in count and in MRR
    SELECT @a = COUNT(*) FROM mart.v_kpi_churn_monthly k JOIN mart.v_kpi_churn_summary y ON y.subscription_type = k.subscription_type
    WHERE k.month_start = '2024-12-01' AND (k.closing_subs <> y.subscriptions_open OR k.closing_mrr <> y.mrr_open);
    EXEC dq.check_rows 'monthly: final month differs from summary', 2, @a, 0;
    SELECT @a = COUNT(*) FROM (SELECT subscription_type, SUM(mrr_lost) AS x FROM mart.v_kpi_churn_monthly GROUP BY subscription_type) k
    JOIN mart.v_kpi_churn_summary y ON y.subscription_type = k.subscription_type WHERE k.x <> y.mrr_lost;
    EXEC dq.check_rows 'monthly: MRR lost differs from summary', 2, @a, 0;
END;
GO
CREATE OR ALTER PROCEDURE dq.run_all @folder nvarchar(400) AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    TRUNCATE TABLE dq.row_count_log;
    EXEC mart.clear_all;          -- never leave an old mart behind a failed run
    BEGIN TRY
        EXEC raw.load_all @folder;
        EXEC stg.build_all;
        EXEC mart.build_all;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK;
        EXEC mart.clear_all;      -- a check failed part-way: empty what was loaded
        THROW;
    END CATCH;
END;
GO

/* ---------- 5. RUN: set your folder (keep the trailing slash) ---------- */
DECLARE @folder nvarchar(400) = N'C:\Data\RavenStack\';
EXEC dq.run_all @folder;

SELECT log_id, step, check_type, rows_before, rows_after, rows_expected, status FROM dq.row_count_log ORDER BY log_id;
SELECT * FROM dq.trust_register ORDER BY table_name, action, column_name;

SELECT * FROM mart.v_kpi_churn_summary ORDER BY subscription_type;
SELECT * FROM mart.v_kpi_churn_monthly ORDER BY subscription_type, month_start;

-- MRR carried by the 4 possible duplicate subscriptions, against all open MRR
SELECT SUM(mrr_amount) AS open_mrr,
       SUM(CASE WHEN is_possible_duplicate = 1 THEN mrr_amount ELSE 0 END) AS open_mrr_possible_duplicates
FROM mart.fact_subscription WHERE end_date IS NULL;
GO
