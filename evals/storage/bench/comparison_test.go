package main

import (
	"io"
	"net/http"
	"reflect"
	"strings"
	"testing"
)

// Representative SHOW CREATE output from ClickHouse 26.3.72.6. In particular,
// the path is already resolved to the source table, not a {table} placeholder.
const exampleEventsDDL = "CREATE TABLE bind.events\n" + `(
    ` + "`project_id`" + ` UInt32,
    ` + "`account`" + ` String CODEC(ZSTD(1)),
    ` + "`s01`" + ` String CODEC(ZSTD(1)),
    ` + "`extra`" + ` Map(LowCardinality(String), String) CODEC(ZSTD(1)),
    ` + "`rec_seq`" + ` UInt64 CODEC(Delta(8), ZSTD(1)),
    ` + "`retention_days`" + ` UInt16 CODEC(ZSTD(1))
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/bind/events', '{replica}')
PARTITION BY toMonday(ts)
ORDER BY (project_id, event_id, ts)
TTL toDateTime(ts) + toIntervalDay(60) TO VOLUME 'cold', toDateTime(ts) + toIntervalDay(retention_days)
SETTINGS storage_policy = 'hot_cold', index_granularity = 8192, ttl_only_drop_parts = 0, enable_block_number_column = 1, enable_block_offset_column = 1, min_bytes_for_wide_part = 0
`

func TestComparisonDDLRetainsCanonicalStorageAndFreshReplicaDefaults(t *testing.T) {
	def, err := parseEventsDefinition(exampleEventsDDL, "bind.events")
	if err != nil {
		t.Fatal(err)
	}
	wantSlot := strings.Replace(exampleEventsDDL, "CREATE TABLE bind.events", "CREATE TABLE "+slotTable, 1)
	wantSlot = strings.Replace(wantSlot, "ReplicatedMergeTree('/clickhouse/tables/{shard}/bind/events', '{replica}')", "ReplicatedMergeTree", 1)
	if got := def.createSQL(slotTable); got != strings.TrimSpace(wantSlot) {
		t.Fatalf("slot definition changed canonical DDL:\n%s", got)
	}
	mapDef, err := def.mapDefinition()
	if err != nil {
		t.Fatal(err)
	}
	wantMap := strings.Replace(wantSlot, "CREATE TABLE "+slotTable, "CREATE TABLE "+mapTable, 1)
	wantMap = strings.Replace(wantMap, "    `s01` String CODEC(ZSTD(1)),\n    `extra` Map(LowCardinality(String), String) CODEC(ZSTD(1)),", "    `fields` Map(LowCardinality(String), String) CODEC(ZSTD(1)),", 1)
	if got := mapDef.createSQL(mapTable); got != strings.TrimSpace(wantMap) {
		t.Fatalf("map changed more than field layout:\n%s", got)
	}

	for _, broken := range []string{
		strings.Replace(exampleEventsDDL, "CREATE TABLE bind.events", "CREATE TABLE bind.other", 1),
		strings.Replace(exampleEventsDDL, "ReplicatedMergeTree(", "ReplacingMergeTree(", 1),
		strings.Replace(exampleEventsDDL, "PARTITION BY", "SAMPLE BY", 1),
	} {
		if _, err := parseEventsDefinition(broken, "bind.events"); err == nil {
			t.Fatalf("accepted unexpected table definition: %s", broken)
		}
	}
}

func TestComparisonCleansPartialCreate(t *testing.T) {
	var cleaned []string
	ch := &chClient{baseURL: "http://unused.invalid", http: &http.Client{
		Transport: fakeTransport(func(r *http.Request) (*http.Response, error) {
			query := r.URL.Query().Get("query")
			h := make(http.Header)
			h.Set("X-ClickHouse-Query-Id", r.URL.Query().Get("query_id"))
			result := ""
			status := 200
			switch {
			case query == "SHOW CREATE TABLE bind.events FORMAT TSVRaw":
				result = exampleEventsDDL
			case query == "SHOW CREATE TABLE "+slotTable+" FORMAT TSVRaw":
				result = strings.Replace(exampleEventsDDL, "bind.events", slotTable, 1)
				result = strings.Replace(result, "/bind/events", "/bind/_spike_events_slots", 1)
			case strings.HasPrefix(query, "CREATE TABLE "+slotTable+"\n"):
			case strings.HasPrefix(query, "CREATE TABLE "+mapTable+"\n"):
				status, result = 500, "map create failed"
			case strings.HasPrefix(query, "DROP TABLE IF EXISTS "):
				cleaned = append(cleaned, query)
			default:
				t.Fatalf("unexpected query %s", query)
			}
			return &http.Response{StatusCode: status, Header: h, Body: io.NopCloser(strings.NewReader(result))}, nil
		}),
	}}
	report, err := runComparison(ch, ch, 10, false)
	if err == nil || !strings.Contains(err.Error(), "map create failed") || report != nil {
		t.Fatalf("expected partial-create failure: report=%v err=%v", report, err)
	}
	if want := []string{"DROP TABLE IF EXISTS " + mapTable + " SYNC", "DROP TABLE IF EXISTS " + slotTable + " SYNC"}; !reflect.DeepEqual(cleaned, want) {
		t.Fatalf("cleanup = %v, want %v", cleaned, want)
	}
}
