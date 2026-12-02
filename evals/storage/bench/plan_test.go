package main

import (
	"bytes"
	"context"
	"errors"
	"math"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestPlanBoundedAndDeterministic(t *testing.T) {
	p, err := planLoad(100, 1, 25, 100_000, 4, "2026-11-26", false)
	if err != nil {
		t.Fatal(err)
	}
	if p.Rows != 343_200_000 || p.Batches != 3432 || p.MapRowsCap != 3_431_120 || p.ProjectedPeakDiskGiB != 42 {
		t.Fatalf("unexpected full plan %+v", p)
	}
	again, err := planLoad(100, 1, 25, 100_000, 4, "2026-11-26", false)
	if err != nil || again != p {
		t.Fatalf("plan not deterministic: %+v %v", again, err)
	}
	small, err := planLoad(.0003, 0, 0, 100_000, 1, "2026-12-01", false)
	if err != nil || small.Rows != 1030 || small.BatchRows != 1030 || small.Batches != 1 || small.MapRowsCap != 0 {
		t.Fatalf("small plan should not allocate a full 100k-row batch: %+v %v", small, err)
	}
	for _, test := range []struct {
		raw, mapping, reserve float64
		batch, workers        int
		anchor                string
	}{
		{math.NaN(), 0, 0, 1005, 1, "2026-11-26"},
		{math.Inf(1), 0, 0, 1005, 1, "2026-11-26"},
		{101, 0, 0, 1005, 1, "2026-11-26"},
		{.0001, 0, 0, 1005, 1, "2026-11-26"},
		{1, math.Inf(1), 0, 1005, 1, "2026-11-26"},
		{1, 1.01, 0, 1005, 1, "2026-11-26"},
		{1, 0, math.NaN(), 1005, 1, "2026-11-26"},
		{1, 0, -1, 1005, 1, "2026-11-26"},
		{1, 0, 0, 1004, 1, "2026-11-26"},
		{1, 0, 0, 100001, 1, "2026-11-26"},
		{1, 0, 0, 1005, 0, "2026-11-26"},
		{1, 0, 0, 1005, 9, "2026-11-26"},
		{1, 0, 0, 1005, 1, "2026-13-26"},
	} {
		if _, err := planLoad(test.raw, test.mapping, test.reserve, test.batch, test.workers, test.anchor, true); err == nil {
			t.Fatalf("invalid bounds accepted (even with disk override): %+v", test)
		}
	}
}

func TestDisposableEndpoint(t *testing.T) {
	if !disposableURL("http://127.0.0.1:8123") {
		t.Fatal("loopback endpoint rejected")
	}
	for _, u := range []string{"http://example.org:8123", "https://127.0.0.1:8123", "http://127.0.0.1", "http://127.0.0.1:0", "http://127.0.0.1:99999", "http://127.0.0.1:8123/?query=x", "http://user@127.0.0.1:8123"} {
		if disposableURL(u) {
			t.Fatalf("accepted %s", u)
		}
	}
}

func TestBatchGenerationAnchorAndNeedles(t *testing.T) {
	day, _ := time.Parse(time.DateOnly, "2026-12-01")
	base := day.AddDate(0, 0, -(spanDays - 1)).Unix()
	logs, events, stats := generateBatch(base, 0, minBatchRows, true)
	l2, e2, st2 := generateBatch(base, 0, minBatchRows, true)
	if !bytes.Equal(logs.Bytes(), l2.Bytes()) || !bytes.Equal(events.Bytes(), e2.Bytes()) || stats != st2 {
		t.Fatal("same anchor and batch seed not deterministic")
	}
	if stats.rows != minBatchRows || stats.eventRows != stats.rows || stats.rawBytes <= stats.bodyArgsBytes {
		t.Fatalf("unexpected accounting: %+v", stats)
	}
	if bytes.Count(logs.Bytes(), []byte("StripeWebhookTimeout invoice_id=INV_SPIKE_994210")) != 5 {
		t.Fatal("missing deterministic needles")
	}
	var bodyArgs int64
	for _, line := range strings.Split(strings.TrimSuffix(logs.String(), "\n"), "\n") {
		row := strings.Split(line, "\t")
		if len(row) != 19 {
			t.Fatalf("column count %d", len(row))
		}
		bodyArgs += int64(len(row[10]) + len(row[11]))
		// Paid/Free log rows must be safely inside their respective TTL windows on the fixture day.
		ts, err := time.Parse("2006-01-02 15:04:05.000", row[4])
		if err != nil {
			t.Fatal(err)
		}
		maxAge := 29 * 24 * time.Hour
		if row[18] == "7" {
			maxAge = 6 * 24 * time.Hour
		}
		if day.Sub(ts) >= maxAge || ts.After(day.Add(24*time.Hour)) {
			t.Fatalf("timestamp outside planned age bounds: %s", row[4])
		}
	}
	if bodyArgs != stats.bodyArgsBytes {
		t.Fatalf("body+args accounting: %d vs %d", bodyArgs, stats.bodyArgsBytes)
	}
}

func TestProducerStopsWhenAllWorkersFail(t *testing.T) {
	sentinel := errors.New("insert failed")
	done := make(chan error, 1)
	var started atomic.Int64
	go func() {
		done <- runBatches(context.Background(), 100_000, 1, func(context.Context, int) error {
			started.Add(1)
			return sentinel
		})
	}()
	select {
	case err := <-done:
		if !errors.Is(err, sentinel) || started.Load() != 1 {
			t.Fatalf("error=%v started=%d", err, started.Load())
		}
	case <-time.After(time.Second):
		t.Fatal("producer blocked after sole worker failed")
	}
}

func TestWorkerFailureCancelsOtherInFlightWorker(t *testing.T) {
	sentinel := errors.New("events insert failed")
	otherStarted, otherCanceled := make(chan struct{}), make(chan struct{})
	done := make(chan error, 1)
	go func() {
		done <- runBatches(context.Background(), 100_000, 2, func(ctx context.Context, b int) error {
			if b == 0 {
				<-otherStarted
				return sentinel
			}
			close(otherStarted)
			<-ctx.Done()
			close(otherCanceled)
			return ctx.Err()
		})
	}()
	select {
	case err := <-done:
		if !errors.Is(err, sentinel) {
			t.Fatalf("first error lost: %v", err)
		}
		select {
		case <-otherCanceled:
		default:
			t.Fatal("other worker not joined")
		}
	case <-time.After(time.Second):
		t.Fatal("workers not canceled")
	}
}

func TestSuccessfulBatchesRunExactlyOnce(t *testing.T) {
	var calls [20]atomic.Int64
	err := runBatches(context.Background(), len(calls), 4, func(_ context.Context, i int) error {
		calls[i].Add(1)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	for i := range calls {
		if calls[i].Load() != 1 {
			t.Fatalf("batch %d called %d times", i, calls[i].Load())
		}
	}
}
