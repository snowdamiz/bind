package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"os"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	uint32Max     = uint64(^uint32(0))
	bytesPerGB    = 1_000_000_000
	fullTargetGB  = 100.0
	baseEpochSec  = int64(1793145600) // 2026-10-28 00:00:00 UTC (30 days ending 2026-11-26)
	spanDays      = 30
	spanSeconds   = spanDays * 86400
	projectCount  = 20
	baseProjectID = uint32(1001)
)

var (
	services   = []string{"api", "checkout", "billing", "auth", "worker", "notifications", "ios-app", "search"}
	envs       = []string{"prod", "prod", "prod", "prod", "prod", "prod", "prod", "prod", "prod", "staging"}
	releases   = []string{"2026.11.01", "2026.11.03", "2026.11.05", "2026.11.08", "2026.11.10", "2026.11.12", "2026.11.15", "2026.11.18", "2026.11.20", "2026.11.22", "2026.11.24", "2026.11.26"}
	regions    = []string{"us-east-1", "us-west-2", "eu-central-1", "ap-southeast-1"}
	currencies = []string{"USD", "USD", "USD", "EUR", "GBP", "CAD"}
	methods    = []string{"stripe_card", "apple_pay", "paypal", "ach_debit", "invoice"}
	plans      = []string{"free", "starter", "pro", "team", "enterprise"}
	httpPaths  = []string{
		"/api/v1/orders", "/api/v1/payments/charge", "/api/v1/auth/session",
		"/api/v1/users/profile", "/api/v1/search/query", "/api/v1/webhooks/stripe",
		"/api/v1/dashboards/query", "/api/v1/events/ingest", "/api/v1/projects/settings",
		"/api/v1/exports/parquet",
	}
	httpMethods = []string{"GET", "GET", "GET", "POST", "POST", "PUT", "DELETE"}
	errorCodes  = []string{"E_CARD_DECLINED", "E_TIMEOUT_UPSTREAM", "E_RATE_LIMITED", "E_INVALID_TOKEN", "E_INVENTORY_LOCK"}
)

type xorshift64 struct {
	state uint64
}

func (x *xorshift64) next() uint64 {
	s := x.state
	s ^= s << 13
	s ^= s >> 7
	s ^= s << 17
	x.state = s
	return s
}

func assertValidProjectID(id uint64) uint32 {
	if id < 1 || id > uint32Max {
		panic(fmt.Sprintf("project_id %d outside positive UInt32 range [1, %d]", id, uint32Max))
	}
	return uint32(id)
}

type chClient struct {
	baseURL  string
	user     string
	password string
	http     *http.Client
}

func newCHClient(baseURL string) *chClient {
	user := os.Getenv("CLICKHOUSE_USER")
	if user == "" {
		user = "default"
	}
	return &chClient{
		baseURL:  strings.TrimRight(baseURL, "/"),
		user:     user,
		password: os.Getenv("CLICKHOUSE_PASSWORD"),
		http: &http.Client{
			Timeout: 30 * time.Minute,
			Transport: &http.Transport{
				MaxIdleConns:        32,
				MaxIdleConnsPerHost: 32,
				IdleConnTimeout:     90 * time.Second,
			},
		},
	}
}

func (c *chClient) withUser(user, password string) *chClient {
	return &chClient{
		baseURL:  c.baseURL,
		user:     user,
		password: password,
		http:     c.http,
	}
}

