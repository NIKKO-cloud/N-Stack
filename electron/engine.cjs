const { spawn } = require('node:child_process');
const path = require('node:path');

const MAX_HEADER = 2 * 1024 * 1024;
const MAX_PIXELS = 20 * 1024 * 1024;

class FrameReader {
  constructor(receive) {
    this.receive = receive;
    this.prefix = Buffer.alloc(4);
    this.target = this.prefix;
    this.offset = 0;
    this.header = null;
  }

  push(chunk) {
    let from = 0;
    while (from < chunk.length) {
      const count = Math.min(this.target.length - this.offset, chunk.length - from);
      chunk.copy(this.target, this.offset, from, from + count);
      this.offset += count;
      from += count;
      if (this.offset === this.target.length) this.advance();
    }
  }

  advance() {
    this.offset = 0;
    if (this.target === this.prefix) {
      const length = this.prefix.readUInt32BE();
      if (!length || length > MAX_HEADER) throw new Error('Invalid engine frame header.');
      this.target = Buffer.allocUnsafe(length);
    } else if (this.header === null) {
      this.header = JSON.parse(this.target.toString('utf8'));
      const length = this.header.byteLength;
      if (!Number.isInteger(length) || length < 0 || length > MAX_PIXELS * 4) {
        throw new Error('Invalid engine frame size.');
      }
      if (length) this.target = Buffer.allocUnsafeSlow(length);
      else this.finish();
    } else {
      this.finish(this.target);
    }
  }

  finish(bytes) {
    const header = this.header;
    this.header = null;
    this.target = this.prefix;
    this.receive(header, bytes);
  }
}

class NativeEngine {
  constructor(executable, env = process.env) {
    this.pending = new Map();
    this.nextID = 0;
    this.ended = false;
    const child = spawn(executable, [], {
      cwd: path.dirname(executable),
      env,
      stdio: ['pipe', 'pipe', 'pipe']
    });
    this.child = child;
    this.closed = new Promise(resolve => child.once('close', resolve));

    let log = '';
    child.stderr.setEncoding('utf8').on('data', part => {
      log = (log + part).slice(-4000);
      if (process.env.BURST_PHOTO_ENGINE_LOG === '1') process.stderr.write(part);
    });
    const reader = new FrameReader((header, bytes) => {
      const item = this.pending.get(header.id);
      if (!item) return;
      if (header.event === 'progress') {
        item.progress?.(header.result);
      } else {
        this.pending.delete(header.id);
        if (header.error) item.reject(Object.assign(new Error(header.error), { code: header.errorCode }));
        else item.resolve(bytes ? { ...header.result, rgba: new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.length) } : header.result);
      }
    });
    child.stdout.on('data', chunk => {
      if (this.ended) return;
      try {
        reader.push(chunk);
      } catch (error) {
        this.fail(error);
        child.kill();
      }
    });
    child.once('error', error => this.fail(error));
    child.stdin.once('error', error => this.fail(error));
    child.once('close', (code, signal) => {
      if (code !== 0 && log) console.error(log);
      this.fail(new Error('The RAW engine stopped' + (signal ? ' (' + signal + ')' : '') + '. Open the DNGs again or retry the burst.'));
    });
  }

  fail(error) {
    this.ended = true;
    for (const item of this.pending.values()) item.reject(error);
    this.pending.clear();
  }

  run(op, fields = {}, progress) {
    if (this.ended || this.child.stdin.writableEnded) return Promise.reject(new Error('The RAW engine is closed.'));
    const id = ++this.nextID;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject, progress });
      this.child.stdin.write(JSON.stringify({ ...fields, id, op }) + '\n', error => {
        if (!error) return;
        this.pending.delete(id);
        reject(error);
      });
    });
  }

  async close() {
    this.child.stdin.end();
    const timeout = setTimeout(() => this.child.kill('SIGTERM'), 2500);
    timeout.unref();
    await this.closed;
    clearTimeout(timeout);
  }
}

module.exports = { NativeEngine, FrameReader };
