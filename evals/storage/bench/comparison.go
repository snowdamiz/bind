package main

import (
	"errors"
	"fmt"
	"math"
	"strings"
)

type eventsDefinition struct {
	columns string
	storage string
}

// SHOW CREATE on the pinned server renders the replica arguments with the
// source table name already expanded. Reusing those arguments would attach
// to the same Keeper table. An AS ... ENGINE override also loses TTL/settings.
// Retain the column and storage clauses verbatim, but let the configured
// ReplicatedMergeTree defaults resolve a new path for each scratch name.
func parseEventsDefinition(ddl, table string) (eventsDefinition, error) {
	before, ok := strings.CutPrefix(strings.TrimSpace(ddl), "CREATE TABLE "+table+"\n")
	if !ok {
		return eventsDefinition{}, fmt.Errorf("unexpected SHOW CREATE header for %s", table)
	}
	columns, engine, ok := strings.Cut(before, "\nENGINE = ReplicatedMergeTree(")
	if !ok {
		return eventsDefinition{}, fmt.Errorf("expected ReplicatedMergeTree definition for %s", table)
	}
	args, storage, ok := strings.Cut(engine, "\n")
	if !ok || !strings.HasSuffix(args, ")") || !strings.HasPrefix(storage, "PARTITION BY ") {
		return eventsDefinition{}, fmt.Errorf("unexpected replicated engine/storage clauses for %s", table)
	}
	return eventsDefinition{columns, storage}, nil
}

func (d eventsDefinition) createSQL(table string) string {
	return "CREATE TABLE " + table + "\n" + d.columns + "\nENGINE = ReplicatedMergeTree\n" + d.storage
}

func (d eventsDefinition) mapDefinition() (eventsDefinition, error) {
	// Replace only the typed slot and extra-field block; use the canonical
	// common column types/codecs and the same physical storage clauses.
	common, slots, ok := strings.Cut(d.columns, "\n    `s01` ")
	if !ok {
		return eventsDefinition{}, fmt.Errorf("canonical events is missing the first slot")
	}
	_, tail, ok := strings.Cut(slots, "\n    `rec_seq` ")
	if !ok {
		return eventsDefinition{}, fmt.Errorf("canonical events is missing the common metadata after slots")
	}
	d.columns = common + "\n    `fields` Map(LowCardinality(String), String) CODEC(ZSTD(1)),\n    `rec_seq` " + tail
	return d, nil
}

func readEventsDefinition(ch *chClient, table string) (eventsDefinition, error) {
	ddl, err := ch.exec("SHOW CREATE TABLE "+table+" FORMAT TSVRaw", nil, nil)
	if err != nil {
		return eventsDefinition{}, err
	}
	return parseEventsDefinition(string(ddl), table)
}

