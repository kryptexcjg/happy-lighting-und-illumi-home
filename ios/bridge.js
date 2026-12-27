// Stellt der Web-Oberfläche navigator.bluetooth bereit und leitet alles an Main.swift weiter.
{
const call = async (op, args = {}) => {
  try { return await webkit.messageHandlers.ble.postMessage({ op, ...args }); }
  catch (e) {
    const m = String(e?.message ?? e);
    throw m.includes('NotFoundError') ? new DOMException('Auswahl abgebrochen', 'NotFoundError') : new Error(m);
  }
};
const devices = new Map();
class Device extends EventTarget {
  constructor({ id, name }) {
    super();
    this.id = id; this.name = name;
    let table = {};
    const gatt = this.gatt = {
      connected: false,
      async connect() { table = {}; await call('connect', { id }); gatt.connected = true; return gatt; },
      disconnect() { call('disconnect', { id }).catch(() => {}); },
      async load() { if (!Object.keys(table).length) table = await call('discover', { id }); return table; },
      async getPrimaryServices() { return Object.keys(await gatt.load()).map(uuid => ({ uuid })); },
      async getPrimaryService(svc) {
        const chars = (await gatt.load())[svc];
        if (!chars) throw new Error('Dienst fehlt');
        return { uuid: svc, async getCharacteristic(chr) {
          const p = chars[chr];
          if (!p) throw new Error('Merkmal fehlt');
          const write = response => data => call('write', { id, svc, chr, response, data: [...data] });
          return { uuid: chr, properties: p, writeValueWithResponse: write(true), writeValueWithoutResponse: write(false), writeValue: write(!!p.write) };
        } };
      }
    };
  }
  forget() { return call('forget', { id: this.id }); }
}
const wrap = d => { if (!devices.has(d.id)) devices.set(d.id, new Device(d)); return devices.get(d.id); };
window.bleLost = id => {
  const d = devices.get(id);
  if (d?.gatt.connected) { d.gatt.connected = false; d.dispatchEvent(new Event('gattserverdisconnected')); }
};
Object.defineProperty(navigator, 'bluetooth', { value: {
  native: true,
  getDevices: async () => (await call('known')).map(wrap),
  requestDevice: async o => wrap(await call('request', {
    any: !!o.acceptAllDevices,
    names: (o.filters || []).map(f => f.namePrefix).filter(Boolean),
    services: (o.filters || []).flatMap(f => f.services || [])
  }))
} });
Object.defineProperty(navigator, 'clipboard', { value: { writeText: text => call('copy', { text }) } });
}