func (c *chClient) exec(query string, body io.Reader, params map[string]string) ([]byte, error) {
	u, err := url.Parse(c.baseURL + "/")
	if err != nil {
		return nil, err
	}
	q := u.Query()
	if query != "" {
		q.Set("query", query)
	}
	for k, v := range params {
		q.Set(k, v)
	}
	u.RawQuery = q.Encode()

	req, err := http.NewRequest(http.MethodPost, u.String(), body)
	if err != nil {
		return nil, err
	}
	req.Header.Set("X-ClickHouse-User", c.user)
	if c.password != "" {
		req.Header.Set("X-ClickHouse-Key", c.password)
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != 200 {
		return nil, fmt.Errorf("ClickHouse HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(data)))
	}
	return data, nil
}

func (c *chClient) queryJSON(sql string) (map[string]any, error) {
	b, err := c.exec("", strings.NewReader(strings.TrimRight(sql, ";")+" FORMAT JSON"), nil)
	if err != nil {
		return nil, err
	}
	var out map[string]any
	if err := json.Unmarshal(b, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func formatTS(sec int64, ms int64) string {
	t := time.Unix(sec, ms*1_000_000).UTC()
	return t.Format("2006-01-02 15:04:05.000")
}

func checkDiskSpace(rawGB, minFreeGB float64, allowLowDisk bool) (availGB, projectedPeakGB float64, err error) {
	wd, err := os.Getwd()
	if err != nil {
		return 0, 0, err
	}
	var st syscall.Statfs_t
	if err := syscall.Statfs(wd, &st); err != nil {
		return 0, 0, err
	}
	availBytes := float64(st.Bavail) * float64(st.Bsize)
	availGB = availBytes / 1_073_741_824.0
	// Conservative peak disk estimate: ~10% logs + ~4% text index + ~6% events + ~2x merge headroom + 2 GB overhead
	projectedPeakGB = rawGB*0.40 + 2.0
	if !allowLowDisk && (availGB-projectedPeakGB) < minFreeGB {
		return availGB, projectedPeakGB, fmt.Errorf(
			"insufficient host disk headroom for %.2f GB raw run: avail=%.2f GiB, projected_peak=%.2f GiB, min_free=%.2f GiB (pass --allow-low-disk to override or lower --raw-gb)",
			rawGB, availGB, projectedPeakGB, minFreeGB,
		)
	}
	return availGB, projectedPeakGB, nil
}

type batchStats struct {
	rows      int64
	sdkRows   int64
	rawBytes  int64
	eventRows int64
}

func generateBatch(batchIdx int64, rows int, needleBatch bool) (logsBuf *bytes.Buffer, eventsBuf *bytes.Buffer, st batchStats) {
	logsBuf = bytes.NewBuffer(make([]byte, 0, rows*260))
	eventsBuf = bytes.NewBuffer(make([]byte, 0, rows*180))
	rng := xorshift64{state: uint64(batchIdx+1)*0x9e3779b97f4a7c15 ^ 0xbf58476d1ce4e5b9}

	// Each batch spans a narrow ~2-minute slice of a specific day (like real streaming ingest).
	// Paid rows span days 1..29 (inside 30d retention); Free rows span days 24..29 (inside 7d retention)
	// so 100% of loaded rows remain active for deterministic compression measurement.
	paidDayIdx := int64(batchIdx)%(spanDays-1) + 1
	freeDayIdx := int64(24) + (int64(batchIdx) % 6)
	sliceOffset := (batchIdx / spanDays * 173) % (86400 - 120)

	for i := 0; i < rows; i++ {
		r1 := rng.next()
		r2 := rng.next()
		r3 := rng.next()

		// Zipf-like project distribution across 20 positive UInt32 projects
		pBucket := r1 % 100
		var pOff uint64
		switch {
		case pBucket < 35:
			pOff = 0
		case pBucket < 55:
			pOff = 1
		case pBucket < 70:
			pOff = 2
		default:
			pOff = 3 + (r1 % (projectCount - 3))
		}
		isNeedle := needleBatch && i >= 1000 && i < 1005
		if isNeedle {
			pOff = 0 // Pin deterministic needles to paid project 1001
		}
		projectID := assertValidProjectID(uint64(baseProjectID) + pOff)

		// Free plan (projects 1017..1020) vs Paid plan (1001..1016)
		logsRet := 30
		eventsRet := 396
		dayIdx := paidDayIdx
		if pOff >= 16 {
			logsRet = 7
			eventsRet = 30
			dayIdx = freeDayIdx
		}
		dayStart := baseEpochSec + dayIdx*86400

		svc := services[(r1>>8)%uint64(len(services))]
		env := envs[(r1>>16)%uint64(len(envs))]
		rel := releases[(r1>>24)%uint64(len(releases))]
		region := regions[(r1>>32)%uint64(len(regions))]

		// 20 event types (5001..5020), 200 templates (1001..1200)
		evtOff := r2 % 20
		eventID := uint64(5001 + evtOff)
		templateID := uint64(1001 + evtOff*10 + (r2>>8)%10)
		callsiteID := uint64(20001 + (templateID - 1001))

		// Severity: 92% INFO(9), 4% WARN(13), 4% ERROR(17)
		sevRoll := (r2 >> 16) % 100
		severity := 9
		if sevRoll >= 96 {
			severity = 17
		} else if sevRoll >= 92 {
			severity = 13
		}

		// Monotonic rec_seq: high 40 bits = batch ordinal, low 24 bits = row index (§6)
		recSeq := (uint64(batchIdx+1) << 24) | uint64(i)

		sec := dayStart + sliceOffset + int64((i*120)/rows)
		ms := int64(r3 % 1000)
		tsStr := formatTS(sec, ms)
		ingestStr := formatTS(sec+1, ms)

		actorID := fmt.Sprintf("usr_%06x", r3%50000)
		accountID := fmt.Sprintf("acct_%04d", (r3>>16)%2500)

		// 25% of logs carry OTel trace_id/span_id (with ~4 logs sharing a trace), 75% untraced
		traceID := ""
		spanID := ""
		if (r1>>4)%4 == 0 {
			traceGroup := recSeq >> 2
			traceID = fmt.Sprintf("%016x%016x", traceGroup*0x9e3779b97f4a7c15, traceGroup^0x517cc1b727220a95)
			spanID = fmt.Sprintf("%016x", r3^recSeq)
		}

		orderID := fmt.Sprintf("ord_%08x", recSeq&0xffffffff)
		curr := currencies[(r3>>28)%uint64(len(currencies))]
		method := methods[(r3>>32)%uint64(len(methods))]
		plan := plans[(r3>>36)%uint64(len(plans))]
		path := httpPaths[(r3>>40)%uint64(len(httpPaths))]
		httpMethod := httpMethods[(r3>>44)%uint64(len(httpMethods))]
		statusCode := int64(200)
		if severity == 17 {
			statusCode = 500 + int64(r3%4)
		} else if severity == 13 {
			statusCode = 400 + int64(r3%5)
		}
		latencyMs := int64(4 + (r2>>24)%1800)
		bytesOut := int64(512 + (r3 % 65536))
		itemsCnt := int64(1 + (r2>>36)%12)
		amountUSD := math.Round((float64(5+(r2>>40)%495)+float64(r3%100)/100.0)*100) / 100
		taxUSD := math.Round(amountUSD*0.0825*100) / 100
		isTrial := (r2>>50)%6 == 0
		errCode := "OK"
		if severity >= 13 {
			errCode = errorCodes[(r3>>48)%uint64(len(errorCodes))]
		}

		var body, argsStr string
		isSDK := (i & 1) == 0 // exact 50% SDK share matching ARGS_RECORD_SHARE = 0.5
		src := 0
		if isSDK {
			src = 1
			st.sdkRows++
		}

		// Per-event-type typed slots (only populating the fields that belong to each event kind)
		s01, s02, s03, s04, s05 := "", "", "", region, ""
		i01Str, i02Str, i03Str := strconv.FormatInt(latencyMs, 10), `\N`, `\N`
		f01Str, f02Str := `\N`, `\N`
		b01Str := `\N`

		if isNeedle {
			body = fmt.Sprintf(
				"StripeWebhookTimeout invoice_id=INV_SPIKE_994210 attempt=%d account=%s actor=%s region=%s latency_ms=%d amount_usd=%.2f",
				i-999, accountID, actorID, region, latencyMs, amountUSD,
			)
			if isSDK {
				argsStr = fmt.Sprintf(`["INV_SPIKE_994210",%d,"%s","%s","%s",%d,%.2f]`, i-999, accountID, actorID, region, latencyMs, amountUSD)
			}
			s01, s05 = "INV_SPIKE_994210", plan
			f01Str = fmt.Sprintf("%.2f", amountUSD)
		} else {
			switch evtOff % 4 {
			case 0: // Checkout / payment event (8 slots populated)
				body = fmt.Sprintf(
					"order.paid order_id=%s actor=%s account=%s plan=%s currency=%s method=%s amount_usd=%.2f tax_usd=%.2f items=%d latency_ms=%d region=%s",
					orderID, actorID, accountID, plan, curr, method, amountUSD, taxUSD, itemsCnt, latencyMs, region,
				)
				if isSDK {
					argsStr = fmt.Sprintf(`["%s","%s","%s","%s","%s","%s",%.2f,%.2f,%d,%d]`,
						orderID, actorID, accountID, plan, curr, method, amountUSD, taxUSD, itemsCnt, latencyMs)
				}
				s01, s02, s03, s05 = orderID, curr, method, plan
				i02Str = strconv.FormatInt(itemsCnt, 10)
				f01Str = fmt.Sprintf("%.2f", amountUSD)
				f02Str = fmt.Sprintf("%.2f", taxUSD)
			case 1: // HTTP request log (6 slots populated)
				body = fmt.Sprintf(
					"http.request method=%s path=%s status=%d latency_ms=%d bytes_out=%d actor=%s account=%s region=%s release=%s",
					httpMethod, path, statusCode, latencyMs, bytesOut, actorID, accountID, region, rel,
				)
				if isSDK {
					argsStr = fmt.Sprintf(`["%s","%s",%d,%d,%d,"%s","%s"]`,
						httpMethod, path, statusCode, latencyMs, bytesOut, actorID, region)
				}
				s01, s02 = httpMethod, path
				i02Str = strconv.FormatInt(bytesOut, 10)
				i03Str = strconv.FormatInt(statusCode, 10)
			case 2: // Structured JSON log body (6 slots populated)
				body = fmt.Sprintf(
					`{"event":"job.completed","job_id":"%s","service":"%s","actor":"%s","account":"%s","plan":"%s","duration_ms":%d,"items":%d,"amount_usd":%.2f,"region":"%s"}`,
					orderID, svc, actorID, accountID, plan, latencyMs, itemsCnt, amountUSD, region,
				)
				if isSDK {
					argsStr = fmt.Sprintf(`["%s","%s","%s",%d,%d,%.2f]`,
						orderID, actorID, accountID, latencyMs, itemsCnt, amountUSD)
				}
				s01, s05 = orderID, plan
				i02Str = strconv.FormatInt(itemsCnt, 10)
				f01Str = fmt.Sprintf("%.2f", amountUSD)
			default: // Auth / error / Swift client log (6 slots populated)
				body = fmt.Sprintf(
					"client.action code=%s path=%s actor=%s account=%s plan=%s trial=%t duration_ms=%d region=%s release=%s",
					errCode, path, actorID, accountID, plan, isTrial, latencyMs, region, rel,
				)
				if isSDK {
					argsStr = fmt.Sprintf(`["%s","%s","%s","%s",%t,%d]`,
						errCode, path, actorID, plan, isTrial, latencyMs)
				}
				s01, s02, s05 = errCode, path, plan
				if isTrial {
					b01Str = "1"
				} else {
					b01Str = "0"
				}
			}
		}

		// Estimate exact raw JSON wire bytes of RawRecord (matching Bind §6 RawRecord JSON line size ~250 B)
		rawLineBytes := int64(len(body) + len(svc) + len(env) + len(rel) + len(region) + 82)
		st.rawBytes += rawLineBytes
		st.rows++
		st.eventRows++

		// TabSeparated row for bind.logs (19 columns)
		fmt.Fprintf(logsBuf,
			"%d\t%s\t%s\t%s\t%s\t%s\t%d\t%d\t%d\t1\t%s\t%s\t%d\t{'region':'%s','env':'%s'}\t%d\t%s\t%s\t%d\t%d\n",
			projectID, env, svc, rel, tsStr, ingestStr, severity, templateID, eventID,
			body, argsStr, src, region, env, callsiteID, traceID, spanID, recSeq, logsRet,
		)

		// TabSeparated row for bind.events (populated slots + NULL/\N for unused typed slots)
		fmt.Fprintf(eventsBuf,
			"%d\t%d\t%d\t1\t%s\t%s\t%s\t%s\t%s\t%d\t%s\t%s\t"+
				"%s\t%s\t%s\t%s\t%s\t"+ // s01..s05
				"%s\t%s\t%s\t"+ // i01..i03
				"%s\t%s\t"+ // f01..f02
				"%s\t"+ // b01
				"{}\t%d\t0\t0\t%d\n",
			projectID, eventID, templateID, tsStr, ingestStr, env, svc, rel, severity, actorID, accountID,
			s01, s02, s03, s04, s05,
			i01Str, i02Str, i03Str,
			f01Str, f02Str,
			b01Str,
			recSeq, eventsRet,
		)
	}
	return logsBuf, eventsBuf, st
}

func asFloat(v any) float64 {
	switch t := v.(type) {
	case float64:
		return t
	case string:
		f, _ := strconv.ParseFloat(t, 64)
		return f
	default:
		return 0
	}
}

func asInt64(v any) int64 {
	switch t := v.(type) {
	case float64:
		return int64(t)
	case string:
		n, _ := strconv.ParseInt(t, 10, 64)
		return n
	default:
		return 0
	}
}

func main() {
	chURL := flag.String("url", "", "ClickHouse HTTP URL (required)")
	rawGB := flag.Float64("raw-gb", fullTargetGB, "Target raw log volume in decimal GB (100 = full T0.3.8 target)")
	batchRows := flag.Int("batch-rows", 100000, "Rows per ClickHouse insert block (load unit chunk)")
	workers := flag.Int("workers", 4, "Concurrent insert workers")
	mapMaxGB := flag.Float64("map-max-gb", 1.0, "Max raw GB mirrored into _spike_events_map for slot-vs-map query benchmark (0 to skip)")
	minFreeGB := flag.Float64("min-free-gb", 25.0, "Minimum free host disk GiB to preserve after projected peak usage")
	allowLowDisk := flag.Bool("allow-low-disk", false, "Override disk headroom guard")
	optimize := flag.Bool("optimize", true, "Run OPTIMIZE TABLE ... FINAL before measuring compression")
	outJSON := flag.String("out-json", "", "Optional path to write full JSON report")
	flag.Parse()

	if *chURL == "" {
		fmt.Fprintln(os.Stderr, "ERROR: --url is required")
		os.Exit(2)
	}
	if *rawGB <= 0 {
		fmt.Fprintln(os.Stderr, "ERROR: --raw-gb must be > 0")
		os.Exit(2)
	}

	availGB, projectedPeakGB, diskErr := checkDiskSpace(*rawGB, *minFreeGB, *allowLowDisk)
	fmt.Printf("=== Bind Storage Spike Benchmark ===\n")
	fmt.Printf("Host: %s/%s, CPUs=%d | Free host disk=%.2f GiB | Target raw=%.2f GB | Projected peak disk=%.2f GiB\n",
		runtime.GOOS, runtime.GOARCH, runtime.NumCPU(), availGB, *rawGB, projectedPeakGB)
	if diskErr != nil {
		fmt.Fprintf(os.Stderr, "DISK GUARD REFUSED RUN: %v\n", diskErr)
		os.Exit(3)
	}

	ch := newCHClient(*chURL)
	verBytes, err := ch.exec("SELECT version()", nil, nil)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR connecting to ClickHouse: %v\n", err)
		os.Exit(1)
	}
	chVersion := strings.TrimSpace(string(verBytes))

	// Provision an ephemeral admin user with bind_admin_role for row-policy-protected SELECTs
	for _, sql := range []string{
		"DROP USER IF EXISTS bind_bench_admin",
		"CREATE USER bind_bench_admin IDENTIFIED WITH no_password DEFAULT ROLE bind_admin_role",
	} {
		if _, err := ch.exec(sql, nil, nil); err != nil {
			fmt.Fprintf(os.Stderr, "ERROR provisioning bind_bench_admin (%s): %v\n", sql, err)
			os.Exit(1)
		}
	}
	defer func() { _, _ = ch.exec("DROP USER IF EXISTS bind_bench_admin", nil, nil) }()
	chAdmin := ch.withUser("bind_bench_admin", "")

	// Truncate tables for a clean, deterministic measurement
	for _, sql := range []string{
		"TRUNCATE TABLE bind.logs SYNC",
		"TRUNCATE TABLE bind.template_counts_1m SYNC",
		"TRUNCATE TABLE bind.events SYNC",
		"TRUNCATE TABLE bind.event_counts_1m SYNC",
		"DROP TABLE IF EXISTS bind._spike_events_map SYNC",
	} {
		if _, err := ch.exec(sql, nil, nil); err != nil {
			fmt.Fprintf(os.Stderr, "ERROR preparing table (%s): %v\n", sql, err)
			os.Exit(1)
		}
	}

	// Calibrate average raw line size on a 1000-row sample to compute exact batch count
	_, _, sampleSt := generateBatch(0, 1000, false)
	avgRawBytes := float64(sampleSt.rawBytes) / float64(sampleSt.rows)
	targetBytes := int64(*rawGB * float64(bytesPerGB))
	totalRowsTarget := int64(math.Ceil(float64(targetBytes) / avgRawBytes))
	numBatches := int((totalRowsTarget + int64(*batchRows) - 1) / int64(*batchRows))
	if numBatches < 1 {
		numBatches = 1
	}

	fmt.Printf("ClickHouse %s | avg_raw_bytes/row=%.1f | planned_batches=%d (%d rows/batch, workers=%d)\n",
		chVersion, avgRawBytes, numBatches, *batchRows, *workers)

	logsInsertQuery := "INSERT INTO bind.logs (project_id, env, service, release, ts, ingest_ts, severity, template_id, event_id, parser_version, body, args, src, attrs, callsite_id, trace_id, span_id, rec_seq, retention_days) FORMAT TabSeparated"
	eventsInsertQuery := "INSERT INTO bind.events (project_id, event_id, template_id, parser_version, ts, ingest_ts, env, service, release, severity, actor, account, s01, s02, s03, s04, s05, i01, i02, i03, f01, f02, b01, extra, rec_seq, gen, edge, retention_days) FORMAT TabSeparated"

	startTime := time.Now()
	jobs := make(chan int, *workers*2)
	var wg sync.WaitGroup
	var totalRows, totalSDKRows, totalRawBytes int64
	var firstErr error
	var errOnce sync.Once

	needleBatchIdx := numBatches / 2

	for w := 0; w < *workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for bIdx := range jobs {
				logsBuf, eventsBuf, st := generateBatch(int64(bIdx), *batchRows, bIdx == needleBatchIdx)
				if _, err := chAdmin.exec(logsInsertQuery, bytes.NewReader(logsBuf.Bytes()), map[string]string{
					"insert_deduplication_token": fmt.Sprintf("spike-b%d-logs", bIdx),
				}); err != nil {
					errOnce.Do(func() { firstErr = fmt.Errorf("logs batch %d: %w", bIdx, err) })
					return
				}
				if _, err := chAdmin.exec(eventsInsertQuery, bytes.NewReader(eventsBuf.Bytes()), map[string]string{
					"insert_deduplication_token": fmt.Sprintf("spike-b%d-events", bIdx),
				}); err != nil {
					errOnce.Do(func() { firstErr = fmt.Errorf("events batch %d: %w", bIdx, err) })
					return
				}
				r := atomic.AddInt64(&totalRows, st.rows)
				atomic.AddInt64(&totalSDKRows, st.sdkRows)
				rb := atomic.AddInt64(&totalRawBytes, st.rawBytes)
				if (bIdx+1)%10 == 0 || bIdx+1 == numBatches {
					elapsed := time.Since(startTime).Seconds()
					fmt.Printf("  progress: batch %d/%d | rows=%d | raw=%.3f GB | rate=%.0f rows/s (%.1f MB/s)\n",
						bIdx+1, numBatches, r, float64(rb)/float64(bytesPerGB), float64(r)/elapsed, (float64(rb)/1e6)/elapsed)
				}
			}
		}()
	}

	for b := 0; b < numBatches; b++ {
		jobs <- b
	}
	close(jobs)
	wg.Wait()
	if firstErr != nil {
		fmt.Fprintf(os.Stderr, "LOAD FAILED: %v\n", firstErr)
		os.Exit(1)
	}
	loadElapsed := time.Since(startTime)

	// Populate bind.event_counts_1m using the exact §6 worker aggregation query
	fmt.Println("Populating bind.event_counts_1m rollup from bind.events...")
	tRollup := time.Now()
	if _, err := chAdmin.exec(`
		INSERT INTO bind.event_counts_1m (project_id, event_id, env, minute, event_count, actors_hll)
		SELECT project_id, event_id, env, toStartOfMinute(ts) AS minute,
		       count() AS event_count, uniqHLL12State(actor) AS actors_hll
		FROM bind.events
		GROUP BY project_id, event_id, env, minute
	`, nil, nil); err != nil {
		fmt.Fprintf(os.Stderr, "ERROR populating event_counts_1m: %v\n", err)
		os.Exit(1)
	}
	rollupElapsed := time.Since(tRollup)

	if *optimize {
		fmt.Println("Running OPTIMIZE TABLE ... FINAL for settled part compression metrics...")
		for _, tbl := range []string{"bind.logs", "bind.events", "bind.template_counts_1m", "bind.event_counts_1m"} {
			if _, err := ch.exec("OPTIMIZE TABLE "+tbl+" FINAL", nil, nil); err != nil {
				fmt.Fprintf(os.Stderr, "ERROR optimizing %s: %v\n", tbl, err)
				os.Exit(1)
			}
		}
	}

	// Collect per-table storage metrics from system.parts
	partsRes, err := ch.queryJSON(`
		SELECT
			table,
			sum(rows) AS rows,
			count() AS parts,
			sum(data_compressed_bytes) AS data_compressed_bytes,
			sum(data_uncompressed_bytes) AS data_uncompressed_bytes,
			sum(marks_bytes) AS marks_bytes,
			sum(secondary_indices_compressed_bytes) AS secondary_indices_compressed_bytes,
			sum(secondary_indices_uncompressed_bytes) AS secondary_indices_uncompressed_bytes,
			sum(bytes_on_disk) AS bytes_on_disk
		FROM system.parts
		WHERE database = 'bind' AND active = 1
		  AND table IN ('logs', 'events', 'template_counts_1m', 'event_counts_1m')
		GROUP BY table
		ORDER BY table
	`)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR querying system.parts: %v\n", err)
		os.Exit(1)
	}

	// Collect per-column breakdown from system.parts_columns
	colsRes, err := ch.queryJSON(`
		SELECT
			table,
			column,
			any(type) AS type,
			sum(column_data_compressed_bytes) AS compressed_bytes,
			sum(column_data_uncompressed_bytes) AS uncompressed_bytes,
			sum(column_marks_bytes) AS marks_bytes
		FROM system.parts_columns
		WHERE database = 'bind' AND active = 1
		  AND table IN ('logs', 'events', 'template_counts_1m', 'event_counts_1m')
		GROUP BY table, column
		ORDER BY table, compressed_bytes DESC
	`)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR querying system.parts_columns: %v\n", err)
		os.Exit(1)
	}

	// Collect skipping index breakdown
	idxRes, err := ch.queryJSON(`
		SELECT
			table,
			name,
			type,
			data_compressed_bytes,
			data_uncompressed_bytes,
			marks_bytes
		FROM system.data_skipping_indices
		WHERE database = 'bind' AND table = 'logs'
		ORDER BY name
	`)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR querying system.data_skipping_indices: %v\n", err)
		os.Exit(1)
	}

	// Compute §16 cost-model input equivalents from real system.parts_columns
	tableStats := map[string]map[string]any{}
	for _, rowAny := range partsRes["data"].([]any) {
		row := rowAny.(map[string]any)
		tableStats[row["table"].(string)] = row
	}
	colBytes := map[string]map[string]int64{}
	for _, rowAny := range colsRes["data"].([]any) {
		row := rowAny.(map[string]any)
		tbl := row["table"].(string)
		col := row["column"].(string)
		if colBytes[tbl] == nil {
			colBytes[tbl] = map[string]int64{}
		}
		colBytes[tbl][col] = asInt64(row["compressed_bytes"])
	}
	idxBytes := map[string]int64{}
	for _, rowAny := range idxRes["data"].([]any) {
		row := rowAny.(map[string]any)
		idxBytes[row["name"].(string)] = asInt64(row["data_compressed_bytes"])
	}

	logsRows := asInt64(tableStats["logs"]["rows"])
	eventsRows := asInt64(tableStats["events"]["rows"])
	if logsRows != totalRows || eventsRows != totalRows {
		fmt.Fprintf(os.Stderr, "ERROR: unexpected row count mismatch: totalRows=%d logs=%d events=%d\n", totalRows, logsRows, eventsRows)
		os.Exit(1)
	}

	logsCompTotal := asInt64(tableStats["logs"]["data_compressed_bytes"])
	logsOnDisk := asInt64(tableStats["logs"]["bytes_on_disk"])
	logsRecSeq := colBytes["logs"]["rec_seq"]
	logsArgs := colBytes["logs"]["args"]
	logsBody := colBytes["logs"]["body"]
	logsTraceSpan := colBytes["logs"]["trace_id"] + colBytes["logs"]["span_id"]
	logsContentBytes := logsCompTotal - logsRecSeq - logsArgs
	textIdxBytes := idxBytes["idx_body_text"]

	eventsCompTotal := asInt64(tableStats["events"]["data_compressed_bytes"])
	eventsOnDisk := asInt64(tableStats["events"]["bytes_on_disk"])
	eventsRecSeq := colBytes["events"]["rec_seq"]
	eventsIngestTs := colBytes["events"]["ingest_ts"]
	eventsGen := colBytes["events"]["gen"]
	eventsContentBytes := eventsCompTotal - eventsRecSeq - eventsIngestTs - eventsGen

	tplRollupOnDisk := asInt64(tableStats["template_counts_1m"]["bytes_on_disk"])
	evtRollupOnDisk := asInt64(tableStats["event_counts_1m"]["bytes_on_disk"])

	// Text index search latency & needle verification on the loaded dataset
	tSearch := time.Now()
	searchRes, err := chAdmin.queryJSON(`
		SELECT count() AS hits
		FROM bind.logs
		WHERE hasAllTokens(lower(body), 'stripewebhooktimeout inv_spike_994210')
	`)
	if err != nil {
		fmt.Fprintf(os.Stderr, "ERROR running text search check: %v\n", err)
		os.Exit(1)
	}
	searchMs := float64(time.Since(tSearch).Microseconds()) / 1000.0
	searchHits := asInt64(searchRes["data"].([]any)[0].(map[string]any)["hits"])
	if searchHits != 5 {
		fmt.Fprintf(os.Stderr, "ERROR: expected 5 planted needle hits, got %d\n", searchHits)
		os.Exit(1)
	}
	searchExpBytes, _ := chAdmin.exec(
		"EXPLAIN indexes = 1 SELECT count() FROM bind.logs WHERE hasAllTokens(lower(body), 'stripewebhooktimeout inv_spike_994210')",
		nil, nil,
	)

	// Optional scaled slot-vs-map comparison on a deterministic slice of the loaded events
	var mapBench map[string]any
	if *mapMaxGB > 0 {
		mapRowsLimit := int64(math.Min(float64(totalRows), (*mapMaxGB*float64(bytesPerGB))/avgRawBytes))
		fmt.Printf("Building bind._spike_events_map comparison table (up to %d rows for project 1001)...\n", mapRowsLimit)
		if _, err := ch.exec(`
			CREATE TABLE bind._spike_events_map
			(
				project_id      UInt32,
				event_id        UInt64,
				template_id     UInt64 CODEC(ZSTD(1)),
				parser_version  UInt32 CODEC(ZSTD(1)),
				ts              DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
				ingest_ts       DateTime64(3, 'UTC') CODEC(Delta(8), ZSTD(1)),
				env             LowCardinality(String),
				service         LowCardinality(String),
				release         LowCardinality(String),
				severity        UInt8 CODEC(ZSTD(1)),
				actor           String CODEC(ZSTD(1)),
				account         String CODEC(ZSTD(1)),
				fields          Map(LowCardinality(String), String) CODEC(ZSTD(1)),
				rec_seq         UInt64 CODEC(Delta(8), ZSTD(1)),
				gen             UInt32 CODEC(ZSTD(1)),
				edge            UInt8 CODEC(ZSTD(1)),
				retention_days  UInt16 CODEC(ZSTD(1))
			)
			ENGINE = ReplicatedMergeTree
			PARTITION BY toMonday(ts)
			ORDER BY (project_id, event_id, ts)
		`, nil, nil); err != nil {
			fmt.Fprintf(os.Stderr, "ERROR creating _spike_events_map: %v\n", err)
			os.Exit(1)
		}
		if _, err := chAdmin.exec(fmt.Sprintf(`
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
					'is_trial', ifNull(if(b01, 'true', 'false'), '')
				) AS fields,
				rec_seq, gen, edge, retention_days
			FROM bind.events
			WHERE project_id = 1001
			LIMIT %d
		`, mapRowsLimit), nil, nil); err != nil {
			fmt.Fprintf(os.Stderr, "ERROR populating _spike_events_map: %v\n", err)
			os.Exit(1)
		}
		if _, err := ch.exec("OPTIMIZE TABLE bind._spike_events_map FINAL", nil, nil); err != nil {
			fmt.Fprintf(os.Stderr, "ERROR optimizing _spike_events_map: %v\n", err)
			os.Exit(1)
		}
		p1001RowsRes, _ := chAdmin.queryJSON("SELECT count() AS c FROM bind.events WHERE project_id = 1001")
		mapRowsRes, _ := ch.queryJSON("SELECT count() AS c FROM bind._spike_events_map")
		p1001Rows := asInt64(p1001RowsRes["data"].([]any)[0].(map[string]any)["c"])
		mapRows := asInt64(mapRowsRes["data"].([]any)[0].(map[string]any)["c"])
		mapPartsRes, _ := ch.queryJSON("SELECT sum(bytes_on_disk) AS b FROM system.parts WHERE database='bind' AND table='_spike_events_map' AND active=1")
		mapOnDisk := asInt64(mapPartsRes["data"].([]any)[0].(map[string]any)["b"])

		slotQ := "SELECT s05 AS plan, count() AS n, round(sum(f01), 2) AS rev, quantileExact(0.95)(i01) AS p95_ms FROM bind.events WHERE project_id = 1001 AND event_id = 5001 GROUP BY plan ORDER BY plan"
		mapQ := "SELECT fields['plan'] AS plan, count() AS n, round(sum(toFloat64(fields['amount_usd'])), 2) AS rev, quantileExact(0.95)(toInt64(fields['latency_ms'])) AS p95_ms FROM bind._spike_events_map WHERE project_id = 1001 AND event_id = 5001 GROUP BY plan ORDER BY plan"

		timeQuery := func(q string) (float64, int64, []byte) {
			// 1 warmup + 3 timed runs
			if _, err := chAdmin.queryJSON(q); err != nil {
				panic(err)
			}
			var times []float64
			var rb int64
			var dataBytes []byte
			for i := 0; i < 3; i++ {
				t0 := time.Now()
				res, err := chAdmin.queryJSON(q)
				if err != nil {
					panic(err)
				}
				times = append(times, float64(time.Since(t0).Microseconds())/1000.0)
				if stats, ok := res["statistics"].(map[string]any); ok {
					rb = asInt64(stats["bytes_read"])
				}
				dataBytes, _ = json.Marshal(res["data"])
			}
			sort.Float64s(times)
			return times[len(times)/2], rb, dataBytes
		}
		sMs, sRead, sData := timeQuery(slotQ)
		mMs, mRead, mData := timeQuery(mapQ)
		if p1001Rows == mapRows && !bytes.Equal(sData, mData) {
			fmt.Fprintf(os.Stderr, "ERROR: slot vs map query results diverged!\n  slot=%s\n  map=%s\n", string(sData), string(mData))
			os.Exit(1)
		}

		mapBench = map[string]any{
			"project_1001_events_rows": p1001Rows,
			"map_table_rows":           mapRows,
			"exact_same_rowset":        p1001Rows == mapRows,
			"exact_result_match":       p1001Rows == mapRows && bytes.Equal(sData, mData),
			"map_bytes_on_disk":        mapOnDisk,
			"map_bytes_per_row":        math.Round((float64(mapOnDisk)/float64(mapRows))*100) / 100,
			"slot_median_ms":           math.Round(sMs*100) / 100,
			"map_median_ms":            math.Round(mMs*100) / 100,
			"slot_bytes_read":          sRead,
			"map_bytes_read":           mRead,
			"speedup_x":                math.Round((mMs/sMs)*100) / 100,
			"read_bytes_reduction_x":   math.Round((float64(mRead)/float64(sRead))*100) / 100,
		}
		_, _ = ch.exec("DROP TABLE IF EXISTS bind._spike_events_map SYNC", nil, nil)
	}

	rawGBActual := float64(totalRawBytes) / float64(bytesPerGB)
	isFull100GB := totalRawBytes >= 100*bytesPerGB
	scaleLabel := "FULL_100GB"
	if !isFull100GB {
		scaleLabel = fmt.Sprintf("SCALED_LOCAL_RUN (%.2f GB of 100.00 GB target)", rawGBActual)
	}

	costModelEquivalents := map[string]any{
		"note":                           "Measured equivalents of §16 cost-model.mjs inputs (cost-model.mjs NOT modified by this spike)",
		"raw_bytes_per_line":             math.Round((float64(totalRawBytes)/float64(totalRows))*100) / 100,
		"LOGS_BODY_BYTES_PER_ROW":        math.Round((float64(logsBody)/float64(logsRows))*100) / 100,
		"LOGS_TRACE_SPAN_BYTES_PER_ROW":  math.Round((float64(logsTraceSpan)/float64(logsRows))*100) / 100,
		"LOGS_RATIO_content_only":        math.Round((float64(totalRawBytes)/float64(logsContentBytes))*100) / 100,
		"LOGS_RATIO_total_on_disk":       math.Round((float64(totalRawBytes)/float64(logsOnDisk))*100) / 100,
		"LOGS_ID_BYTES":                  math.Round((float64(logsRecSeq)/float64(logsRows))*1000) / 1000,
		"ARGS_RECORD_SHARE":              math.Round((float64(totalSDKRows)/float64(totalRows))*1000) / 1000,
		"ARGS_BYTES_PER_RECORD":          math.Round((float64(logsArgs)/float64(totalSDKRows))*100) / 100,
		"TEXT_INDEX_OVERHEAD":            math.Round((float64(textIdxBytes)/float64(logsContentBytes))*1000) / 1000,
		"TEXT_INDEX_BYTES_PER_ROW":       math.Round((float64(textIdxBytes)/float64(logsRows))*100) / 100,
		"EVENTS_CONTENT_RATIO":           math.Round((float64(totalRawBytes)/float64(eventsContentBytes))*100) / 100,
		"EVENTS_RATIO_total_on_disk":     math.Round((float64(totalRawBytes)/float64(eventsOnDisk))*100) / 100,
		"EVENTS_BYTES_PER_ROW_content":   math.Round((float64(eventsContentBytes)/float64(eventsRows))*100) / 100,
		"EVENTS_BYTES_PER_ROW_on_disk":   math.Round((float64(eventsOnDisk)/float64(eventsRows))*100) / 100,
		"EVENTS_ID_BYTES":                math.Round((float64(eventsRecSeq+eventsIngestTs)/float64(eventsRows))*1000) / 1000,
		"EVENTS_GEN_BYTES":               math.Round((float64(eventsGen)/float64(eventsRows))*1000) / 1000,
		"ROLLUP_TEMPLATE_BYTES_PER_LINE": math.Round((float64(tplRollupOnDisk)/float64(totalRows))*1000) / 1000,
		"ROLLUP_EVENT_BYTES_PER_LINE":    math.Round((float64(evtRollupOnDisk)/float64(totalRows))*1000) / 1000,
		"ROLLUP_TOTAL_BYTES_PER_LINE":    math.Round((float64(tplRollupOnDisk+evtRollupOnDisk)/float64(totalRows))*1000) / 1000,
	}

	report := map[string]any{
		"clickhouse_version":     chVersion,
		"run_scale_label":        scaleLabel,
		"is_full_100gb":          isFull100GB,
		"target_raw_gb":          *rawGB,
		"actual_raw_gb":          math.Round(rawGBActual*1000) / 1000,
		"actual_raw_bytes":       totalRawBytes,
		"rows_loaded":            totalRows,
		"sdk_rows_loaded":        totalSDKRows,
		"load_seconds":           math.Round(loadElapsed.Seconds()*100) / 100,
		"rollup_seconds":         math.Round(rollupElapsed.Seconds()*100) / 100,
		"sustained_rows_per_sec": math.Round(float64(totalRows) / loadElapsed.Seconds()),
		"sustained_raw_mb_per_s": math.Round((float64(totalRawBytes)/1e6)/loadElapsed.Seconds()*10) / 10,
		"host_free_disk_gib":     math.Round(availGB*100) / 100,
		"cost_model_equivalents": costModelEquivalents,
		"tables":                 partsRes["data"],
		"skipping_indices":       idxRes["data"],
		"columns":                colsRes["data"],
		"text_search_on_loaded": map[string]any{
			"hits":          searchHits,
			"latency_ms":    math.Round(searchMs*100) / 100,
			"explain_lines": strings.Split(strings.TrimSpace(string(searchExpBytes)), "\n"),
		},
		"slot_vs_map_on_loaded": mapBench,
	}

	jsonOut, _ := json.MarshalIndent(report, "", "  ")
	if *outJSON != "" {
		if err := os.WriteFile(*outJSON, jsonOut, 0644); err != nil {
			fmt.Fprintf(os.Stderr, "ERROR writing %s: %v\n", *outJSON, err)
			os.Exit(1)
		}
		fmt.Printf("Wrote JSON benchmark report to %s\n", *outJSON)
	}

	fmt.Printf("\n=== SUMMARY (%s) ===\n", scaleLabel)
	summaryBytes, _ := json.MarshalIndent(costModelEquivalents, "", "  ")
	fmt.Println(string(summaryBytes))
	if mapBench != nil {
		mb, _ := json.MarshalIndent(mapBench, "", "  ")
		fmt.Printf("Slot vs Map on loaded dataset:\n%s\n", string(mb))
	}
}
