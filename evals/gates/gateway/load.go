package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"sync"
	"sync/atomic"
	"time"
)

const (
	maxInflight    = 512
	maxLag         = 10 * time.Millisecond
	groupByteLimit = 8_000_000
	groupHeldLimit = 350
)

type groupAck struct {
	ID      int    `json:"group_id"`
	Reason  string `json:"reason"`
	Bytes   int    `json:"group_bytes"`
	Count   int    `json:"group_count"`
	Held    int    `json:"node_held"`
	OpenNS  int64  `json:"open_ns"`
	FlushNS int64  `json:"flush_ns"`
}

type receipt struct {
	WireBytes    int    `json:"wire_bytes"`
	DecodedBytes int    `json:"decoded_bytes"`
	Records      int    `json:"records"`
	Digest       string `json:"sha256"`
	groupAck
}

type outcome struct {
	status       int
	receipt      receipt
	elapsed, lag time.Duration
	err          error
	fault        string
}

type gateway struct {
	client     *http.Client
	url, admin string
}

func (g gateway) post(ctx context.Context, path string, body []byte, encoding string) (int, []byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, g.url+path, bytes.NewReader(body))
	if err != nil {
		return 0, nil, err
	}
	// Clear GetBody so the HTTP transport cannot replay a POST after a socket failure.
	req.GetBody = nil
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Content-Encoding", encoding)
	response, err := g.client.Do(req)
	if err != nil {
		return 0, nil, err
	}
	defer response.Body.Close()
	reply, err := io.ReadAll(io.LimitReader(response.Body, 4097))
	if len(reply) > 4096 {
		return response.StatusCode, nil, fmt.Errorf("response exceeds 4096 bytes")
	}
	return response.StatusCode, reply, err
}

func (g gateway) send(ctx context.Context, path string, want fixture, scheduled time.Time, lagLimit time.Duration) outcome {
	lag := time.Since(scheduled)
	if lagLimit > 0 && lag > lagLimit {
		return outcome{lag: lag, fault: "start_late"}
	}
	status, body, err := g.post(ctx, path, want.body, "gzip")
	result := outcome{status: status, elapsed: time.Since(scheduled), lag: lag, err: err}
	if err != nil {
		result.fault = "transport"
	} else if status != http.StatusOK {
		result.fault = "status"
		result.err = fmt.Errorf("HTTP %d: %s", status, body)
	} else {
		result.err = json.Unmarshal(body, &result.receipt)
		got := result.receipt
		if result.err == nil && (got.WireBytes != wireBytes || got.DecodedBytes != want.decodedBytes ||
			got.Records != want.records || got.Digest != want.digest) {
			result.err = fmt.Errorf("incorrect receipt: %+v, expected %d decoded bytes, %d records, SHA-256 %s",
				got, want.decodedBytes, want.records, want.digest)
		}
		if result.err != nil {
			result.fault = "receipt"
		}
	}
	return result
}

type groupEvidence struct {
	ack                   groupAck
	seen, bytes, maxBytes int
}

type evidence struct {
	completed map[int]groupEvidence
}

func (e evidence) add(ack groupAck, bytes int, grouped bool) error {
	if !grouped {
		if ack != (groupAck{Reason: "regular"}) {
			return fmt.Errorf("regular request has group receipt %+v", ack)
		}
		return nil
	}
	if ack.ID <= 0 || ack.Count < 1 || ack.Count > ack.Held || ack.Held > groupHeldLimit ||
		ack.OpenNS < 0 || ack.FlushNS < ack.OpenNS || ack.Bytes < bytes {
		return fmt.Errorf("invalid group receipt %+v", ack)
	}
	valid := false
	switch ack.Reason {
	case "timer":
		valid = ack.OpenNS >= int64(500*time.Millisecond) && ack.Bytes < groupByteLimit && ack.Held < groupHeldLimit
	case "bytes":
		valid = ack.Bytes >= groupByteLimit && ack.OpenNS < int64(500*time.Millisecond) && ack.Held < groupHeldLimit
	case "held":
		valid = ack.Held == groupHeldLimit && ack.OpenNS < int64(500*time.Millisecond)
	}
	if !valid {
		return fmt.Errorf("group fired without meeting its threshold: %+v", ack)
	}
	group := e.completed[ack.ID]
	if group.seen > 0 && group.ack != ack {
		return fmt.Errorf("inconsistent acknowledgement for group %d", ack.ID)
	}
	group.ack = ack
	group.seen++
	group.bytes += bytes
	group.maxBytes = max(group.maxBytes, bytes)
	e.completed[ack.ID] = group
	return nil
}

func (e evidence) check() (map[string]int, int, error) {
	flushes := make(map[string]int)
	highestHeld := 0
	heldBursts := make(map[int64]int)
	for id, group := range e.completed {
		ack := group.ack
		if group.seen != ack.Count || group.bytes != ack.Bytes {
			return flushes, highestHeld, fmt.Errorf("group %d returned %d/%d members and %d/%d bytes",
				id, group.seen, ack.Count, group.bytes, ack.Bytes)
		}
		if ack.Bytes-group.maxBytes >= groupByteLimit {
			return flushes, highestHeld, fmt.Errorf("group %d exceeded one member of byte limit headroom", id)
		}
		flushes[ack.Reason]++
		highestHeld = max(highestHeld, ack.Held)
		if ack.Reason == "held" {
			heldBursts[ack.FlushNS] += group.seen
		}
	}
	for _, held := range heldBursts {
		if held != groupHeldLimit {
			return flushes, highestHeld, fmt.Errorf("held threshold released %d/%d requests", held, groupHeldLimit)
		}
	}
	return flushes, highestHeld, nil
}

