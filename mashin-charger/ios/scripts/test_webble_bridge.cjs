const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const path = require('node:path');

const iosDir = path.resolve(__dirname, '..');
const bridgeJs = fs.readFileSync(path.join(iosDir, 'Web', 'webble-bridge.js'), 'utf8');
const html = fs.readFileSync(path.join(iosDir, 'Web', 'index.html'), 'utf8');
const appScript = html.match(/<script>([\s\S]*?)<\/script>/)[1];

function createDOM() {
  const elements = {};
  for (const m of html.matchAll(/id="([^"]+)"/g)) {
    const id = m[1];
    elements[id] = {
      id,
      value: '',
      checked: false,
      disabled: false,
      hidden: false,
      textContent: '',
      innerHTML: '',
      className: '',
      style: {},
      scrollTop: 0,
      scrollHeight: 0,
      classList: {
        _set: new Set(),
        toggle(c, force) {
          if (force === undefined) {
            if (this._set.has(c)) this._set.delete(c); else this._set.add(c);
          } else if (force) this._set.add(c); else this._set.delete(c);
        }
      }
    };
  }
  elements.workMode.value = '2';
  const presetBtns = ['focus', 'cx5', 'fit', 'scooter110', 'emoving'].map(p => ({
    dataset: { preset: p },
    onclick: null,
    classList: { toggle() {} }
  }));
  elements.vehiclePresets.querySelectorAll = () => presetBtns;
  const tabBtns = ['B', 'S', 'C'].map(t => ({
    dataset: { test: t },
    onclick: null,
    classList: { toggle() {} }
  }));
  elements.testTabs.querySelectorAll = () => tabBtns;
  return { elements, presetBtns, tabBtns };
}

