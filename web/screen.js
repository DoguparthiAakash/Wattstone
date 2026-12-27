// The graphical screen of the page: draws the framebuffer on a canvas and
// turns browser key and pointer events into Linux input events.
// Copyright the Wattstone authors. Apache License 2.0.
(function (root) {
'use strict';

// KeyboardEvent.code -> Linux key code (linux/input-event-codes.h).
const KEYS = {};
const row = (first, names) => names.split(' ').forEach((n, i) => { KEYS[n] = first + i; });
row(1, 'Escape Digit1 Digit2 Digit3 Digit4 Digit5 Digit6 Digit7 Digit8 Digit9 Digit0 Minus Equal Backspace Tab');
row(16, 'KeyQ KeyW KeyE KeyR KeyT KeyY KeyU KeyI KeyO KeyP BracketLeft BracketRight Enter ControlLeft');
row(30, 'KeyA KeyS KeyD KeyF KeyG KeyH KeyJ KeyK KeyL Semicolon Quote Backquote ShiftLeft Backslash');
row(44, 'KeyZ KeyX KeyC KeyV KeyB KeyN KeyM Comma Period Slash ShiftRight NumpadMultiply AltLeft Space CapsLock');
row(59, 'F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 NumLock ScrollLock');
row(71, 'Numpad7 Numpad8 Numpad9 NumpadSubtract Numpad4 Numpad5 Numpad6 NumpadAdd Numpad1 Numpad2 Numpad3 Numpad0 NumpadDecimal');
row(86, 'IntlBackslash F11 F12');
row(96, 'NumpadEnter ControlRight NumpadDivide PrintScreen AltRight');
row(102, 'Home ArrowUp PageUp ArrowLeft ArrowRight End ArrowDown PageDown Insert Delete');
Object.assign(KEYS, { MetaLeft: 125, MetaRight: 126, ContextMenu: 127 });

function attachScreen(canvas, send) {
  const context = canvas.getContext('2d');
  const held = new Set(), buttons = new Set();
  // `text` is what a serial console would receive, for before Linux drives the keyboard.
  const key = (code, down, text) => send({ type: 'key', code, down, text });
  const SERIAL = { Enter: '\r', Backspace: '\b', Tab: '\t', Escape: '\x1b', ArrowUp: '\x1b[A',
    ArrowDown: '\x1b[B', ArrowRight: '\x1b[C', ArrowLeft: '\x1b[D' };
  const serial = (e) => e.ctrlKey && /^[a-z]$/i.test(e.key)
    ? String.fromCharCode(e.key.toUpperCase().charCodeAt(0) - 64)
    : SERIAL[e.key] || (e.key.length === 1 ? e.key : '');
  const release = () => {
    for (const code of held) key(code, false);
    for (const n of buttons) send({ type: 'button', n, down: false });
    held.clear(); buttons.clear();
  };
  const move = (e) => {
    const box = canvas.getBoundingClientRect();
    send({ type: 'pointer', x: (e.clientX - box.left) / box.width, y: (e.clientY - box.top) / box.height });
  };
  const BUTTON = [0, 2, 1];                // browser left, middle, right
  canvas.addEventListener('keydown', (e) => {
    const code = KEYS[e.code];
    if (!code) return;
    e.preventDefault();
    held.add(code); key(code, true, serial(e));
  });
  canvas.addEventListener('keyup', (e) => {
    const code = KEYS[e.code];
    if (!code) return;
    e.preventDefault();
    held.delete(code); key(code, false);
  });
  canvas.addEventListener('blur', release);
  canvas.addEventListener('pointermove', move);
  canvas.addEventListener('pointerdown', (e) => {
    e.preventDefault(); canvas.focus({ preventScroll: true }); canvas.setPointerCapture(e.pointerId);
    const n = BUTTON[e.button];
    if (n === undefined) return;
    move(e); buttons.add(n); send({ type: 'button', n, down: true });
  });
  const up = (e) => {
    const n = BUTTON[e.button];
    if (n !== undefined && buttons.delete(n)) send({ type: 'button', n, down: false });
  };
  canvas.addEventListener('pointerup', up);
  canvas.addEventListener('pointercancel', release);
  canvas.addEventListener('contextmenu', (e) => e.preventDefault());
  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    if (e.deltaY) send({ type: 'wheel', clicks: e.deltaY < 0 ? 1 : -1 });
  }, { passive: false });
  return {
    draw(width, height, pixels) {
      if (canvas.width !== width) { canvas.width = width; canvas.height = height; }
      context.putImageData(new ImageData(new Uint8ClampedArray(pixels), width, height), 0, 0);
    },
    release,
  };
}

root.WattstoneScreen = { attachScreen, KEYS };
})(typeof self !== 'undefined' ? self : this);
