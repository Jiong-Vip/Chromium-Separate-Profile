'use strict';

const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');

const root = path.resolve(process.argv[2]);
const portPath = path.join(root, 'matrix-server.json');
const countPath = path.join(root, 'matrix-count.json');
let matrixRequests = 0;

function writeCount() {
  const tmp = countPath + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify({ matrixRequests }));
  fs.renameSync(tmp, countPath);
}

const page = `<!doctype html><meta charset="utf-8"><title>Chromium matrix</title>
<body><main id="matrix-page">browser matrix</main></body>`;
const server = http.createServer((request, response) => {
  const url = new URL(request.url, 'http://127.0.0.1');
  if (url.pathname === '/matrix.html') {
    // The main page is counted for the restore assertion. New-tab checks use
    // a query marker and must not look like an extra restored-page refresh.
    if (!url.searchParams.has('matrix-new-tab')) {
      matrixRequests++;
      writeCount();
    }
    response.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store' });
    response.end(page);
    return;
  }
  response.writeHead(404);
  response.end('not found');
});

server.listen(0, '127.0.0.1', () => {
  const address = server.address();
  fs.writeFileSync(portPath, JSON.stringify({ port: address.port, url: `http://127.0.0.1:${address.port}/matrix.html` }));
  writeCount();
});

function stop() {
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 2000).unref();
}
process.on('SIGTERM', stop);
process.on('SIGINT', stop);
