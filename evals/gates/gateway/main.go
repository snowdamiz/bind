package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

func (g gateway) stats(ctx context.Context) (map[string]int64, error) {
	filter := `^(cluster\.mesh\.upstream_(rq_(total|[1-5][0-9][0-9]|timeout|pending_overflow|retry)|cx_(total|connect_fail|overflow))|http\.gate\.downstream_rq_(2xx|4xx|5xx|completed))$`
	uri := g.admin + "/stats?format=json&filter=" + url.QueryEscape(filter)
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, uri, nil)
	if err != nil {
		return nil, err
	}
	response, err := g.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("Envoy stats returned HTTP %d", response.StatusCode)
	}
	var out struct {
		Stats []struct {
			Name  string
			Value int64
		}
	}
	if err = json.NewDecoder(response.Body).Decode(&out); err != nil {
		return nil, err
	}
	stats := make(map[string]int64, len(out.Stats))
	for _, metric := range out.Stats {
		stats[metric.Name] = metric.Value
	}
	if _, ok := stats["cluster.mesh.upstream_rq_total"]; !ok {
		return nil, fmt.Errorf("Envoy mesh cluster counter is missing")
	}
	return stats, nil
}

type control struct {
	Name           string
	Requests       int
	ExpectedStatus int
	Statuses       map[int]int
	Error          string         `json:",omitempty"`
	Flushes        map[string]int `json:",omitempty"`
	PeakHeld       int            `json:",omitempty"`
}

func (g gateway) checkStatus(ctx context.Context, name string, body []byte, encoding string, status int, expected string) control {
	got, data, err := g.post(ctx, "/regular", body, encoding)
	result := control{Name: name, Requests: 1, ExpectedStatus: status, Statuses: map[int]int{got: 1}}
	if err != nil {
		result.Error = err.Error()
	} else if got != status || !bytes.Contains(data, []byte(expected)) {
		result.Error = fmt.Sprintf("got HTTP %d %s, expected HTTP %d containing %q", got, data, status, expected)
	}
	return result
}

func (g gateway) checkGroup(ctx context.Context, want fixture, reason string, requests, shards int) control {
	results := make(chan outcome, requests)
	start := make(chan struct{})
	var clients sync.WaitGroup
	for i := range requests {
		clients.Go(func() {
			<-start
			path := fmt.Sprintf("/grouped/%d", i%shards)
			results <- g.send(ctx, path, want, time.Now(), 0)
		})
	}
	close(start)
	clients.Wait()
	close(results)

	e := evidence{completed: make(map[int]groupEvidence)}
	result := control{Name: reason, Requests: requests, ExpectedStatus: 200, Statuses: make(map[int]int)}
	for reply := range results {
		result.Statuses[reply.status]++
		if reply.fault != "" {
			result.Error = fmt.Sprintf("%s: %v", reply.fault, reply.err)
		} else if err := e.add(reply.receipt.groupAck, reply.receipt.DecodedBytes, true); err != nil {
			result.Error = err.Error()
		}
	}
	flushes, peak, err := e.check()
	result.Flushes, result.PeakHeld = flushes, peak
	if result.Error == "" {
		switch {
		case err != nil:
			result.Error = err.Error()
		case len(flushes) != 1 || flushes[reason] == 0:
			result.Error = fmt.Sprintf("expected only %s flushes, got %v", reason, flushes)
		}
	}
	return result
}

func (g gateway) controls(ctx context.Context, want fixture) ([]control, error) {
	corrupt := slices.Clone(want.body)
	corrupt[len(corrupt)-8] ^= 1
	invalidJSON := bytes.Repeat([]byte("x"), 65_000)
	invalid, err := gzipBody(invalidJSON, gzip.NoCompression, 0)
	if err != nil {
		return nil, err
	}
	invalid, err = gzipBody(invalidJSON, gzip.NoCompression, wireBytes-len(invalid))
	if err != nil {
		return nil, err
	}
	prefix, err := fixtureOfSize(31, wireBytes-512)
	if err != nil {
		return nil, err
	}
	expansion := bytes.Repeat([]byte("x"), 131_073)
	appendix, err := gzipBody(expansion, gzip.DefaultCompression, 0)
	if err != nil {
		return nil, err
	}
	appendix, err = gzipBody(expansion, gzip.DefaultCompression, 512-len(appendix))
	if err != nil {
		return nil, err
	}

	return []control{
		g.checkStatus(ctx, "missing gzip encoding", want.body, "", 415, "expected gzip"),
		g.checkStatus(ctx, "wire body too short", want.body[:wireBytes-1], "gzip", 400, "expected 64 KiB on wire"),
		g.checkStatus(ctx, "wire body too long", append(slices.Clone(want.body), 0), "gzip", 413, ""),
		g.checkStatus(ctx, "invalid gzip CRC", corrupt, "gzip", 400, "invalid gzip"),
		g.checkStatus(ctx, "invalid JSON", invalid, "gzip", 400, "invalid records JSON"),
		g.checkStatus(ctx, "decoded size limit", append(prefix.body, appendix...), "gzip", 413, "decoded size limit exceeded"),
		g.checkGroup(ctx, want, "timer", 1, 1),
		g.checkGroup(ctx, want, "bytes", (groupByteLimit+want.decodedBytes-1)/want.decodedBytes, 1),
		g.checkGroup(ctx, want, "held", groupHeldLimit, 8),
	}, nil
}

