package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	slotTable = "bind._spike_events_slots"
	mapTable  = "bind._spike_events_map"
	// Both queries read the physical comparison tables, not the full corpus.
	slotQuery = "SELECT s05 AS plan, count() AS n, round(sum(f01), 2) AS rev, quantileExact(0.95)(i01) AS p95_ms FROM " + slotTable + " WHERE project_id = 1001 AND event_id = 5001 GROUP BY plan ORDER BY plan"
	mapQuery  = "SELECT fields['plan'] AS plan, count() AS n, round(sum(toFloat64OrNull(fields['amount_usd'])), 2) AS rev, quantileExact(0.95)(toInt64OrNull(fields['latency_ms'])) AS p95_ms FROM " + mapTable + " WHERE project_id = 1001 AND event_id = 5001 GROUP BY plan ORDER BY plan"
	cacheOff  = " SETTINGS use_query_cache=0, use_query_condition_cache=0, use_uncompressed_cache=0"
)

func slotSampleSQL(limit int64) string {
	// rec_seq is unique in the generator; parallel insertion/merges cannot change the sample.
	return fmt.Sprintf("INSERT INTO %s SELECT * FROM bind.events WHERE project_id = 1001 ORDER BY rec_seq LIMIT %d", slotTable, limit)
}

type querySample struct {
	QueryID   string          `json:"query_id"`
	WallMS    float64         `json:"wall_ms"`
	BytesRead int64           `json:"bytes_read"`
	RowsRead  int64           `json:"rows_read"`
	Data      json.RawMessage `json:"data"`
}

func measureQuery(ch *chClient, sql string) (querySample, error) {
	start := time.Now()
	res, err := ch.queryJSON(sql)
	if err != nil {
		return querySample{}, err
	}
	elapsed := float64(time.Since(start).Nanoseconds()) / 1e6
	stats, ok := res["statistics"].(map[string]any)
	if !ok || stats["bytes_read"] == nil || stats["rows_read"] == nil {
		return querySample{}, fmt.Errorf("missing read statistics for %v", res["query_id"])
	}
	readBytes, err1 := strconv.ParseInt(fmt.Sprint(stats["bytes_read"]), 10, 64)
	readRows, err2 := strconv.ParseInt(fmt.Sprint(stats["rows_read"]), 10, 64)
	if err1 != nil || err2 != nil || readBytes < 0 || readRows < 0 {
		return querySample{}, fmt.Errorf("invalid read statistics for %v", res["query_id"])
	}
	rows, ok := res["data"].([]any)
	if !ok || len(rows) == 0 {
		return querySample{}, fmt.Errorf("missing query result for %v", res["query_id"])
	}
	data, err := json.Marshal(rows)
	if err != nil {
		return querySample{}, err
	}
	return querySample{
		QueryID: res["query_id"].(string), WallMS: elapsed,
		BytesRead: readBytes, RowsRead: readRows, Data: data,
	}, nil
}

func medianSample(samples []querySample) querySample {
	ordered := append([]querySample(nil), samples...)
	sort.SliceStable(ordered, func(i, j int) bool { return ordered[i].WallMS < ordered[j].WallMS })
	return ordered[len(ordered)/2]
}

func compareSamples(slot, mapping []querySample) error {
	if len(slot) == 0 || len(mapping) == 0 || len(slot[0].Data) == 0 || string(slot[0].Data) == "[]" {
		return fmt.Errorf("empty slot/map result")
	}
	for _, samples := range [][]querySample{slot, mapping} {
		for _, sample := range samples {
			if !bytes.Equal(slot[0].Data, sample.Data) {
				return fmt.Errorf("slot/map query results diverged at %s: slot=%s compared=%s", sample.QueryID, slot[0].Data, sample.Data)
			}
		}
	}
	return nil
}

func compareQuery(ch *chClient) (slot, mapping []querySample, err error) {
	// One warmup for each, then alternate the order of three timed pairs.
	for i := 0; i < 4; i++ {
		var s, m querySample
		if i%2 == 0 {
			s, err = measureQuery(ch, slotQuery+cacheOff)
			if err == nil {
				m, err = measureQuery(ch, mapQuery+cacheOff)
			}
		} else {
			m, err = measureQuery(ch, mapQuery+cacheOff)
			if err == nil {
				s, err = measureQuery(ch, slotQuery+cacheOff)
			}
		}
		if err != nil {
			return nil, nil, err
		}
		slot, mapping = append(slot, s), append(mapping, m)
	}
	return slot, mapping, compareSamples(slot, mapping)
}

func fail(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}

func queryCount(ch *chClient, sql string) (int64, error) {
	res, err := ch.queryJSON(sql)
	if err != nil {
		return 0, err
	}
	rows, ok := res["data"].([]any)
	if !ok || len(rows) != 1 {
		return 0, fmt.Errorf("expected one count row for %v", res["query_id"])
	}
	row, ok := rows[0].(map[string]any)
	if !ok {
		return 0, fmt.Errorf("malformed count row for %v", res["query_id"])
	}
	count, err := strconv.ParseInt(fmt.Sprint(row["n"]), 10, 64)
	if err != nil || count < 0 {
		return 0, fmt.Errorf("invalid count for %v: %v", res["query_id"], row["n"])
	}
	return count, nil
}

