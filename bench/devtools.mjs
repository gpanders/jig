// Starts processes and controls headless Chromium for the web UI benchmarks.

/** The first group of `pattern` in the output of `stream`. */
export function lineFrom(stream, pattern) {
  return new Promise((resolve, reject) => {
    let text = "";
    stream.on("data", (chunk) => {
      text += chunk;
      const match = text.match(pattern);
      if (match) resolve(match[1]);
    });
    stream.on("end", () => reject(new Error(`no line matched ${pattern}: ${text}`)));
  });
}

export class Devtools {
  constructor(url) {
    this.socket = new WebSocket(url);
    this.nextId = 1;
    this.calls = new Map();
    this.socket.onmessage = (event) => {
      const message = JSON.parse(event.data);
      const call = this.calls.get(message.id);
      if (!call) return;
      this.calls.delete(message.id);
      if (message.error) call.reject(new Error(message.error.message));
      else call.resolve(message.result);
    };
  }

  open() {
    return new Promise((resolve, reject) => {
      this.socket.onopen = resolve;
      this.socket.onerror = reject;
    });
  }

  send(method, params = {}, sessionId) {
    const id = this.nextId++;
    this.socket.send(JSON.stringify({ id, method, params, sessionId }));
    return new Promise((resolve, reject) => this.calls.set(id, { resolve, reject }));
  }
}
