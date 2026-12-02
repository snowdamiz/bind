import http from 'node:http';

// Use our own direct HTTP agent, not fetch's global dispatcher, the global HTTP
// agent, or ambient proxy settings (including Node's opt-in env proxy mode).
// Only the literal IPv4 loopback HTTP URLs published by the gate are accepted.
// This is transport selection, not authorization to start Docker or write S3.
const directAgent = new http.Agent({ keepAlive: false, proxyEnv: {} });

export async function loopbackHttpRequest(url, { method = 'GET', headers = {}, signal, body } = {}) {
  const parsed = new URL(url);
  if (parsed.protocol !== 'http:' || parsed.hostname !== '127.0.0.1' ||
      !parsed.port || parsed.username || parsed.password) {
    throw new Error('Disposable HTTP requests require an explicit IPv4 loopback HTTP endpoint.');
  }
  const requestHeaders = { ...headers };
  if (body !== undefined) requestHeaders['Content-Length'] = Buffer.byteLength(body);
  return new Promise((resolve, reject) => {
    const req = http.request(parsed, { method, headers: requestHeaders, signal, agent: directAgent }, (res) => {
      // Never follow redirects (same contract as fetch with redirect: error).
      if (res.statusCode >= 300 && res.statusCode < 400) {
        res.destroy();
        reject(new Error(`Unexpected redirect from disposable HTTP endpoint (HTTP ${res.statusCode}).`));
        return;
      }
      resolve({
        status: res.statusCode,
        ok: res.statusCode >= 200 && res.statusCode < 300,
        headers: res.headers,
        body: res,
        async text() {
          const chunks = [];
          for await (const chunk of res) chunks.push(Buffer.from(chunk));
          return Buffer.concat(chunks).toString('utf8');
        },
      });
    });
    req.on('error', reject);
    req.end(body);
  });
}