const mapPopulateSQL = `
			INSERT INTO bind._spike_events_map
			SELECT
				project_id, event_id, template_id, parser_version, ts, ingest_ts,
				env, service, release, severity, actor, account,
				map(
					's01', s01, 's02', s02, 's03', s03,
					'region', s04, 'plan', s05,
					'latency_ms', ifNull(toString(i01), ''),
					'i02', ifNull(toString(i02), ''),
					'status_code', ifNull(toString(i03), ''),
					'amount_usd', ifNull(toString(f01), ''),
					'tax_usd', ifNull(toString(f02), ''),
					'is_trial', if(isNull(b01), '', if(b01, 'true', 'false'))
				) AS fields,
				rec_seq, gen, edge, retention_days
			FROM bind._spike_events_slots
		`

func verifyComparisonRowset(projectRows, cap, slotRows, mapRows, missing int64) error {
	if slotRows <= 0 || slotRows != min(projectRows, cap) || slotRows != mapRows || missing != 0 {
		return fmt.Errorf("comparison rowset mismatch: project=%d cap=%d slot=%d map=%d missing=%d", projectRows, cap, slotRows, mapRows, missing)
	}
	return nil
}

// Wide is a measurement format for the explicitly bounded disposable run.
// Do not change the size limits or use this override for scaled/full cost evidence.
func validateBoundedWideParts(plan loadPlan) error {
	if !finite(plan.TargetRawGB) || plan.TargetRawGB <= 0 || plan.TargetRawGB > 0.01 || plan.Rows <= 0 || plan.Rows > 40_000 {
		return fmt.Errorf("--bounded-wide-parts requires <=0.01 GB target and <=40000 planned rows (got %g GB, %d rows)", plan.TargetRawGB, plan.Rows)
	}
	return nil
}

func configureWideParts(ch *chClient, table string) error {
	// Only called with fixed benchmark table names, after truncation/creation
	// and before inserts, on a disposable instance.
	_, err := ch.exec("ALTER TABLE "+table+" MODIFY SETTING min_bytes_for_wide_part=0, min_rows_for_wide_part=0, min_level_for_wide_part=0", nil, map[string]string{"alter_sync": "2"})
	if err != nil {
		return fmt.Errorf("configuring bounded Wide parts for %s: %w", table, err)
	}
	return nil
}

func requireWideParts(table string, parts, wideParts int64) error {
	if parts <= 0 || wideParts != parts {
		return fmt.Errorf("bounded Wide fixture: %s active_parts=%d wide_parts=%d (require all active parts Wide and nonempty)", table, parts, wideParts)
	}
	return nil
}

type storageMetrics struct {
	logsContentBytes, logsOnDisk, eventsContentBytes, eventsOnDisk    int64
	sdkRows, logsBody, textIdxBytes, tplRollupOnDisk, evtRollupOnDisk int64
}

func (m storageMetrics) validate() error {
	// Preserve every original positive-metric predicate, and identify all
	// non-positive measurements, not just the first. Include the passing values
	// too so a failed hosted run can be diagnosed without a second live query.
	var invalid, values []string
	for _, metric := range []struct {
		name  string
		value int64
	}{
		{"logs.content_compressed_bytes", m.logsContentBytes},
		{"logs.bytes_on_disk", m.logsOnDisk},
		{"events.content_compressed_bytes", m.eventsContentBytes},
		{"events.bytes_on_disk", m.eventsOnDisk},
		{"sdk_rows_loaded", m.sdkRows},
		{"logs.body.compressed_bytes", m.logsBody},
		{"logs.idx_body_text.data_compressed_bytes", m.textIdxBytes},
		{"template_counts_1m.bytes_on_disk", m.tplRollupOnDisk},
		{"event_counts_1m.bytes_on_disk", m.evtRollupOnDisk},
	} {
		value := fmt.Sprintf("%s=%d", metric.name, metric.value)
		values = append(values, value)
		if metric.value <= 0 {
			invalid = append(invalid, value)
		}
	}
	if len(invalid) != 0 {
		return fmt.Errorf("missing expected compression, index or rollup storage metrics: non-positive=[%s]; all=[%s]", strings.Join(invalid, ", "), strings.Join(values, ", "))
	}
	return nil
}

func printStorageMetricSources(parts, columns, indices map[string]any) {
	// Only system-table aggregates for the synthetic corpus, not query results
	// from application data. Preserve complete source rows and correlated IDs.
	data, err := json.Marshal(map[string]any{"parts": parts, "columns": columns, "indices": indices})
	if err != nil {
		fmt.Fprintf(os.Stderr, "storage metric source response encoding failed: %v\n", err)
		return
	}
	fmt.Fprintf(os.Stderr, "STORAGE_METRIC_SOURCES_JSON=%s\n", data)
}