type report struct {
	Mode, StartedUTC, Host, Go       string
	CorpusSizes                      []int
	Controls                         []control `json:",omitempty"`
	Stages                           []stage   `json:",omitempty"`
	HighestGroupedRateWithoutRefusal int
	Pass                             bool
}

func ratesOf(text string) ([]int, error) {
	var rates []int
	for _, part := range strings.Split(text, ",") {
		rate, err := strconv.Atoi(part)
		if err != nil || rate < 1 || rate > 4_000 || slices.Contains(rates, rate) {
			return nil, fmt.Errorf("rates must be unique integers in [1, 4000]")
		}
		rates = append(rates, rate)
		if len(rates) > 16 {
			return nil, fmt.Errorf("up to 16 rates are supported")
		}
	}
	return rates, nil
}

func loopbackAddress(address string) bool {
	host, port, err := net.SplitHostPort(address)
	return err == nil && host == "127.0.0.1" && port != ""
}

func run() (bool, error) {
	mode := flag.String("mode", "smoke", "smoke, regular, grouped or controls")
	rate := flag.String("rates", "", "comma-separated requests per second")
	seconds := flag.Int("seconds", 0, "seconds per rate (defaults to 3 for smoke or 600 for a rate run)")
	proxy := flag.String("proxy", "", "Envoy 127.0.0.1:port")
	admin := flag.String("admin", "", "Envoy admin 127.0.0.1:port")
	output := flag.String("output", "", "path for JSON results")
	flag.Parse()
	if !loopbackAddress(*proxy) || !loopbackAddress(*admin) || *output == "" {
		return false, fmt.Errorf("loopback proxy and admin addresses and a result path are required")
	}
	if *seconds == 0 {
		*seconds = 600
		if *mode == "smoke" {
			*seconds = 3
		}
	}
	if *seconds < 1 || *seconds > 600 {
		return false, fmt.Errorf("seconds must be in [1, 600]")
	}
	if *rate == "" {
		switch *mode {
		case "regular":
			*rate = "2000"
		case "grouped":
			*rate = "900,1100,1300,1500,1750,2000"
		case "smoke", "controls":
			*rate = "8"
		default:
			return false, fmt.Errorf("unknown mode %q", *mode)
		}
	}
	rates, err := ratesOf(*rate)
	if err != nil {
		return false, err
	}
	if *mode != "regular" && *mode != "grouped" && *mode != "smoke" && *mode != "controls" {
		return false, fmt.Errorf("unknown mode %q", *mode)
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	transport := &http.Transport{
		DialContext:  (&net.Dialer{Timeout: 2 * time.Second}).DialContext,
		MaxIdleConns: maxInflight + 1, MaxIdleConnsPerHost: maxInflight, MaxConnsPerHost: maxInflight,
		IdleConnTimeout: 15 * time.Second,
	}
	defer transport.CloseIdleConnections()
	g := gateway{
		client: &http.Client{
			Transport: transport, Timeout: 6 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
		url: "http://" + *proxy, admin: "http://" + *admin,
	}

	result := report{Mode: *mode, StartedUTC: time.Now().UTC().Format(time.RFC3339Nano),
		Host: runtime.GOOS + "/" + runtime.GOARCH, Go: runtime.Version(), Pass: true}
	corpus := make([]fixture, 16)
	for i := range corpus {
		corpus[i], err = fixtureOfSize(int64(i)+1, wireBytes)
		if err != nil {
			return false, err
		}
		result.CorpusSizes = append(result.CorpusSizes, corpus[i].decodedBytes)
	}
	if *mode == "controls" {
		result.Controls, err = g.controls(ctx, corpus[0])
		if err != nil {
			return false, err
		}
		for _, control := range result.Controls {
			result.Pass = result.Pass && control.Error == ""
		}
	} else {
		modes := []string{*mode}
		if *mode == "smoke" {
			modes = []string{"regular", "grouped"}
		}
		for _, stageMode := range modes {
			shards := 1
			if stageMode == "grouped" {
				shards = 8
			}
			for _, rate := range rates {
				stage := g.load(ctx, stageMode, rate, *seconds, shards, corpus, *mode == "smoke")
				result.Stages = append(result.Stages, stage)
				fmt.Fprintf(os.Stderr, "%s %d/s x %ds: %d/%d verified, p99 %d us, %d HTTP 503, pass=%t\n",
					stageMode, rate, *seconds, stage.Verified, stage.Scheduled, stage.Latency.P99us, stage.HTTPStatuses[503], stage.Pass)
				if stage.Pass && stageMode == "grouped" {
					result.HighestGroupedRateWithoutRefusal = max(result.HighestGroupedRateWithoutRefusal, stage.Rate)
				}
				if stageMode == "regular" {
					result.Pass = result.Pass && stage.Pass
				}
				if ctx.Err() != nil {
					break
				}
			}
		}
		if *mode != "regular" {
			result.Pass = result.Pass && result.HighestGroupedRateWithoutRefusal > 0
		}
		if *mode == "smoke" {
			for _, stage := range result.Stages {
				result.Pass = result.Pass && stage.Pass
			}
		}
	}
	result.Pass = result.Pass && ctx.Err() == nil
	data, err := json.MarshalIndent(result, "", "  ")
	if err != nil {
		return false, err
	}
	return result.Pass, os.WriteFile(*output, append(data, '\n'), 0644)
}

func main() {
	pass, err := run()
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
	}
	if err != nil || !pass {
		os.Exit(1)
	}
}
