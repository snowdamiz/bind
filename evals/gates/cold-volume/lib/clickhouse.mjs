// Zero-dependency ClickHouse HTTP client and S3/cache ProfileEvents tracker.
//
// Security invariant:
//   - SQL statements are sent strictly in HTTP POST bodies (never CLI args or URL params).
//   - Backups/restores use configured named collections or disks so credentials never appear
//     in SQL text or `system.query_log`.

const S3_AND_CACHE_EVENT_SQL = `
SELECT event, toInt64(value) AS value
FROM system.events
WHERE event LIKE 'S3%'
   OR event LIKE 'DiskS3%'
   OR event LIKE 'CachedReadBuffer%'
   OR event LIKE 'FilesystemCache%'
   OR event LIKE 'ReadBufferFromS3%'
   OR event LIKE 'WriteBufferFromS3%'
ORDER BY event
FORMAT JSONEachRow
`;

export class ClickHouseClient {
  constructor({ endpoint, user = "default", password = "" }) {
    this.endpoint = endpoint.replace(/\/+$/, "");
    this.user = user;
    this._password = password;
  }

  async queryText(sql, settings = {}) {
    const url = new URL(`${this.endpoint}/`);
    for (const [k, v] of Object.entries(settings)) {
      url.searchParams.set(k, String(v));
    }
    const headers = {
      "Content-Type": "text/plain; charset=utf-8",
      "X-ClickHouse-User": this.user,
    };
    if (this._password) {
      headers["X-ClickHouse-Key"] = this._password;
    }

    const startNs = process.hrtime.bigint();
    const res = await fetch(url, {
      method: "POST",
      headers,
      body: sql,
    });
    const text = await res.text();
    const durationMs = Number(process.hrtime.bigint() - startNs) / 1e6;

    if (!res.ok) {
      throw new Error(
        `ClickHouse HTTP ${res.status} (${durationMs.toFixed(1)} ms): ${text.slice(0, 1200)}`
      );
    }

    let summary = null;
    const summaryHeader = res.headers.get("x-clickhouse-summary");
    if (summaryHeader) {
      try {
        summary = JSON.parse(summaryHeader);
      } catch {
        summary = null;
      }
    }

    return {
      text,
      durationMs,
      queryId: res.headers.get("x-clickhouse-query-id") || "",
      summary,
    };
  }

  async queryJsonRows(sql, settings = {}) {
    const wrapped = /\bFORMAT\s+JSONEachRow\b/i.test(sql)
      ? sql
      : `${sql.trim().replace(/;+$/, "")}\nFORMAT JSONEachRow`;
    const res = await this.queryText(wrapped, settings);
    const rows = res.text
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean)
      .map((line) => JSON.parse(line));
    return { rows, durationMs: res.durationMs, queryId: res.queryId, summary: res.summary };
  }

  async ping() {
    try {
      const res = await fetch(`${this.endpoint}/ping`);
      return res.ok;
    } catch {
      return false;
    }
  }

  async waitReady(timeoutMs = 60_000) {
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      if (await this.ping()) {
        try {
          const { rows } = await this.queryJsonRows("SELECT version() AS v");
          if (rows[0]?.v) return rows[0].v;
        } catch {
          // retry until server accepts queries
        }
      }
      await new Promise((r) => setTimeout(r, 500));
    }
    throw new Error(`Timed out waiting for ClickHouse at ${this.endpoint} after ${timeoutMs}ms`);
  }

  async snapshotEvents() {
    const { rows } = await this.queryJsonRows(S3_AND_CACHE_EVENT_SQL);
    const map = Object.create(null);
    for (const row of rows) {
      map[row.event] = Number(row.value);
    }
    return map;
  }
}

export function diffEvents(before, after) {
  const keys = new Set([...Object.keys(before), ...Object.keys(after)]);
  const delta = {};
  for (const k of [...keys].sort()) {
    const d = (after[k] || 0) - (before[k] || 0);
    if (d !== 0) delta[k] = d;
  }
  return delta;
}

/**
 * Summarize ClickHouse S3 ProfileEvents delta into Class A / Class B / Delete / Bytes buckets
 * aligned with Cloudflare R2 pricing (§16 Table T3e) and S3-compatible provider tracking.
 *
 * Note on ClickHouse S3 counters:
 *   ClickHouse increments BOTH `S3*` (all S3 client ops, including disk & backup) and `DiskS3*`
 *   (disk-only subset). We use the top-level `S3*` verb counters so disk ops + BACKUP/RESTORE
 *   are counted once without double-counting `DiskS3*`.
 */
export function summarizeS3Delta(delta) {
  const n = (key) => Number(delta[key] || 0);

  const putObject = n("S3PutObject");
  const createMultipart = n("S3CreateMultipartUpload");
  const uploadPart = n("S3UploadPart");
  const completeMultipart = n("S3CompleteMultipartUpload");
  const abortMultipart = n("S3AbortMultipartUpload");
  const copyObject = n("S3CopyObject");
  const listObjects = n("S3ListObjects");
  const deleteObjects = n("S3DeleteObjects");

  const getObject = n("S3GetObject");
  const headObject = n("S3HeadObject");

  // R2 Class A = mutating writes + listings (DeleteObject/DeleteObjects are free on R2, tracked separately)
  const classA =
    putObject +
    createMultipart +
    uploadPart +
    completeMultipart +
    abortMultipart +
    copyObject +
    listObjects;
  const classB = getObject + headObject;

  const s3ReadBytes = n("ReadBufferFromS3Bytes") || n("S3ReadBytes");
  const s3WriteBytes = n("WriteBufferFromS3Bytes") || n("S3WriteBytes");

  const cacheHits = n("CachedReadBufferReadFromCacheHits");
  const cacheMisses = n("CachedReadBufferReadFromCacheMisses");
  const cacheHitBytes = n("CachedReadBufferReadFromCacheBytes");
  const cacheMissBytes = n("CachedReadBufferReadFromSourceBytes");

  return {
    classA,
    classB,
    deleteRequests: deleteObjects,
    totalRequests: classA + classB + deleteObjects,
    verbs: {
      PutObject: putObject,
      CreateMultipartUpload: createMultipart,
      UploadPart: uploadPart,
      CompleteMultipartUpload: completeMultipart,
      AbortMultipartUpload: abortMultipart,
      CopyObject: copyObject,
      ListObjects: listObjects,
      DeleteObjects: deleteObjects,
      GetObject: getObject,
      HeadObject: headObject,
    },
    clickhouseAggregateCounters: {
      S3WriteRequestsCount: n("S3WriteRequestsCount"),
      S3ReadRequestsCount: n("S3ReadRequestsCount"),
    },
    bytes: {
      readFromS3: s3ReadBytes,
      writtenToS3: s3WriteBytes,
    },
    cache: {
      hits: cacheHits,
      misses: cacheMisses,
      hitBytes: cacheHitBytes,
      missBytes: cacheMissBytes,
    },
    rawDelta: delta,
  };
}
