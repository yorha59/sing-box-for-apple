// USB transport only; no XCTest, WDA, screenshots or synthetic input.
const net = require('node:net');
const {utilities} = require('appium-ios-device');
const udid = process.env.SINGBOX_DEVICE_UDID;
if (!udid) throw new Error('Set SINGBOX_DEVICE_UDID');
const port = Number(process.env.SINGBOX_LOCAL_PORT || 18101);
const remotePort = Number(process.env.SINGBOX_DEVICE_PORT || 18101);
const sockets = new Set();
const server = net.createServer(async client => {
  sockets.add(client);
  client.on('error', () => {});
  client.on('close', () => sockets.delete(client));
  try {
    const remote = await utilities.connectPort(udid, remotePort);
    if (client.destroyed) { remote.destroy(); return; }
    sockets.add(remote);
    remote.on('error', () => client.destroy());
    remote.on('close', () => { sockets.delete(remote); client.destroy(); });
    client.on('close', () => remote.destroy());
    client.pipe(remote).pipe(client);
  } catch (_) { client.destroy(); }
});
server.listen(port, '127.0.0.1', () => process.stderr.write(`sing-box USB control forward on 127.0.0.1:${port}\n`));
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => {
  for (const socket of sockets) socket.destroy();
  server.close(() => process.exit(0));
});
