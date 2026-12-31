# SaaS Churn & Revenue at Risk

SQL Server pipeline that audits, quarantines and models SaaS subscription data.

## Data Caveats

_Author: Sandra Uzoamaka Ani_

This project uses RavenStack, a fully synthetic dataset by River @ Rivalytics. Results show method, not real customer behaviour. Counts below come from the 5 source CSVs, which cover January 2023 to December 2024.

- **Churn means lost subscriptions, not lost customers.** Churn is a subscription with an end date: 486 of 5,000. The 408 paid ends and 78 trial ends are always reported separately, because trials carry no revenue. All 500 accounts still hold an open subscription. The three churn sources disagree: 312 accounts by subscription, 352 by churn event, 110 by account flag.
- **Most product usage is excluded.** 19,432 of 25,000 usage rows (78%) fall outside their subscription's dates, so only 5,568 are used. With that much conflict, the remaining rows may be in range by chance, so usage is not presented as a driver of churn.
- **Over half of support tickets are excluded.** 1,077 of 2,000 are dated before the account signed up, leaving 923.
- **Churn reasons are descriptive only.** 53 of 600 churn events predate the account's first subscription and are excluded. Reason codes and customer comments often conflict.
- **Possible duplicates are kept and flagged.** 4 subscriptions match another on everything except ID. They carry 8,544 of 10,159,608 in open MRR (under 0.1%).
- **Some fields are never used as predictors.** Churn flags, end dates, refunds, churn reasons and reactivation flags are only known at or after churn, so using them would leak the answer.

Excluded rows are kept in quarantine tables with a reason, and every load, join and filter is checked by row count.
