(() => {
  'use strict';

  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.bleBridge;
  if (!handler) return;

  let reqSeq = 0;
  const pending = new Map();
  const devices = new Map();

  function makeDOMError(message, name) {
    try {
      return new DOMException(message || name, name || 'NetworkError');
    } catch (_) {
      const err = new Error(message || name || 'Bluetooth error');
      err.name = name || 'NetworkError';
      return err;
    }
  }

  function normalizeUUID(u) {
    if (typeof u === 'number') {
      return ('0000' + u.toString(16).padStart(4, '0') + '-0000-1000-8000-00805f9b34fb').toLowerCase();
    }
    const s = String(u || '').trim().toLowerCase();
    if (/^[0-9a-f]{4}$/.test(s)) return `0000${s}-0000-1000-8000-00805f9b34fb`;
    if (/^[0-9a-f]{8}$/.test(s)) return `${s}-0000-1000-8000-00805f9b34fb`;
    return s;
  }

  function bytesToBase64(bufferSource) {
    let u8;
    if (bufferSource instanceof Uint8Array) {
      u8 = bufferSource;
    } else if (ArrayBuffer.isView(bufferSource)) {
      u8 = new Uint8Array(bufferSource.buffer, bufferSource.byteOffset, bufferSource.byteLength);
    } else if (bufferSource instanceof ArrayBuffer) {
      u8 = new Uint8Array(bufferSource);
    } else if (Array.isArray(bufferSource)) {
      u8 = Uint8Array.from(bufferSource);
    } else {
      throw makeDOMError('Invalid BufferSource', 'TypeError');
    }
    let bin = '';
    for (let i = 0; i < u8.length; i++) bin += String.fromCharCode(u8[i]);
    return btoa(bin);
  }

  function base64ToDataView(b64) {
    const bin = atob(b64 || '');
    const u8 = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i);
    return new DataView(u8.buffer, u8.byteOffset, u8.byteLength);
  }

  function sendNative(cmd, params) {
    const reqId = ++reqSeq;
    return new Promise((resolve, reject) => {
      pending.set(reqId, { resolve, reject });
      try {
        handler.postMessage(Object.assign({ reqId, cmd }, params || {}));
      } catch (err) {
        pending.delete(reqId);
        reject(err);
      }
    });
  }

  class MiniEventTarget {
    constructor() {
      this._listeners = new Map();
    }
    addEventListener(type, fn) {
      if (typeof fn !== 'function') return;
      let set = this._listeners.get(type);
      if (!set) {
        set = new Set();
        this._listeners.set(type, set);
      }
      set.add(fn);
    }
    removeEventListener(type, fn) {
      const set = this._listeners.get(type);
      if (set) set.delete(fn);
    }
    dispatchEvent(event) {
      const set = this._listeners.get(event.type);
      if (!set) return true;
      for (const fn of Array.from(set)) {
        try {
          fn.call(this, event);
        } catch (err) {
          setTimeout(() => { throw err; }, 0);
        }
      }
      return true;
    }
  }

  class NativeBluetoothCharacteristic extends MiniEventTarget {
    constructor(service, uuid, props) {
      super();
      this.service = service;
      this.uuid = normalizeUUID(uuid);
      this.value = null;
      this.properties = Object.freeze({
        broadcast: false,
        read: Boolean(props && props.read),
        writeWithoutResponse: Boolean(props && props.writeWithoutResponse),
        write: Boolean(props && props.write),
        notify: Boolean(props && props.notify),
        indicate: Boolean(props && props.indicate),
        authenticatedSignedWrites: false,
        reliableWrite: false,
        writableAuxiliaries: false
      });
    }

    async readValue() {
      if (!this.service.device.gatt.connected) {
        throw makeDOMError('GATT Server is disconnected.', 'NetworkError');
      }
      const res = await sendNative('readValue', {
        deviceId: this.service.device.id,
        serviceUUID: this.service.uuid,
        charUUID: this.uuid
      });
      const dv = base64ToDataView(res && res.valueBase64 ? res.valueBase64 : '');
      this.value = dv;
      return dv;
    }

    async writeValueWithResponse(bufferSource) {
      if (!this.service.device.gatt.connected) {
        throw makeDOMError('GATT Server is disconnected.', 'NetworkError');
      }
      await sendNative('writeValue', {
        deviceId: this.service.device.id,
        serviceUUID: this.service.uuid,
        charUUID: this.uuid,
        valueBase64: bytesToBase64(bufferSource),
        withResponse: true
      });
    }

    async writeValueWithoutResponse(bufferSource) {
      if (!this.service.device.gatt.connected) {
        throw makeDOMError('GATT Server is disconnected.', 'NetworkError');
      }
      await sendNative('writeValue', {
        deviceId: this.service.device.id,
        serviceUUID: this.service.uuid,
        charUUID: this.uuid,
        valueBase64: bytesToBase64(bufferSource),
        withResponse: false
      });
    }

    async writeValue(bufferSource) {
      if (this.properties.write) {
        return this.writeValueWithResponse(bufferSource);
      }
      return this.writeValueWithoutResponse(bufferSource);
    }

    async startNotifications() {
      if (!this.service.device.gatt.connected) {
        throw makeDOMError('GATT Server is disconnected.', 'NetworkError');
      }
      await sendNative('startNotifications', {
        deviceId: this.service.device.id,
        serviceUUID: this.service.uuid,
        charUUID: this.uuid
      });
      return this;
    }

    async stopNotifications() {
      if (!this.service.device.gatt.connected) return this;
      await sendNative('stopNotifications', {
        deviceId: this.service.device.id,
        serviceUUID: this.service.uuid,
        charUUID: this.uuid
      });
      return this;
    }
  }

  class NativeBluetoothService {
    constructor(device, uuid) {
      this.device = device;
      this.uuid = normalizeUUID(uuid);
      this.isPrimary = true;
      this._chars = new Map();
    }

    _upsertCharacteristic(uuid, props) {
      const norm = normalizeUUID(uuid);
      let ch = this._chars.get(norm);
      if (!ch) {
        ch = new NativeBluetoothCharacteristic(this, norm, props);
        this._chars.set(norm, ch);
      }
      return ch;
    }

    async getCharacteristics(characteristicUUID) {
      if (!this.device.gatt.connected) {
        throw makeDOMError('GATT Server is disconnected.', 'NetworkError');
      }
      const res = await sendNative('getCharacteristics', {
        deviceId: this.device.id,
        serviceUUID: this.uuid
      });
      const list = Array.isArray(res && res.characteristics) ? res.characteristics : [];
      const mapped = list.map(item => this._upsertCharacteristic(item.uuid, item.properties));
      if (characteristicUUID) {
        const target = normalizeUUID(characteristicUUID);
        const filtered = mapped.filter(c => c.uuid === target);
        if (!filtered.length) throw makeDOMError('No Characteristics matching UUID ' + target, 'NotFoundError');
        return filtered;
      }
      return mapped;
    }

    async getCharacteristic(characteristicUUID) {
      const list = await this.getCharacteristics(characteristicUUID);
      return list[0];
    }
  }

  class NativeBluetoothGATTServer {
    constructor(device) {
      this.device = device;
      this.connected = false;
      this._services = new Map();
    }

    async connect() {
      if (this.connected) return this;
      await sendNative('connect', { deviceId: this.device.id });
      this.connected = true;
      return this;
    }

    disconnect() {
      const wasConnected = this.connected;
      this.connected = false;
      this._services.clear();
      sendNative('disconnect', { deviceId: this.device.id }).catch(() => {});
      if (wasConnected) {
        this.device.dispatchEvent({ type: 'gattserverdisconnected', target: this.device, currentTarget: this.device });
      }
    }

    async getPrimaryService(serviceUUID) {
      if (!this.connected) {
        throw makeDOMError('GATT Server is disconnected.', 'NetworkError');
      }
      const norm = normalizeUUID(serviceUUID);
      await sendNative('getPrimaryService', {
        deviceId: this.device.id,
        serviceUUID: norm
      });
      let svc = this._services.get(norm);
      if (!svc) {
        svc = new NativeBluetoothService(this.device, norm);
        this._services.set(norm, svc);
      }
      return svc;
    }
  }

  class NativeBluetoothDevice extends MiniEventTarget {
    constructor(id, name) {
      super();
      this.id = String(id);
      this.name = name || null;
      this.gatt = new NativeBluetoothGATTServer(this);
    }
  }

  const nativeBluetooth = {
    async getAvailability() {
      try {
        const res = await sendNative('getAvailability', {});
        return Boolean(res && res.available);
      } catch (_) {
        return true;
      }
    },

    async requestDevice(options) {
      if (!options || (!Array.isArray(options.filters) && !options.acceptAllDevices)) {
        throw new TypeError('Failed to execute requestDevice: filters or acceptAllDevices required.');
      }
      const normFilters = Array.isArray(options.filters)
        ? options.filters.map(f => ({
            name: typeof f.name === 'string' ? f.name : undefined,
            namePrefix: typeof f.namePrefix === 'string' ? f.namePrefix : undefined,
            services: Array.isArray(f.services) ? f.services.map(normalizeUUID) : undefined
          }))
        : [];
      const normOptional = Array.isArray(options.optionalServices)
        ? options.optionalServices.map(normalizeUUID)
        : [];

      const res = await sendNative('requestDevice', {
        filters: normFilters,
        acceptAllDevices: Boolean(options.acceptAllDevices),
        optionalServices: normOptional
      });

      let dev = devices.get(res.id);
      if (!dev) {
        dev = new NativeBluetoothDevice(res.id, res.name);
        devices.set(res.id, dev);
      } else if (res.name) {
        dev.name = res.name;
      }
      return dev;
    }
  };

  window.__bleBridgeCallback = {
    resolve(reqId, payload) {
      const entry = pending.get(reqId);
      if (!entry) return;
      pending.delete(reqId);
      entry.resolve(payload || {});
    },
    reject(reqId, message, errorName) {
      const entry = pending.get(reqId);
      if (!entry) return;
      pending.delete(reqId);
      entry.reject(makeDOMError(message, errorName || 'NetworkError'));
    },
    onDisconnected(deviceId) {
      const dev = devices.get(String(deviceId));
      if (!dev) return;
      const wasConnected = dev.gatt.connected;
      dev.gatt.connected = false;
      dev.gatt._services.clear();
      if (wasConnected) {
        dev.dispatchEvent({ type: 'gattserverdisconnected', target: dev, currentTarget: dev });
      }
    },
    onCharacteristicValueChanged(deviceId, serviceUUID, charUUID, valueBase64) {
      const dev = devices.get(String(deviceId));
      if (!dev || !dev.gatt.connected) return;
      const svc = dev.gatt._services.get(normalizeUUID(serviceUUID));
      if (!svc) return;
      const ch = svc._chars.get(normalizeUUID(charUUID));
      if (!ch) return;
      const dv = base64ToDataView(valueBase64 || '');
      ch.value = dv;
      ch.dispatchEvent({ type: 'characteristicvaluechanged', target: ch, currentTarget: ch });
    }
  };

  try {
    Object.defineProperty(navigator, 'bluetooth', {
      value: nativeBluetooth,
      configurable: true,
      enumerable: true
    });
  } catch (_) {
    navigator.bluetooth = nativeBluetooth;
  }

  // Native clipboard bridge for file:// WKWebView on iOS 13–15
  const nativeClipboardWrite = async (text) => {
    await sendNative('copyText', { text: String(text ?? '') });
  };
  try {
    if (!navigator.clipboard) {
      Object.defineProperty(navigator, 'clipboard', {
        value: { writeText: nativeClipboardWrite },
        configurable: true
      });
    } else {
      navigator.clipboard.writeText = nativeClipboardWrite;
    }
  } catch (_) {}
})();