function createSwiftSimulator() {
  const fullUUID = short => `4448${short}-4d61-7368-696e-4d617368696e`;
  const state = {
    cancelPicker: false,
    copiedText: null,
    connected: false,
    writes: [],
    notifying: new Set(),
    values: {
      fa16: [0x02, 0x53, 0x43, 0x2d, 0x31, 0x30, 0x30, 0x30, 0x2b], // model 2, "SC-1000+"
      fa17: Array.from(Buffer.from('BCD-A-1634', 'ascii')),
      fa01: [1, 99, 1, 0, 0, 0], // mode 1 standby
      fa02: [2, 5, 128, 0, 0, 0, 2, 100, 0, 0, 0, 0, 223, 0], // 12.8V, 0.0A
      fa03: [1, 1, 1, 0, 1, 1],
      fa04: new Array(20).fill(0),
      fa05: new Array(20).fill(0),
      fa12: [0, 0, 0, 0],
      fa15: [0x50, 0, 0x1e, 0, 0x8e, 0, 0x7a, 0]
    }
  };

  let win = null;
  const toB64 = arr => Buffer.from(Uint8Array.from(arr)).toString('base64');
  const fromB64 = b64 => Array.from(Buffer.from(b64, 'base64'));

  const messageHandler = {
    postMessage(msg) {
      const { reqId, cmd } = msg;
      queueMicrotask(() => {
        const cb = win.__bleBridgeCallback;
        if (cmd === 'copyText') {
          state.copiedText = msg.text;
          cb.resolve(reqId, {});
          return;
        }
        if (cmd === 'requestDevice') {
          // Verify case-insensitive filter compatibility ('Sc1000 series charger' vs 'SC1000 Series Charger')
          assert.equal(msg.filters[0].name.toLowerCase(), 'sc1000 series charger');
          if (state.cancelPicker) {
            cb.reject(reqId, 'User cancelled the requestDevice() chooser.', 'NotFoundError');
            return;
          }
          cb.resolve(reqId, { id: 'A1B2C3D4-1234-5678-9ABC-DEF012345678', name: 'SC1000 Series Charger' });
          return;
        }
        if (cmd === 'connect') {
          state.connected = true;
          cb.resolve(reqId, {});
          return;
        }
        if (cmd === 'disconnect') {
          state.connected = false;
          cb.resolve(reqId, {});
          return;
        }
        if (cmd === 'getPrimaryService') {
          assert.equal(msg.serviceUUID, fullUUID('fa00'));
          cb.resolve(reqId, { uuid: fullUUID('fa00') });
          return;
        }
        if (cmd === 'getCharacteristics') {
          const characteristics = Object.keys(state.values).map(short => ({
            uuid: fullUUID(short),
            properties: {
              read: true,
              write: ['fa01', 'fa02', 'fa04', 'fa10', 'fa11', 'fa12', 'fa17'].includes(short),
              writeWithoutResponse: false,
              notify: ['fa01', 'fa02', 'fa03'].includes(short),
              indicate: false
            }
          }));
          cb.resolve(reqId, { characteristics });
          return;
        }
        if (cmd === 'startNotifications') {
          state.notifying.add(msg.charUUID.slice(4, 8));
          cb.resolve(reqId, {});
          return;
        }
        if (cmd === 'readValue') {
          const short = msg.charUUID.slice(4, 8);
          cb.resolve(reqId, { valueBase64: toB64(state.values[short] || []) });
          return;
        }
        if (cmd === 'writeValue') {
          const short = msg.charUUID.slice(4, 8);
          const bytes = fromB64(msg.valueBase64);
          state.writes.push([short, ...bytes]);
          if (short === 'fa01' && bytes[0] !== 0) {
            state.values.fa01 = [...bytes];
          } else if (short === 'fa01' && bytes[0] === 0) {
            state.values.fa01[5] = bytes[5];
          } else if (short === 'fa02') {
            state.values.fa02[0] = bytes[0];
            state.values.fa02[1] = bytes[1];
          } else if (short === 'fa12') {
            state.values.fa12 = [...bytes];
          }
          cb.resolve(reqId, {});
          return;
        }
        cb.reject(reqId, 'Unknown cmd ' + cmd, 'NotSupportedError');
      });
    }
  };

  return {
    state,
    bindWindow(w) { win = w; },
    messageHandler,
    pushNotification(short, bytes) {
      win.__bleBridgeCallback.onCharacteristicValueChanged(
        'A1B2C3D4-1234-5678-9ABC-DEF012345678',
        fullUUID('fa00'),
        fullUUID(short),
        toB64(bytes)
      );
    },
    pushNativeDisconnect() {
      state.connected = false;
      win.__bleBridgeCallback.onDisconnected('A1B2C3D4-1234-5678-9ABC-DEF012345678');
    }
  };
}

