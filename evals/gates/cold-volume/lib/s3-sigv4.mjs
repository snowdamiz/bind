// Minimal zero-dependency AWS Signature V4 client for S3-compatible bucket setup
// and object inspection in the local MinIO witness.
//
// Security invariant: runs strictly in-process over Node's `fetch` and `node:crypto`.
// Credentials are NEVER passed through child-process argv, URLs, or logs.

import crypto from "node:crypto";

function sha256Hex(data) {
  return crypto.createHash("sha256").update(data).digest("hex");
}

function hmac(key, data) {
  return crypto.createHmac("sha256", key).update(data).digest();
}

function encodeRfc3986(str) {
  return encodeURIComponent(str).replace(
    /[!'()*]/g,
    (ch) => `%${ch.charCodeAt(0).toString(16).toUpperCase()}`
  );
}

function encodePath(pathname) {
  return pathname
    .split("/")
    .map((seg) => encodeRfc3986(seg))
    .join("/");
}

function canonicalQuery(searchParams) {
  const entries = [];
  for (const [k, v] of searchParams.entries()) {
    entries.push([encodeRfc3986(k), encodeRfc3986(v)]);
  }
  entries.sort((a, b) => (a[0] === b[0] ? a[1].localeCompare(b[1]) : a[0].localeCompare(b[0])));
  return entries.map(([k, v]) => `${k}=${v}`).join("&");
}

export class S3SigV4Client {
  constructor({ endpoint, region = "us-east-1", accessKeyId, secretAccessKey }) {
    this.endpoint = endpoint.replace(/\/+$/, "");
    this.region = region;
    this._accessKeyId = accessKeyId;
    this._secretAccessKey = secretAccessKey;
  }

  async signedFetch(method, pathAndQuery, body = "") {
    const url = new URL(`${this.endpoint}${pathAndQuery.startsWith("/") ? "" : "/"}${pathAndQuery}`);
    const now = new Date();
    const amzDate = now.toISOString().replace(/[:-]|\.\d{3}/g, "");
    const dateStamp = amzDate.slice(0, 8);
    const payloadHash = sha256Hex(body);

    const headers = {
      host: url.host,
      "x-amz-content-sha256": payloadHash,
      "x-amz-date": amzDate,
    };

    const sortedKeys = Object.keys(headers).sort();
    const canonicalHeaders = sortedKeys.map((k) => `${k}:${headers[k]}\n`).join("");
    const signedHeaders = sortedKeys.join(";");

    const canonicalRequest = [
      method.toUpperCase(),
      encodePath(url.pathname),
      canonicalQuery(url.searchParams),
      canonicalHeaders,
      signedHeaders,
      payloadHash,
    ].join("\n");

    const credentialScope = `${dateStamp}/${this.region}/s3/aws4_request`;
    const stringToSign = [
      "AWS4-HMAC-SHA256",
      amzDate,
      credentialScope,
      sha256Hex(canonicalRequest),
    ].join("\n");

    const kDate = hmac(`AWS4${this._secretAccessKey}`, dateStamp);
    const kRegion = hmac(kDate, this.region);
    const kService = hmac(kRegion, "s3");
    const kSigning = hmac(kService, "aws4_request");
    const signature = crypto
      .createHmac("sha256", kSigning)
      .update(stringToSign)
      .digest("hex");

    const authorization = `AWS4-HMAC-SHA256 Credential=${this._accessKeyId}/${credentialScope}, SignedHeaders=${signedHeaders}, Signature=${signature}`;

    const res = await fetch(url, {
      method,
      headers: {
        "x-amz-content-sha256": payloadHash,
        "x-amz-date": amzDate,
        authorization,
      },
      body: method === "GET" || method === "HEAD" ? undefined : body,
    });
    const text = await res.text();
    return { status: res.status, ok: res.ok, text, headers: res.headers };
  }

  async ensureBucket(bucket, timeoutMs = 20_000) {
    const deadline = Date.now() + timeoutMs;
    let lastStatus = 0;
    while (Date.now() < deadline) {
      const head = await this.signedFetch("HEAD", `/${bucket}`);
      if (head.status === 200) return { created: false };
      if (head.status === 503) {
        lastStatus = 503;
        await new Promise((r) => setTimeout(r, 300));
        continue;
      }
      const put = await this.signedFetch("PUT", `/${bucket}`);
      if (put.status === 200 || put.status === 409) {
        return { created: put.status === 200 };
      }
      if (put.status === 503) {
        lastStatus = 503;
        await new Promise((r) => setTimeout(r, 300));
        continue;
      }
      throw new Error(`Failed to create bucket '${bucket}': HTTP ${put.status}`);
    }
    throw new Error(`Failed to create bucket '${bucket}': timed out with HTTP ${lastStatus}`);
  }

  async listPrefixStats(bucket, prefix = "") {
    let objectCount = 0;
    let totalBytes = 0;
    let continuationToken = null;
    let pages = 0;

    while (true) {
      const qs = new URLSearchParams({ "list-type": "2", "max-keys": "1000" });
      if (prefix) qs.set("prefix", prefix);
      if (continuationToken) qs.set("continuation-token", continuationToken);
      const res = await this.signedFetch("GET", `/${bucket}?${qs.toString()}`);
      if (!res.ok) {
        throw new Error(`ListObjectsV2 failed on '${bucket}/${prefix}': HTTP ${res.status}`);
      }
      pages += 1;

      const sizeMatches = res.text.matchAll(/<Size>(\d+)<\/Size>/g);
      for (const m of sizeMatches) {
        objectCount += 1;
        totalBytes += Number(m[1]);
      }

      const truncatedMatch = res.text.match(/<IsTruncated>(true|false)<\/IsTruncated>/);
      const isTruncated = truncatedMatch && truncatedMatch[1] === "true";
      if (!isTruncated) break;
      const tokenMatch = res.text.match(/<NextContinuationToken>([^<]+)<\/NextContinuationToken>/);
      if (!tokenMatch) break;
      continuationToken = tokenMatch[1]
        .replaceAll("&amp;", "&")
        .replaceAll("&lt;", "<")
        .replaceAll("&gt;", ">")
        .replaceAll("&quot;", '"')
        .replaceAll("&apos;", "'");
    }

    return { bucket, prefix, objectCount, totalBytes, listPages: pages };
  }
}
