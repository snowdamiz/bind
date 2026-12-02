package main

import (
	"context"
	"fmt"
	"math"
	"net/url"
	"strconv"
	"sync"
	"time"
)

const (
	// Historical mixed-run estimate. Dry mode never constructs a synthetic batch.
	planRawBytesPerRow = 291.45
	minRawGB           = 0.0003
	maxBatchRows       = 100_000
	minBatchRows       = 1_005 // The historical generator plants five needles at offsets 1000..1004.
	maxWorkers         = 8
	maxMapGB           = 1.0
	maxPlannedRows     = 400_000_000
	pinnedVersion      = "26.3.72.6"
)

type loadPlan struct {
	AnchorUTC            string  `json:"anchor_utc"`
	TargetRawGB          float64 `json:"target_estimated_raw_gb"`
	EstimatedBytesPerRow float64 `json:"estimated_raw_bytes_per_row"`
	Batches              int     `json:"batches"`
	BatchRows            int     `json:"batch_rows"`
	Rows                 int64   `json:"rows_per_base_table"`
	Workers              int     `json:"workers"`
	MapRowsCap           int64   `json:"map_rows_cap"`
	MinimumFreeDiskGiB   float64 `json:"minimum_free_disk_gib"`
	ProjectedPeakDiskGiB float64 `json:"projected_peak_disk_gib"`
	DiskGuardOverride    bool    `json:"disk_guard_override"`
}

func finite(v float64) bool { return !math.IsNaN(v) && !math.IsInf(v, 0) }

func planLoad(rawGB, mapGB, minFree float64, batchRows, workers int, anchor string, override bool) (loadPlan, error) {
	if !finite(rawGB) || rawGB < minRawGB || rawGB > fullTargetGB {
		return loadPlan{}, fmt.Errorf("--raw-gb must be finite and in [0.0003, 100]")
	}
	if !finite(mapGB) || mapGB < 0 || mapGB > maxMapGB {
		return loadPlan{}, fmt.Errorf("--map-max-gb must be finite and in [0, 1]")
	}
	if !finite(minFree) || minFree < 0 {
		return loadPlan{}, fmt.Errorf("--min-free-gb must be finite and nonnegative")
	}
	if batchRows < minBatchRows || batchRows > maxBatchRows || workers < 1 || workers > maxWorkers {
		return loadPlan{}, fmt.Errorf("--batch-rows must be 1005..100000 and --workers 1..8")
	}
	if _, err := time.Parse(time.DateOnly, anchor); err != nil {
		return loadPlan{}, fmt.Errorf("--anchor-utc must be YYYY-MM-DD")
	}
	rowsTarget := int(math.Ceil(rawGB * bytesPerGB / planRawBytesPerRow))
	// For tiny runs a default 100k block would overrun the intended scale by
	// orders of magnitude. Retain whole batches but reduce a single small batch.
	batchRows = min(batchRows, rowsTarget)
	batches := int(math.Ceil(float64(rowsTarget) / float64(batchRows)))
	rows := int64(batches) * int64(batchRows)
	if rows <= 0 || rows > maxPlannedRows {
		return loadPlan{}, fmt.Errorf("planned rows outside 1..%d", maxPlannedRows)
	}
	mapRows := int64(math.Min(float64(rows), mapGB*bytesPerGB/planRawBytesPerRow))
	if mapGB > 0 && mapRows < 1 {
		return loadPlan{}, fmt.Errorf("--map-max-gb is too small for even one row; use 0 to skip")
	}
	return loadPlan{
		AnchorUTC: anchor, TargetRawGB: rawGB, EstimatedBytesPerRow: planRawBytesPerRow,
		Batches: batches, BatchRows: batchRows, Rows: rows, Workers: workers, MapRowsCap: mapRows,
		MinimumFreeDiskGiB: minFree, ProjectedPeakDiskGiB: rawGB*.40 + 2, DiskGuardOverride: override,
	}, nil
}

func disposableURL(value string) bool {
	u, err := url.Parse(value)
	if err != nil {
		return false
	}
	port, portErr := strconv.Atoi(u.Port())
	return portErr == nil && port >= 1 && port <= 65535 && u.Scheme == "http" && u.Hostname() == "127.0.0.1" && u.Port() != "" &&
		u.User == nil && u.RawQuery == "" && u.Fragment == "" && (u.Path == "" || u.Path == "/")
}

// A worker failure cancels both the producer and in-flight requests. Always join
// all workers before returning, even when no worker is left to drain the queue.
func runBatches(parent context.Context, count, workers int, work func(context.Context, int) error) error {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	jobs := make(chan int, workers*2)
	var wg sync.WaitGroup
	var once sync.Once
	var firstErr error
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for b := range jobs {
				if ctx.Err() != nil {
					return
				}
				if err := work(ctx, b); err != nil {
					once.Do(func() { firstErr = err; cancel() })
					return
				}
			}
		}()
	}
produce:
	for b := 0; b < count; b++ {
		select {
		case <-ctx.Done():
			break produce
		case jobs <- b:
		}
	}
	close(jobs)
	wg.Wait()
	if firstErr != nil {
		return firstErr
	}
	return parent.Err()
}
