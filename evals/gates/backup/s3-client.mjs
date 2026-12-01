import crypto from 'node:crypto';
import { loopbackHttpRequest } from './loopback-http.mjs';

function sha256Hex(data) {
  return crypto.createHash('sha256').update(data).digest('hex');
}

function hmac(key, data) {
  return crypto.createHmac('sha256', key).update(data).digest();
}

function encodeRfc3986(str) {
  return encodeURIComponent(str).replace(
    /[!'()*]/g,
    (ch) => `%${ch.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

function canonicalUri(pathname) {
  return pathname
    .split('/')
    .map((segment) => encodeRfc3986(decodeURIComponent(segment)))
    .join('/');
}

function canonicalQueryString(searchParams) {
  const pairs = [];
  for (const [k, v] of searchParams.entries()) {
    pairs.push([encodeRfc3986(k), encodeRfc3986(v)]);
  }
  pairs.sort((a, b) => (a[0] === b[0] ? a[1].localeCompare(b[1]) : a[0].localeCompare(b[0])));
  return pairs.map(([k, v]) => `${k}=${v}`).join('&');
}

export async function signedS3Request({
  method,
  url,
  region,
  accessKeyId,
  secretAccessKey,
  body = '',
  localOnly = false,
}) {
  const parsed = new URL(url);
  const now = new Date();
  const amzDate = now.toISOString().replace(/[:-]|\.\d{3}/g, '');
  const dateStamp = amzDate.slice(0, 8);
  const payloadHash = sha256Hex(body);

  const canonicalHeaders = `host:${parsed.host}\nx-amz-content-sha256:${payloadHash}\nx-amz-date:${amzDate}\n`;
  const signedHeaders = 'host;x-amz-content-sha256;x-amz-date';

  const canonicalRequest = [
    method.toUpperCase(),
    canonicalUri(parsed.pathname),
    canonicalQueryString(parsed.searchParams),
    canonicalHeaders,
    signedHeaders,
    payloadHash,
  ].join('\n');

  const credentialScope = `${dateStamp}/${region}/s3/aws4_request`;
  const stringToSign = [
    'AWS4-HMAC-SHA256',
    amzDate,
    credentialScope,
    sha256Hex(canonicalRequest),
  ].join('\n');

  const kDate = hmac(`AWS4${secretAccessKey}`, dateStamp);
  const kRegion = hmac(kDate, region);
  const kService = hmac(kRegion, 's3');
  const kSigning = hmac(kService, 'aws4_request');
  const signature = crypto.createHmac('sha256', kSigning).update(stringToSign).digest('hex');

  const authorization = `AWS4-HMAC-SHA256 Credential=${accessKeyId}/${credentialScope}, SignedHeaders=${signedHeaders}, Signature=${signature}`;

  const request = localOnly ? loopbackHttpRequest : fetch;
  const response = await request(parsed, {
    method,
    redirect: 'error',
    signal: AbortSignal.timeout(60_000),
    headers: {
      'x-amz-date': amzDate,
      'x-amz-content-sha256': payloadHash,
      Authorization: authorization,
    },
    body: method === 'GET' || method === 'HEAD' ? undefined : body,
  });

  const text = await response.text();
  return { status: response.status, ok: response.ok, text, headers: response.headers };
}

export async function ensureBucket({
  endpoint,
  region,
  bucket,
  accessKeyId,
  secretAccessKey,
  maxAttempts = 15,
  localOnly = false,
}) {
  const url = `${endpoint.replace(/\/+$/, '')}/${bucket}`;
  let lastRes = null;
  for (let attempt = 1; attempt <= maxAttempts; attempt += 1) {
    const res = await signedS3Request({
      method: 'PUT',
      url,
      region,
      accessKeyId,
      secretAccessKey,
      localOnly,
    });
    lastRes = res;
    if (res.status === 200 || res.status === 204) {
      return { created: true, status: res.status };
    }
    if (res.status === 503 && attempt < maxAttempts) {
      await new Promise((r) => setTimeout(r, 400));
      continue;
    }
    break;
  }
  throw new Error(
    `Failed to ensure S3 bucket "${bucket}" at ${url}: HTTP ${lastRes?.status} ${lastRes?.text}`,
  );
}

function decodeXmlEntities(str) {
  return str
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'");
}

export async function listPrefixStats({
  endpoint,
  region,
  bucket,
  prefix,
  accessKeyId,
  secretAccessKey,
  localOnly = false,
}) {
  const baseUrl = `${endpoint.replace(/\/+$/, '')}/${bucket}`;
  let continuationToken = null;
  const seenTokens = new Set();
  let objectCount = 0;
  let totalBytes = 0;
  let maxObjectBytes = 0;

  while (true) {
    const url = new URL(baseUrl);
    url.searchParams.set('list-type', '2');
    url.searchParams.set('prefix', prefix);
    if (continuationToken) {
      url.searchParams.set('continuation-token', continuationToken);
    }

    const res = await signedS3Request({
      method: 'GET',
      url: url.toString(),
      region,
      accessKeyId,
      secretAccessKey,
      localOnly,
    });
    if (!res.ok) {
      throw new Error(
        `Failed to list S3 objects for prefix "${prefix}": HTTP ${res.status} ${res.text}`,
      );
    }

    const contentsRegex = /<Contents>([\s\S]*?)<\/Contents>/g;
    let match;
    while ((match = contentsRegex.exec(res.text)) !== null) {
      const sizeMatch = /<Size>(\d+)<\/Size>/.exec(match[1]);
      if (!sizeMatch) throw new Error('S3 listing object missing Size.');
      const size = Number(sizeMatch[1]);
      if (!Number.isSafeInteger(size) || !Number.isSafeInteger(totalBytes + size)) {
        throw new Error('S3 listing byte count exceeds safe integer range.');
      }
      objectCount += 1;
      totalBytes += size;
      if (size > maxObjectBytes) maxObjectBytes = size;
    }

    const truncatedMatch = /<IsTruncated>(true|false)<\/IsTruncated>/i.exec(res.text);
    if (!truncatedMatch) throw new Error('S3 listing missing IsTruncated.');
    const isTruncated = truncatedMatch[1].toLowerCase() === 'true';
    if (!isTruncated) break;

    const tokenMatch = /<NextContinuationToken>([\s\S]*?)<\/NextContinuationToken>/.exec(res.text);
    if (!tokenMatch || !tokenMatch[1]) throw new Error('Truncated S3 listing missing continuation token.');
    continuationToken = decodeXmlEntities(tokenMatch[1]);
    if (seenTokens.has(continuationToken)) throw new Error('Repeated S3 listing continuation token.');
    seenTokens.add(continuationToken);
  }

  return { objectCount, totalBytes, maxObjectBytes };
}
