// Browser globals that the UI's modules read when they load.
const storage = new Map();
globalThis.location = new URL("http://127.0.0.1/?token=test");
globalThis.localStorage = {
  getItem: (key) => storage.get(key) ?? null,
  setItem: (key, value) => void storage.set(key, String(value)),
  removeItem: (key) => void storage.delete(key),
};
globalThis.sessionStorage = globalThis.localStorage;
globalThis.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
globalThis.requestAnimationFrame = (callback) => setTimeout(callback, 0);
globalThis.cancelAnimationFrame = (id) => clearTimeout(id);
const setInterval = globalThis.setInterval;
globalThis.setInterval = (...args) => setInterval(...args).unref();
