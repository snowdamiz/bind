package main

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"math/rand"
	"strings"
)

const wireBytes = 64 * 1024

type fixture struct {
	body         []byte
	decodedBytes int
	records      int
	digest       string
}

func gzipBody(plain []byte, level, padding int) ([]byte, error) {
	var buffer bytes.Buffer
	writer, err := gzip.NewWriterLevel(&buffer, level)
	if err != nil {
		return nil, err
	}
	if padding > 0 {
		writer.Name = strings.Repeat("x", padding-1)
	}
	if _, err := writer.Write(plain); err != nil {
		return nil, err
	}
	if err := writer.Close(); err != nil {
		return nil, err
	}
	return buffer.Bytes(), nil
}

func fixtureOfSize(seed int64, target int) (fixture, error) {
	const records = 4
	rng := rand.New(rand.NewSource(seed))
	fields := make([]string, records)
	for i := range fields {
		data := make([]byte, 24_000)
		rng.Read(data)
		fields[i] = base64.StdEncoding.EncodeToString(data)
	}
	makeJSON := func(length int) []byte {
		return []byte(fmt.Sprintf(
			`{"records":[{"body":"%s"},{"body":"%s"},{"body":"%s"},{"body":"%s"}]}`,
			fields[0][:length], fields[1][:length], fields[2][:length], fields[3][:length],
		))
	}
	// Tune the JSON content length. A short gzip filename fills the last few
	// bytes so the wire size is exact across the fixture corpus.
	best := 0
	var plain []byte
	for lower, upper := 16_000, 26_000; lower <= upper; {
		length := (lower + upper) / 2
		candidate := makeJSON(length)
		zipped, err := gzipBody(candidate, gzip.BestSpeed, 0)
		if err != nil {
			return fixture{}, err
		}
		if len(zipped) <= target-2 || len(zipped) == target {
			if len(zipped) > best {
				best, plain = len(zipped), candidate
			}
			lower = length + 1
		} else {
			upper = length - 1
		}
	}
	if target-best > 128 {
		return fixture{}, fmt.Errorf("unable to fit gzip fixture within 128 bytes of %d", target)
	}
	body, err := gzipBody(plain, gzip.BestSpeed, target-best)
	if err != nil {
		return fixture{}, err
	}
	if len(body) != target {
		return fixture{}, fmt.Errorf("wire fixture has %d bytes, expected %d", len(body), target)
	}
	sum := sha256.Sum256(plain)
	return fixture{body: body, decodedBytes: len(plain), records: records, digest: hex.EncodeToString(sum[:])}, nil
}
