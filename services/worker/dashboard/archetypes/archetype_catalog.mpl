from CandidatePayload import Candidate, CandidateQuery, Presentation, compare_ids, label

pub type Archetype do
  RevenueTotal
  RevenueOverTime
  OrderValue
  OrderValueDistribution
  RevenueByDimension
  Signups
  ActivationFunnel
  Retention
  ActiveUsers
  FeatureUsage
  FeatureBreakdown
  AccountActivity
  ActiveAccounts
  TopAccounts
  ErrorRate
  TopErrors
  RecentErrors
  LatencyPercentiles
  LatencyByRoute
  Throughput
  StatusBreakdown
  ReleaseComparison
  IngestionHealth
  UnparsedShare
  GenericCount
  GenericBytes
  GenericRatio
  GenericGeoCountry
  GenericVersion
end

fn defaults(archetype :: Archetype) -> (String, String, String, Int) do
  case archetype do
    RevenueTotal -> ("revenue_total", "Revenue", "Revenue", 100)
    RevenueOverTime -> ("revenue_over_time", "Revenue per day", "Revenue", 100)
    OrderValue -> ("order_value", "Average order value", "Revenue", 80)
    OrderValueDistribution -> ("order_value_distribution", "Order value distribution", "Revenue", 55)
    RevenueByDimension -> ("revenue_by_dimension", "Revenue by dimension", "Revenue", 75)
    Signups -> ("signups", "New users per day", "Growth", 90)
    ActivationFunnel -> ("activation_funnel", "Activation funnel", "Growth", 90)
    Retention -> ("retention", "Weekly user retention", "Growth", 85)
    ActiveUsers -> ("active_users", "Daily active users", "Usage", 85)
    FeatureUsage -> ("feature_usage", "Feature usage", "Usage", 70)
    FeatureBreakdown -> ("feature_breakdown", "Feature breakdown", "Usage", 60)
    AccountActivity -> ("account_activity", "Account activity", "Accounts", 75)
    ActiveAccounts -> ("active_accounts", "Daily active accounts", "Accounts", 70)
    TopAccounts -> ("top_accounts", "Top accounts by revenue", "Accounts", 80)
    ErrorRate -> ("error_rate", "Error rate", "Reliability", 70)
    TopErrors -> ("top_errors", "Top errors", "Reliability", 65)
    RecentErrors -> ("recent_errors", "Recent errors", "Reliability", 45)
    LatencyPercentiles -> ("latency_percentiles", "Latency percentiles", "Reliability", 60)
    LatencyByRoute -> ("latency_by_route", "Slowest routes", "Reliability", 55)
    Throughput -> ("throughput", "Requests per second", "Reliability", 50)
    StatusBreakdown -> ("status_breakdown", "Responses by status code", "Reliability", 50)
    ReleaseComparison -> ("release_comparison", "Error rate by release", "Reliability", 60)
    IngestionHealth -> ("ingestion_health", "Records per minute by service", "Ingestion", 40)
    UnparsedShare -> ("unparsed_share", "Unparsed share", "Ingestion", 40)
    GenericCount -> ("generic_count", "Count", "Usage", 35)
    GenericBytes -> ("generic_bytes", "Bytes", "Usage", 35)
    GenericRatio -> ("generic_ratio", "Ratio", "Usage", 35)
    GenericGeoCountry -> ("generic_geo_country", "Events by country", "Usage", 35)
    GenericVersion -> ("generic_version", "Events by version", "Usage", 35)
  end
end

pub fn candidate(archetype :: Archetype, ids :: List<String>, title :: Option<String>,
  reason :: String, relevance :: Option<Int>, plan :: CandidateQuery, views :: List<Presentation>) -> Candidate do
  let (id, default_title, page, base) = defaults(archetype)
  let bound_ids = List.sort(Set.to_list(Set.from_list(ids)), compare_ids)
  let material = String.join([id] ++ bound_ids, ":")
  Candidate {
    key: Crypto.sha256_hex(Bytes.from_utf8(material)), archetype: id, bound_ids: bound_ids,
    title: label(Option.unwrap_or(title, default_title), default_title, 160),
    reason: label(reason, default_title, 500),
    page: page, relevance_percent: Option.unwrap_or(relevance, base), query: plan, presentations: views
  }
end
