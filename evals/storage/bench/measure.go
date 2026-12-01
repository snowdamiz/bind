package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strconv"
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
