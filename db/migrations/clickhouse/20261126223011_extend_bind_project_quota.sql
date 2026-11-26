-- Migration: 20261126223011_extend_bind_project_quota.sql
-- Plan §9 Layer 3: Share `bind_project_quota` (`KEYED BY client_key`) across all four
-- short- and long-range read roles so per-project hourly budgets apply uniformly.

ALTER QUOTA bind_project_quota
    TO bind_chat_role, bind_chat_long_range_role, bind_dash_role, bind_dash_long_range_role;
