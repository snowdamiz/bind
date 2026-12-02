package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"strings"
	"testing"
)

type fakeTransport func(*http.Request) (*http.Response, error)

func (f fakeTransport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestCorrelatedQueryReporting(t *testing.T) {
	for _, test := range []struct {
		name      string
		correlate bool
		code      string
		suffix    string
		ok        bool
	}{
		{"success", true, "", "", true},
		{"wrong_query_id", false, "", "", false},
		{"exception_even_with_200", true, "42", "", false},
		{"trailing_error", true, "", "\nlate error", false},
	} {
		t.Run(test.name, func(t *testing.T) {
			ch := &chClient{baseURL: "http://unused.invalid", http: &http.Client{
				Transport: fakeTransport(func(r *http.Request) (*http.Response, error) {
					q := r.URL.Query()
					id := q.Get("query_id")
					if id == "" || q.Get("wait_end_of_query") != "1" {
						t.Fatal("missing request correlation")
					}
					h := make(http.Header)
					if test.correlate {
						h.Set("X-ClickHouse-Query-Id", id)
					}
					h.Set("X-ClickHouse-Exception-Code", test.code)
					return &http.Response{StatusCode: 200, Header: h, Body: io.NopCloser(strings.NewReader(`{"data":[{"rec_seq":9007199254740993}],"statistics":{"bytes_read":123,"rows_read":2}}` + test.suffix))}, nil
				}),
			}}
			s, err := measureQuery(ch, "SELECT rec_seq FROM bind.events")
			if (err == nil) != test.ok {
				t.Fatalf("err=%v", err)
			}
			if test.ok && (s.QueryID == "" || s.BytesRead != 123 || s.RowsRead != 2 || string(s.Data) != `[{"rec_seq":9007199254740993}]`) {
				t.Fatalf("wrong correlated sample: %+v", s)
			}
		})
	}
}

func TestCancellationReachesHTTPRequest(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	ch := &chClient{baseURL: "http://unused.invalid", http: &http.Client{
		Transport: fakeTransport(func(r *http.Request) (*http.Response, error) {
			return nil, r.Context().Err()
		}),
	}}
	if _, err := ch.execContext(ctx, "SELECT 1", nil, nil); err == nil {
		t.Fatal("request not canceled")
	}
}

func TestCappedComparisonUsesSamePhysicalRowset(t *testing.T) {
	if got := slotSampleSQL(10); got != "INSERT INTO bind._spike_events_slots SELECT * FROM bind.events WHERE project_id = 1001 ORDER BY rec_seq LIMIT 10" {
		t.Fatal(got)
	}
	if !strings.Contains(mapPopulateSQL, "FROM "+slotTable) || strings.Contains(mapPopulateSQL, "LIMIT") || strings.Contains(mapPopulateSQL, "FROM bind.events") {
		t.Fatal("map must copy the materialized slot sample without a second limit")
	}
	if !strings.Contains(slotQuery, "FROM "+slotTable) || !strings.Contains(mapQuery, "FROM "+mapTable) {
		t.Fatal("queries must benchmark only the physical samples")
	}
	if !strings.Contains(mapQuery, "toFloat64OrNull") || !strings.Contains(mapQuery, "toInt64OrNull") {
		t.Fatal("map conversion must preserve nullable typed aggregates")
	}
	for _, tc := range []struct {
		project, cap, slot, mapping, missing int64
		ok                                   bool
	}{
		{100, 10, 10, 10, 0, true},
		{8, 10, 8, 8, 0, true},
		{100, 10, 100, 10, 0, false},
		{100, 10, 9, 9, 0, false},
		{100, 10, 10, 10, 1, false},
		{0, 10, 0, 0, 0, false},
	} {
		if (verifyComparisonRowset(tc.project, tc.cap, tc.slot, tc.mapping, tc.missing) == nil) != tc.ok {
			t.Fatalf("%+v", tc)
		}
	}
}

func TestAllMeasuredResultsMustAgreeAndMedianIsCorrelated(t *testing.T) {
	data := json.RawMessage(`[{"n":"10"}]`)
	a := querySample{QueryID: "a", WallMS: 3, BytesRead: 30, Data: data}
	b := querySample{QueryID: "b", WallMS: 2, BytesRead: 20, Data: data}
	c := querySample{QueryID: "c", WallMS: 1, BytesRead: 10, Data: data}
	if err := compareSamples([]querySample{a, b, c}, []querySample{c, b, a}); err != nil {
		t.Fatal(err)
	}
	if m := medianSample([]querySample{a, b, c}); m.QueryID != "b" || m.BytesRead != 20 {
		t.Fatalf("wrong median sample %+v", m)
	}
	changed := b
	changed.Data = json.RawMessage(`[{"n":"11"}]`)
	if compareSamples([]querySample{a, b, c}, []querySample{c, changed, a}) == nil {
		t.Fatal("transient mismatch accepted")
	}
}

func TestBoundedWidePartMode(t *testing.T) {
	for _, tc := range []struct {
		name    string
		raw     float64
		batch   int
		allowed bool
	}{
		{"hosted_fixture", .01, 10_000, true},
		{"small_fixture", .0003, 100_000, true},
		{"rounding_exceeds_row_bound", .01, 30_000, false},
		{"exceeds_raw_bound", .011, 10_000, false},
		{"scaled", 1.5, 100_000, false},
		{"full", 100, 100_000, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			plan, err := planLoad(tc.raw, .002, 25, tc.batch, 2, "2026-12-02", false)
			if err != nil {
				t.Fatal(err)
			}
			if (validateBoundedWideParts(plan) == nil) != tc.allowed {
				t.Fatalf("unexpected bounded-mode eligibility for %+v", plan)
			}
			if tc.name == "hosted_fixture" && (plan.Rows != 40_000 || plan.MapRowsCap != 6_862) {
				t.Fatalf("hosted fixture changed: %+v", plan)
			}
			if tc.name == "full" && (plan.Rows != 343_200_000 || plan.MinimumFreeDiskGiB != 25 || plan.ProjectedPeakDiskGiB != 42) {
				t.Fatalf("normal full plan changed: %+v", plan)
			}
		})
	}
}