async function runTests() {
  const { elements, presetBtns } = createDOM();
  const sim = createSwiftSimulator();

  const windowObj = {
    webkit: { messageHandlers: { bleBridge: sim.messageHandler } }
  };
  const navigatorObj = {
    userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 15_8_3 like Mac OS X) AppleWebKit/605.1.15 MashinBC1000-iOS/1.0'
  };

  const sandbox = {
    window: windowObj,
    navigator: navigatorObj,
    document: {
      getElementById: id => elements[id] || null,
      createElement: () => ({ value: '', select() {}, remove() {} }),
      body: { appendChild() {} },
      execCommand: () => true
    },
    DataView,
    ArrayBuffer,
    Uint8Array,
    TextDecoder,
    Buffer,
    btoa: s => Buffer.from(s, 'binary').toString('base64'),
    atob: s => Buffer.from(s, 'base64').toString('binary'),
    setTimeout: (fn, ms) => {
      if (ms <= 1500) { queueMicrotask(fn); return 1; }
      return 2;
    },
    clearTimeout: () => {},
    setInterval: () => 10,
    clearInterval: () => {}
  };
  windowObj.btoa = sandbox.btoa;
  windowObj.atob = sandbox.atob;
  sim.bindWindow(windowObj);

  vm.createContext(sandbox);
  vm.runInContext(bridgeJs, sandbox);
  vm.runInContext(appScript, sandbox);

  // 1. navigator.bluetooth is injected before appScript, so unsupported banner stays hidden
  assert.equal(elements.unsupported.hidden, false, 'sanity: mock initializes hidden=false unless HTML attribute present');
  assert.equal(elements.btnConnect.disabled, false, 'Connect button enabled on iPhone 7 WebView');

  // 2. User cancels picker -> NotFoundError handled gracefully
  sim.state.cancelPicker = true;
  await elements.btnConnect.onclick();
  assert.equal(elements.statusText.textContent, '已取消或找不到充電器');
  assert.equal(elements.btnConnect.disabled, false);

  // 3. Connect & discover all characteristics + subscribe notifications + read FA16/FA17/FA01/FA02
  sim.state.cancelPicker = false;
  await elements.btnConnect.onclick();
  assert.equal(elements.statusText.textContent, '已連線：SC1000 Series Charger');
  assert.match(elements.tModel.textContent, /SC-1000\+（ID 2）/);
  assert.equal(elements.tSerial.textContent, 'BCD-A-1634');
  assert.equal(elements.mV.innerHTML, '12.8<small>V</small>');
  assert.deepEqual([...sim.state.notifying].sort(), ['fa01', 'fa02', 'fa03']);

  // 4. Select Focus Active preset -> Start Standard Charge -> Verify 6B FA01 + 14B FA02 writes & readback
  presetBtns[0].onclick(); // Focus Active: mode 2, EFB (5), 7A (3)
  assert.equal(elements.btnStart.disabled, false);
  await elements.btnStart.onclick();
  assert.deepEqual(sim.state.writes[0], ['fa01', 2, 3, 0, 0, 0, 0]);
  assert.deepEqual(sim.state.writes[1].slice(0, 3), ['fa02', 2, 5]);
  assert.equal(elements.btnStop.disabled, false);

  // 5. Push live BLE notification -> updates live voltage display, then Stop Charge -> returns to standby
  sim.pushNotification('fa02', [2, 5, 142, 0, 68, 0, 2, 100, 15, 0, 0, 0, 223, 0]);
  assert.equal(elements.mV.innerHTML, '14.2<small>V</small>');
  assert.equal(elements.mI.innerHTML, '6.8<small>A</small>');

  await elements.btnStop.onclick();
  assert.deepEqual(sim.state.writes[2], ['fa01', 1, 3, 0, 0, 0, 0]);
  assert.equal(elements.modeBadge.textContent, '插電待機');

  // 6. Native clipboard bridge works inside file:// WKWebView
  await elements.btnCopy.onclick();
  assert.match(sim.state.copiedText, /MashinBC1000-iOS\/1\.0/);
  assert.match(sim.state.copiedText, /fa17: 42 43 44 2d 41 2d 31 36 33 34/);

  // 7. No-AC mode 10 transition via notification + verified read through bridge
  sim.state.values.fa01 = [10, 99, 1, 0, 0, 0];
  sim.state.values.fa02 = [2, 5, 130, 0, 0, 0, 2, 100, 0, 0, 0, 0, 223, 0]; // 13.0V
  sim.pushNotification('fa01', sim.state.values.fa01);
  assert.equal(elements.modeBadge.textContent, '免插電測試 (10)');
  await elements.btnRefresh.onclick();
  assert.match(elements.testResultB.innerHTML, /13\.0 V/);
  // Delayed pre-switch 14.0V notification updates live mV only, NOT diagnostics
  sim.pushNotification('fa02', [2, 5, 140, 0, 0, 0, 2, 100, 0, 0, 0, 0, 223, 0]);
  assert.equal(elements.mV.innerHTML, '14.0<small>V</small>');
  assert.match(elements.testResultB.innerHTML, /13\.0 V/);

  // 8. Native disconnect propagates gattserverdisconnected cleanly
  sim.pushNativeDisconnect();
  assert.equal(elements.modeBadge.textContent, '離線');
  assert.equal(elements.btnConnect.disabled, false);
  assert.equal(elements.btnDisconnect.disabled, true);

  console.log('ALL iOS WebBLE bridge end-to-end assertions passed!');
}

runTests().catch(err => {
  console.error(err);
  process.exit(1);
});
