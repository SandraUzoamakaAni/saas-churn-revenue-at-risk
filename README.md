# SaaS Churn & Revenue at Risk

SQL Server pipeline that audits, quarantines and models SaaS subscription data.

## Key Findings & Business Recommendations

Paid subscriptions only, as of 31 December 2024. The data is synthetic, so read these with the [Data Caveats](#data-caveats) below.

### Key findings

1. **Enterprise drives the revenue loss, not a higher churn rate.** Enterprise accounts for 79% of lost MRR (926,345 of 1,179,139). About the same share of subscriptions ended on every plan: 10.1% Enterprise, 9.5% Pro and 9.4% Basic.
2. **Losses jumped at the end of 2024.** December alone holds 49% of all MRR lost (574,643). Monthly paid churn rose from 1.0% in August to 2.5% in December.
3. **Revenue is concentrated.** The top 50 of 500 accounts hold 27% of the 10,159,608 in open MRR.
4. **94 accounts have already lost two or more paid subscriptions.** They still hold 1,788,201 in open MRR, or 18% of the total.
5. **No segment stands out.** Differences in churn by plan, industry, country, referral source, billing frequency and auto-renew are no larger than chance would explain (chi-square test, 5% level).

### Recommendations

1. **Rank retention work by MRR, starting with Enterprise.** Saving one Enterprise subscription protects far more revenue than saving one on Basic.
2. **Review the 94 repeat-loss accounts first,** and give each of the top 50 accounts a named owner. This is a review list, not a churn forecast.
3. **Find out what changed in late 2024 before spending on it.** December is the last month in the data, so confirm the jump is real and not a cut-off effect.
4. **Hold off on discounts aimed at an industry, channel or billing type.** The data does not support targeting any of them.

Every number comes from [`sql/sandra_key_findings.sql`](sql/sandra_key_findings.sql).

## Data Caveats

_Author: Sandra_

This project uses RavenStack, a fully synthetic dataset by River @ Rivalytics. Results show method, not real customer behaviour. Counts below come from the 5 source CSVs, which cover January 2023 to December 2024.

- **Churn means lost subscriptions, not lost customers.** Churn is a subscription with an end date: 486 of 5,000. The 408 paid ends and 78 trial ends are always reported separately, because trials carry no revenue. All 500 accounts still hold an open subscription. The three churn sources disagree: 312 accounts by subscription, 352 by churn event, 110 by account flag.
- **Most product usage is excluded.** 19,432 of 25,000 usage rows (78%) fall outside their subscription's dates, so only 5,568 are used. With that much conflict, the remaining rows may be in range by chance, so usage is not presented as a driver of churn.
- **Over half of support tickets are excluded.** 1,077 of 2,000 are dated before the account signed up, leaving 923.
- **Churn reasons are descriptive only.** 53 of 600 churn events predate the account's first subscription and are excluded. Reason codes and customer comments often conflict.
- **Possible duplicates are kept and flagged.** 4 subscriptions match another on everything except ID. They carry 8,544 of 10,159,608 in open MRR (under 0.1%).
- **Some fields are never used as predictors.** Churn flags, end dates, refunds, churn reasons and reactivation flags are only known at or after churn, so using them would leak the answer.

Excluded rows are kept in quarantine tables with a reason, and every load, join and filter is checked by row count.