type quantiles struct {
	P50us, P99us int64
}

func summarize(values []time.Duration) quantiles {
	if len(values) == 0 {
		return quantiles{}
	}
	slices.Sort(values)
	return quantiles{
		P50us: values[(len(values)*50+99)/100-1].Microseconds(),
		P99us: values[(len(values)*99+99)/100-1].Microseconds(),
	}
}

type stage struct {
	Mode                                                        string
	Rate, Seconds, Shards, Scheduled                            int
	Started, Verified, MinStartedPerSecond, MaxStartedPerSecond int
	Errors                                                      map[string]int
	HTTPStatuses                                                map[int]int
	HTTP503PercentOfSent                                        float64
	ErrorExamples                                               []string
	Latency, DispatchLag                                        quantiles
	Flushes                                                     map[string]int
	PeakHeld                                                    int
	EnvoyCounters                                               map[string]int64
	Pass                                                        bool
}

func (s *stage) problem(kind string, err error) {
	s.Errors[kind]++
	if err != nil && len(s.ErrorExamples) < 8 {
		s.ErrorExamples = append(s.ErrorExamples, err.Error())
	}
}

func (g gateway) load(ctx context.Context, mode string, rate, seconds, shards int, corpus []fixture, proof bool) stage {
	grouped := mode == "grouped"
	lagLimit := maxLag
	if proof {
		lagLimit = 0
	}
	s := stage{Mode: mode, Rate: rate, Seconds: seconds, Shards: shards, Scheduled: rate * seconds,
		Errors: make(map[string]int), HTTPStatuses: make(map[int]int)}
	before, err := g.stats(ctx)
	if err != nil {
		s.problem("envoy_stats", err)
		return s
	}

	evidence := evidence{completed: make(map[int]groupEvidence)}
	latencies := make([]time.Duration, 0, s.Scheduled)
	lags := make([]time.Duration, 0, s.Scheduled)
	results := make(chan outcome, maxInflight)
	slots := make(chan struct{}, maxInflight)
	startCounts := make([]atomic.Int64, seconds)
	paths := []string{"/regular"}
	if grouped {
		paths = make([]string, shards)
		for shard := range paths {
			paths[shard] = fmt.Sprintf("/grouped/%d", shard)
		}
	}

	var collect sync.WaitGroup
	collect.Go(func() {
		for result := range results {
			if result.fault != "client_inflight" {
				lags = append(lags, result.lag)
			}
			if result.fault != "start_late" && result.fault != "client_inflight" {
				s.Started++
				s.HTTPStatuses[result.status]++
			}
			if result.fault != "" {
				s.problem(result.fault, result.err)
			} else if err := evidence.add(result.receipt.groupAck, result.receipt.DecodedBytes, grouped); err != nil {
				s.problem("group_receipt", err)
			} else {
				s.Verified++
				latencies = append(latencies, result.elapsed)
			}
		}
	})

	var requests sync.WaitGroup
	start := time.Now().Add(100 * time.Millisecond)
	timer := time.NewTimer(time.Hour)
	timer.Stop()
	defer timer.Stop()
schedule:
	for i := range s.Scheduled {
		at := start.Add(time.Duration(i) * time.Second / time.Duration(rate))
		if wait := time.Until(at); wait > 0 {
			timer.Reset(wait)
			select {
			case <-timer.C:
			case <-ctx.Done():
				break schedule
			}
		}
		if ctx.Err() != nil {
			break
		}
		select {
		case slots <- struct{}{}:
			requests.Go(func() {
				result := g.send(ctx, paths[i%len(paths)], corpus[i%len(corpus)], at, lagLimit)
				if result.fault != "start_late" {
					second := int((at.Sub(start) + result.lag) / time.Second)
					// Scheduled launches in the final interval may spill past it.
					if second < seconds {
						startCounts[second].Add(1)
					}
				}
				results <- result
				<-slots
			})
		default:
			results <- outcome{fault: "client_inflight"}
		}
	}
	requests.Wait()
	close(results)
	collect.Wait()

	perSecond := make([]int, seconds)
	for i := range perSecond {
		perSecond[i] = int(startCounts[i].Load())
	}
	s.MinStartedPerSecond = slices.Min(perSecond)
	s.MaxStartedPerSecond = slices.Max(perSecond)
	s.Latency = summarize(latencies)
	s.DispatchLag = summarize(lags)
	if s.Started > 0 {
		s.HTTP503PercentOfSent = float64(s.HTTPStatuses[503]) * 100 / float64(s.Started)
	}
	s.Flushes, s.PeakHeld, err = evidence.check()
	if err != nil {
		s.problem("group_accounting", err)
	}
	after, err := g.stats(ctx)
	if err != nil {
		s.problem("envoy_stats", err)
	} else {
		s.EnvoyCounters = make(map[string]int64)
		for name, value := range after {
			s.EnvoyCounters[name] = value - before[name]
		}
		if s.Verified == s.Scheduled && s.EnvoyCounters["cluster.mesh.upstream_rq_total"] != int64(s.Scheduled) {
			s.problem("envoy_accounting", fmt.Errorf("Envoy counted %d upstream requests for %d verified requests",
				s.EnvoyCounters["cluster.mesh.upstream_rq_total"], s.Verified))
		}
	}
	s.Pass = s.Verified == s.Scheduled && len(s.Errors) == 0 && (proof || grouped || s.Latency.P99us < 250_000)
	return s
}
