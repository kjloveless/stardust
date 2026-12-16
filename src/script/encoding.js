// JavaScriptCore supplies strings and typed arrays. Keep conversions local to
// the worker so binary data never passes through the text-only host protocol.
(() => {
  function atob(input) {
    if (arguments.length === 0) throw new TypeError('atob requires a value');
    let text = String(input).replace(/[\t\n\f\r ]/g, '');
    if (text.length % 4 === 0) text = text.replace(/==?$/, '');
    if (text.length % 4 === 1 || /[^A-Za-z0-9+/]/.test(text)) {
      const error = new Error('Invalid base64 input');
      error.name = 'InvalidCharacterError';
      throw error;
    }
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    let bits = 0, count = 0, result = '';
    for (const c of text) {
      bits = (bits << 6) | alphabet.indexOf(c);
      count += 6;
      if (count >= 8) {
        count -= 8;
        result += String.fromCharCode((bits >>> count) & 255);
      }
    }
    return result;
  }

  class TextEncoder {
    get encoding() { return 'utf-8'; }
    encode(source = '') {
      const text = String(source);
      const bytes = new Uint8Array(text.length * 3);
      const { written } = this.encodeInto(text, bytes);
      return bytes.slice(0, written);
    }
    encodeInto(source, destination) {
      if (!(destination instanceof Uint8Array)) throw new TypeError('Expected a Uint8Array');
      let read = 0, written = 0;
      for (const character of String(source)) {
        let cp = character.codePointAt(0);
        if (cp >= 0xd800 && cp <= 0xdfff) cp = 0xfffd;
        const length = cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
        if (written + length > destination.length) break;
        if (length === 1) destination[written++] = cp;
        else {
          const prefix = length === 2 ? 0xc0 : length === 3 ? 0xe0 : 0xf0;
          destination[written++] = prefix | (cp >> (6 * (length - 1)));
          for (let i = length - 2; i >= 0; --i)
            destination[written++] = 0x80 | ((cp >> (6 * i)) & 63);
        }
        read += character.length;
      }
      return { read, written };
    }
  }

  class TextDecoder {
    #pending = new Uint8Array();
    #start = true;
    constructor(label = 'utf-8', options) {
      if (!['utf-8', 'utf8', 'unicode-1-1-utf-8', 'unicode11utf8', 'unicode20utf8', 'x-unicode20utf8']
          .includes(String(label).trim().toLowerCase())) throw new RangeError('Only UTF-8 is supported');
      Object.defineProperties(this, {
        fatal: { value: Boolean(options?.fatal) },
        ignoreBOM: { value: Boolean(options?.ignoreBOM) }
      });
    }
    get encoding() { return 'utf-8'; }
    decode(input = new Uint8Array(), options) {
      if (!(input instanceof ArrayBuffer) && !ArrayBuffer.isView(input))
        throw new TypeError('Expected an ArrayBuffer or view');
      let bytes = input instanceof ArrayBuffer ? new Uint8Array(input) :
        new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
      if (this.#pending.length) {
        const joined = new Uint8Array(this.#pending.length + bytes.length);
        joined.set(this.#pending);
        joined.set(bytes, this.#pending.length);
        this.#pending = new Uint8Array();
        bytes = joined;
      }
      const stream = Boolean(options?.stream);
      let output = '';
      for (let i = 0; i < bytes.length;) {
        const start = i;
        const lead = bytes[i++];
        let remaining = lead < 0x80 ? 0 : lead < 0xc2 ? -1 :
          lead < 0xe0 ? 1 : lead < 0xf0 ? 2 : lead <= 0xf4 ? 3 : -1;
        let cp = remaining > 0 ? lead & (0x3f >> remaining) : lead;
        // Exclude overlong sequences, surrogate code points and values above U+10FFFF.
        let low = lead === 0xe0 ? 0xa0 : lead === 0xf0 ? 0x90 : 0x80;
        let high = lead === 0xed ? 0x9f : lead === 0xf4 ? 0x8f : 0xbf;
        while (remaining > 0 && i < bytes.length && bytes[i] >= low && bytes[i] <= high) {
          cp = (cp << 6) | (bytes[i++] & 63);
          --remaining;
          low = 0x80;
          high = 0xbf;
        }
        if (remaining > 0 && i === bytes.length && stream) {
          this.#pending = bytes.slice(start);
          break;
        }
        if (remaining !== 0) {
          if (this.fatal) {
            this.#start = true;
            throw new TypeError('Invalid UTF-8');
          }
          cp = 0xfffd;
        }
        if (!this.#start || this.ignoreBOM || cp !== 0xfeff) output += String.fromCodePoint(cp);
        this.#start = false;
      }
      if (!stream) this.#start = true;
      return output;
    }
  }

  const encoder = new TextEncoder();
  const decoder = new TextDecoder('utf-8', { ignoreBOM: true });
  const scalar = input => String(input).toWellFormed();
  function formDecode(input) {
    const bytes = encoder.encode(input.replace(/\+/g, ' '));
    let count = 0;
    for (let i = 0; i < bytes.length; i++) {
      if (bytes[i] === 37 && i + 2 < bytes.length) {
        const hex = String.fromCharCode(bytes[i + 1], bytes[i + 2]);
        if (/^[\da-f]{2}$/i.test(hex)) {
          bytes[count++] = parseInt(hex, 16);
          i += 2;
          continue;
        }
      }
      bytes[count++] = bytes[i];
    }
    return decoder.decode(bytes.subarray(0, count));
  }
  function formEncode(value) {
    return encodeURIComponent(value).replace(/%20/g, '+')
      .replace(/[!'()~]/g, c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
  }

  class URLSearchParams {
    #pairs = [];
    constructor(init = '') {
      if (init !== null && (typeof init === 'object' || typeof init === 'function')) {
        const iterable = init[Symbol.iterator] != null ? init : Object.entries(init);
        for (const pair of iterable) {
          if (pair == null || typeof pair === 'string' || !pair[Symbol.iterator])
            throw new TypeError('Expected a key/value pair');
          const values = [...pair];
          if (values.length !== 2) throw new TypeError('Expected two items');
          this.append(...values);
        }
      } else {
        const value = scalar(init);
        for (const field of (value.startsWith('?') ? value.slice(1) : value).split('&')) {
          if (!field) continue;
          const eq = field.indexOf('=');
          this.#pairs.push(eq < 0 ? [formDecode(field), ''] :
            [formDecode(field.slice(0, eq)), formDecode(field.slice(eq + 1))]);
        }
      }
    }
    get size() { return this.#pairs.length; }
    append(name, value) {
      if (arguments.length < 2) throw new TypeError('Missing parameter');
      this.#pairs.push([scalar(name), scalar(value)]);
    }
    delete(name, value) {
      if (!arguments.length) throw new TypeError('Missing name');
      const key = scalar(name);
      const match = value === undefined ? undefined : scalar(value);
      this.#pairs = this.#pairs.filter(([k, v]) => k !== key || (match !== undefined && v !== match));
    }
    get(name) {
      if (!arguments.length) throw new TypeError('Missing name');
      const key = scalar(name);
      return this.#pairs.find(([k]) => k === key)?.[1] ?? null;
    }
    getAll(name) {
      if (!arguments.length) throw new TypeError('Missing name');
      const key = scalar(name);
      return this.#pairs.filter(([k]) => k === key).map(([, v]) => v);
    }
    has(name, value) {
      if (!arguments.length) throw new TypeError('Missing name');
      const key = scalar(name);
      const match = value === undefined ? undefined : scalar(value);
      return this.#pairs.some(([k, v]) => k === key && (match === undefined || v === match));
    }
    set(name, value) {
      if (arguments.length < 2) throw new TypeError('Missing parameter');
      const key = scalar(name), replacement = scalar(value);
      const first = this.#pairs.findIndex(([k]) => k === key);
      if (first === -1) this.#pairs.push([key, replacement]);
      else {
        this.#pairs[first][1] = replacement;
        this.#pairs = this.#pairs.filter(([k], i) => k !== key || i === first);
      }
    }
    sort() { this.#pairs.sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0); }
    *entries() {
      for (let i = 0; i < this.size; ++i) yield this.#pairs[i].slice();
    }
    *keys() { for (const [key] of this.entries()) yield key; }
    *values() { for (const [, value] of this.entries()) yield value; }
    [Symbol.iterator]() { return this.entries(); }
    forEach(callback, receiver) {
      if (typeof callback !== 'function') throw new TypeError('Expected a function');
      for (const [key, value] of this.entries()) callback.call(receiver, value, key, this);
    }
    toString() { return this.#pairs.map(([k, v]) => formEncode(k) + '=' + formEncode(v)).join('&'); }
  }

  Object.assign(globalThis, { atob, TextEncoder, TextDecoder, URLSearchParams });
})();
