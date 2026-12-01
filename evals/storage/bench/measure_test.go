package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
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
