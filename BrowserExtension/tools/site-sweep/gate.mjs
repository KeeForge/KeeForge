// The sweep's network switch: an HTTP proxy on loopback that every browser connection goes through. `shut()` destroys
// all open tunnels and refuses new ones for the rest of its life. Each browser launch gets its own gate, so once a
// made-up login has been filled, nothing that browser does (beacons, service workers, unload handlers) leaves the Mac.
import { createServer, request } from 'node:http';
import { connect } from 'node:net';

export async function openGate() {
  const sockets = new Set();
  const track = socket => { sockets.add(socket); socket.once('close', () => sockets.delete(socket)); socket.on('error', () => {}); return socket; };
  const stats = { shut: false, refusedAfterShut: 0 };
  const server = createServer((incoming, response) => {
    if (stats.shut) { ++stats.refusedAfterShut; response.destroy(); return; }
    let url;
    try { url = new URL(incoming.url); } catch { response.writeHead(400).end(); return; }
    const upstream = request({ host: url.hostname, port: url.port || 80, path: url.pathname + url.search, method: incoming.method, headers: incoming.headers, agent: false }, reply => {
      response.writeHead(reply.statusCode, reply.headers); reply.pipe(response); reply.on('error', () => response.destroy());
    });
    upstream.on('socket', track); upstream.on('error', () => response.destroy());
    incoming.pipe(upstream);
  });
  server.on('connection', track);
  server.on('connect', (incoming, client, head) => {
    if (stats.shut) { ++stats.refusedAfterShut; client.destroy(); return; }
    const at = incoming.url.lastIndexOf(':'), host = incoming.url.slice(0, at).replace(/^\[|\]$/g, '');
    const upstream = track(connect({ host, port: Number(incoming.url.slice(at + 1)), autoSelectFamily: true }));
    client.on('error', () => upstream.destroy()); client.on('close', () => upstream.destroy());
    upstream.on('error', () => client.destroy()); upstream.on('close', () => client.destroy());
    upstream.on('connect', () => { client.write('HTTP/1.1 200 Connection Established\r\n\r\n'); if (head.length) upstream.write(head); upstream.pipe(client); client.pipe(upstream); });
  });
  server.on('clientError', (_, socket) => socket.destroy());
  await new Promise((done, fail) => { server.once('error', fail); server.listen(0, '127.0.0.1', done); });
  return {
    port: server.address().port, stats,
    shut() { stats.shut = true; for (const socket of sockets) socket.destroy(); },
    close() { this.shut(); server.close(); }
  };
}