func runComparison(ch, chAdmin *chClient, mapRowsLimit int64, boundedWideParts bool) (report map[string]any, err error) {
	fmt.Printf("Building physical slot/map comparison tables (up to %d rows for project 1001)...\n", mapRowsLimit)
	// The runner owns a disposable instance; startup has removed any prior
	// scratch tables. Clean up both names even on a partial create/insert.
	defer func() {
		for _, table := range []string{mapTable, slotTable} {
			if _, cleanupErr := ch.exec("DROP TABLE IF EXISTS "+table+" SYNC", nil, nil); cleanupErr != nil {
				err = errors.Join(err, fmt.Errorf("cleaning comparison table %s: %w", table, cleanupErr))
			}
		}
	}()
	definitions, err := readEventsDefinition(ch, "bind.events")
	if err != nil {
		return nil, err
	}
	mapDefinition, err := definitions.mapDefinition()
	if err != nil {
		return nil, err
	}
	for _, scratch := range []struct {
		table      string
		definition eventsDefinition
	}{
		{slotTable, definitions}, {mapTable, mapDefinition},
	} {
		if _, err := ch.exec(scratch.definition.createSQL(scratch.table), nil, nil); err != nil {
			return nil, fmt.Errorf("creating comparison table %s: %w", scratch.table, err)
		}
		actual, err := readEventsDefinition(ch, scratch.table)
		if err != nil {
			return nil, err
		}
		if actual != scratch.definition {
			return nil, fmt.Errorf("comparison table %s does not retain the expected columns and canonical storage clauses", scratch.table)
		}
	}
	keeperPaths, err := queryCount(ch, "SELECT uniqExact(zookeeper_path) AS n FROM system.replicas WHERE database='bind' AND table IN ('events','_spike_events_slots','_spike_events_map')")
	if err != nil {
		return nil, err
	}
	if keeperPaths != 3 {
		return nil, fmt.Errorf("expected three distinct Keeper table paths, got %d", keeperPaths)
	}
	if _, err := chAdmin.exec(slotSampleSQL(mapRowsLimit), nil, nil); err != nil {
		return nil, fmt.Errorf("populating deterministic slot sample: %w", err)
	}
	if _, err := chAdmin.exec(mapPopulateSQL, nil, nil); err != nil {
		return nil, fmt.Errorf("populating map sample: %w", err)
	}
	for _, table := range []string{slotTable, mapTable} {
		if _, err := ch.exec("OPTIMIZE TABLE "+table+" FINAL", nil, nil); err != nil {
			return nil, fmt.Errorf("optimizing %s: %w", table, err)
		}
	}
	// Verify the cap and the actual row identities, rather than inferring equivalence from sizes.
	p1001Rows, err := queryCount(chAdmin, "SELECT count() AS n FROM bind.events WHERE project_id = 1001")
	if err != nil {
		return nil, err
	}
	slotRows, err := queryCount(chAdmin, "SELECT count() AS n FROM "+slotTable)
	if err != nil {
		return nil, err
	}
	mapRows, err := queryCount(chAdmin, "SELECT count() AS n FROM "+mapTable)
	if err != nil {
		return nil, err
	}
	missing, err := queryCount(chAdmin, "SELECT count() AS n FROM (SELECT rec_seq FROM "+slotTable+" EXCEPT ALL SELECT rec_seq FROM "+mapTable+")")
	if err != nil {
		return nil, err
	}
	if err := verifyComparisonRowset(p1001Rows, mapRowsLimit, slotRows, mapRows, missing); err != nil {
		return nil, err
	}
	comparisonNonWideParts := map[string]int64{}
	if boundedWideParts {
		for _, table := range []string{slotTable, mapTable} {
			nonWide, err := queryCount(ch, "SELECT count() AS n FROM system.parts WHERE database='bind' AND table='"+strings.TrimPrefix(table, "bind.")+"' AND active=1 AND part_type != 'Wide'")
			if err != nil {
				return nil, err
			}
			if nonWide != 0 {
				return nil, fmt.Errorf("bounded Wide fixture: %s has %d active non-Wide parts", table, nonWide)
			}
			comparisonNonWideParts[table] = nonWide
		}
	}
	slotOnDisk, err := queryCount(ch, "SELECT sum(bytes_on_disk) AS n FROM system.parts WHERE database='bind' AND table='_spike_events_slots' AND active=1")
	if err != nil {
		return nil, err
	}
	mapOnDisk, err := queryCount(ch, "SELECT sum(bytes_on_disk) AS n FROM system.parts WHERE database='bind' AND table='_spike_events_map' AND active=1")
	if err != nil {
		return nil, err
	}
	slotSamples, mapSamples, err := compareQuery(chAdmin)
	if err != nil {
		return nil, err
	}
	s, m := medianSample(slotSamples[1:]), medianSample(mapSamples[1:])
	if slotOnDisk <= 0 || mapOnDisk <= 0 || s.WallMS <= 0 || m.WallMS <= 0 || s.BytesRead <= 0 || m.BytesRead <= 0 {
		return nil, fmt.Errorf("missing comparison storage or read metrics")
	}
	report = map[string]any{
		"project_1001_events_rows":  p1001Rows,
		"row_cap":                   mapRowsLimit,
		"slot_table_rows":           slotRows,
		"map_table_rows":            mapRows,
		"exact_same_rowset":         true,
		"exact_result_match":        true,
		"distinct_keeper_paths":     keeperPaths,
		"canonical_storage_clauses": definitions.storage,
		"slot_bytes_on_disk":        slotOnDisk,
		"slot_bytes_per_row":        math.Round((float64(slotOnDisk)/float64(slotRows))*100) / 100,
		"map_bytes_on_disk":         mapOnDisk,
		"map_bytes_per_row":         math.Round((float64(mapOnDisk)/float64(mapRows))*100) / 100,
		"slot_median_ms":            s.WallMS,
		"map_median_ms":             m.WallMS,
		"slot_bytes_read":           s.BytesRead,
		"map_bytes_read":            m.BytesRead,
		"speedup_x":                 math.Round((m.WallMS/s.WallMS)*100) / 100,
		"read_bytes_reduction_x":    math.Round((float64(m.BytesRead)/float64(s.BytesRead))*100) / 100,
		"slot_samples":              slotSamples,
		"map_samples":               mapSamples,
		"sample_note":               "First sample is warmup; observed bytes read are from the median-latency sample, not the last query",
	}
	if boundedWideParts {
		report["active_non_wide_parts"] = comparisonNonWideParts
	}
	return report, nil
}