func TestRequireWideParts(t *testing.T) {
	for _, tc := range []struct {
		parts, wide int64
		ok          bool
	}{
		{2, 2, true},
		{2, 1, false},
		{2, 0, false},
		{0, 0, false},
		{2, 3, false},
	} {
		err := requireWideParts("logs", tc.parts, tc.wide)
		if (err == nil) != tc.ok {
			t.Fatalf("parts=%d wide=%d err=%v", tc.parts, tc.wide, err)
		}
		if err != nil && !strings.Contains(err.Error(), "logs active_parts=") {
			t.Fatalf("missing table diagnostic: %v", err)
		}
	}
}

func TestStorageMetricsRejectEveryNonPositiveMeasurement(t *testing.T) {
	good := storageMetrics{
		logsContentBytes: 1, logsOnDisk: 2, eventsContentBytes: 3,
		eventsOnDisk: 4, sdkRows: 5, logsBody: 6, textIdxBytes: 7,
		tplRollupOnDisk: 8, evtRollupOnDisk: 9,
	}
	if err := good.validate(); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name  string
		field func(*storageMetrics) *int64
	}{
		{"logs.content_compressed_bytes", func(m *storageMetrics) *int64 { return &m.logsContentBytes }},
		{"logs.bytes_on_disk", func(m *storageMetrics) *int64 { return &m.logsOnDisk }},
		{"events.content_compressed_bytes", func(m *storageMetrics) *int64 { return &m.eventsContentBytes }},
		{"events.bytes_on_disk", func(m *storageMetrics) *int64 { return &m.eventsOnDisk }},
		{"sdk_rows_loaded", func(m *storageMetrics) *int64 { return &m.sdkRows }},
		{"logs.body.compressed_bytes", func(m *storageMetrics) *int64 { return &m.logsBody }},
		{"logs.idx_body_text.data_compressed_bytes", func(m *storageMetrics) *int64 { return &m.textIdxBytes }},
		{"template_counts_1m.bytes_on_disk", func(m *storageMetrics) *int64 { return &m.tplRollupOnDisk }},
		{"event_counts_1m.bytes_on_disk", func(m *storageMetrics) *int64 { return &m.evtRollupOnDisk }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := good
			for _, value := range []int64{0, -1} {
				*tc.field(&m) = value
				err := m.validate()
				if err == nil || !strings.Contains(err.Error(), "non-positive=["+tc.name+"="+strconv.FormatInt(value, 10)+"]") {
					t.Fatalf("expected diagnostic for %s=%d, got %v", tc.name, value, err)
				}
			}
		})
	}
	m := good
	m.logsBody, m.textIdxBytes, m.evtRollupOnDisk = 0, 0, 0
	if err := m.validate(); err == nil || !strings.Contains(err.Error(),
		"non-positive=[logs.body.compressed_bytes=0, logs.idx_body_text.data_compressed_bytes=0, event_counts_1m.bytes_on_disk=0]") {
		t.Fatalf("all simultaneous failures must be named: %v", err)
	}
}

func TestConfigureBoundedWidePartsUsesFixedSettings(t *testing.T) {
	ch := &chClient{baseURL: "http://unused.invalid", http: &http.Client{
		Transport: fakeTransport(func(r *http.Request) (*http.Response, error) {
			q := r.URL.Query()
			want := "ALTER TABLE bind.logs MODIFY SETTING min_bytes_for_wide_part=0, min_rows_for_wide_part=0, min_level_for_wide_part=0"
			if q.Get("query") != want || q.Get("alter_sync") != "2" || q.Get("query_id") == "" {
				t.Fatalf("unexpected bounded fixture setting request: %v", q)
			}
			h := make(http.Header)
			h.Set("X-ClickHouse-Query-Id", q.Get("query_id"))
			return &http.Response{StatusCode: 200, Header: h, Body: io.NopCloser(strings.NewReader(""))}, nil
		}),
	}}
	if err := configureWideParts(ch, "bind.logs"); err != nil {
		t.Fatal(err)
	}
}
