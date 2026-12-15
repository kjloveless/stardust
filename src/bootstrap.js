(function (find, query, get, set, inspect, attribute, listen, insertImage,
           readLocation, requestNavigation, readCookies, writeCookie, scheduleTimeout, cancelTimeout,
           requestFetch, performanceNow, encodeBase64, cookiesEnabled) {
  delete globalThis.__find;
  delete globalThis.__query;
  delete globalThis.__get;
  delete globalThis.__set;
  delete globalThis.__inspect;
  delete globalThis.__attribute;
  delete globalThis.__listen;
  delete globalThis.__appendImage;
  delete globalThis.__readLocation;
  delete globalThis.__requestNavigation;
  delete globalThis.__readCookies;
  delete globalThis.__writeCookie;
  delete globalThis.__scheduleTimeout;
  delete globalThis.__cancelTimeout;
  delete globalThis.__requestFetch;
  delete globalThis.__performanceNow;
  delete globalThis.__encodeBase64;
  delete globalThis.__cookiesEnabled;

  const property = { kind: 0, name: 1, parent: 2, first: 3, last: 4, next: 5, previous: 6, title: 7, currentScript: 8 };
  const nodes = new Map();
  const detachedImages = new WeakSet();
  const appendedImages = new WeakSet();
  let readyState = 'loading';
  function select(id, mode, selector) {
    const result = query(id, mode, String(selector));
    if (result === undefined) throw new SyntaxError('Invalid or unsupported selector');
    if (mode !== 1) return wrap(result);
    const list = result.map(wrap);
    Object.defineProperty(list, 'item', { value: index => list[index >>> 0] ?? null });
    return Object.freeze(list);
  }

  const listeners = new WeakMap();
  const eventStates = new WeakMap();
  class Event {
    constructor(type, options) {
      if (!arguments.length) throw new TypeError('Event type required');
      Object.defineProperties(this, {
        type: { value: String(type) },
        bubbles: { value: Boolean(options?.bubbles) },
        cancelable: { value: Boolean(options?.cancelable) },
        isTrusted: { value: false }
      });
      eventStates.set(this, { target: null, currentTarget: null, phase: 0, canceled: false });
    }
    get target() { return eventStates.get(this).target; }
    get currentTarget() { return eventStates.get(this).currentTarget; }
    get eventPhase() { return eventStates.get(this).phase; }
    get defaultPrevented() { return eventStates.get(this).canceled; }
    preventDefault() {
      const state = eventStates.get(this);
      if (this.cancelable && !state.passive) state.canceled = true;
    }
    stopPropagation() { eventStates.get(this).stop = true; }
    stopImmediatePropagation() {
      const state = eventStates.get(this);
      state.stop = state.immediate = true;
    }
    composedPath() { return eventStates.get(this).path?.slice() ?? []; }
  }
  class CustomEvent extends Event {
    constructor(type, options) {
      super(type, options);
      Object.defineProperty(this, 'detail', { value: options?.detail ?? null });
    }
  }

  function dispatch(receiver, event, target = receiver) {
    const state = eventStates.get(event);
    if (!state || state.phase) throw new TypeError('Expected an inactive Event');
    const path = [receiver];
    for (let parent = listeners.get(receiver)?.parent(); parent; parent = listeners.get(parent)?.parent())
      path.push(parent);
    Object.assign(state, { path, target, stop: false, immediate: false });
    let failed = false, firstError;
    function invoke(node, phase, capture) {
      state.currentTarget = node;
      state.phase = phase;
      const entries = listeners.get(node).types.get(event.type) ?? [];
      function call(callback) {
        try {
          if (typeof callback === 'function') callback.call(node, event);
          else callback.handleEvent(event);
        } catch (error) {
          if (!failed) firstError = error;
          failed = true;
        }
      }
      for (const entry of entries.slice()) {
        if (state.immediate) break;
        if (capture !== entry.capture || !entries.includes(entry)) continue;
        if (entry.once) remove(node, event.type, entry.callback, capture);
        state.passive = entry.passive;
        call(entry.callback);
        state.passive = false;
      }
      if (!capture && !state.immediate && typeof node['on' + event.type] === 'function')
        call(node['on' + event.type]);
    }
    try {
      for (let i = path.length - 1; i > 0 && !state.stop; --i) invoke(path[i], 1, true);
      if (!state.stop) {
        invoke(receiver, 2, true);
        if (!state.immediate) invoke(receiver, 2, false);
      }
      if (event.bubbles)
        for (let i = 1; i < path.length && !state.stop; ++i) invoke(path[i], 3, false);
    } finally {
      Object.assign(state, { currentTarget: null, phase: 0, path: null, passive: false });
    }
    if (failed) throw firstError;
    return !state.canceled;
  }

  const useCapture = options => typeof options === 'boolean' ? options : Boolean(options?.capture);
  function remove(node, type, callback, capture) {
    const { types, id } = listeners.get(node);
    const entries = types.get(type);
    if (!entries) return;
    const index = entries.findIndex(entry => entry.callback === callback && entry.capture === capture);
    if (index < 0) return;
    entries.splice(index, 1);
    if (!entries.length) {
      types.delete(type);
      if (id && type === 'click') listen(id, null);
    }
  }
  function attachEvents(node, parent = () => null, id = null) {
    const types = new Map();
    listeners.set(node, { types, parent, id });
    node.addEventListener = (type, callback, options) => {
      if (!callback || (typeof callback !== 'function' && typeof callback !== 'object')) return;
      type = String(type);
      const capture = useCapture(options);
      const entries = types.get(type) ?? [];
      if (entries.some(entry => entry.callback === callback && entry.capture === capture)) return;
      if (!entries.length) {
        types.set(type, entries);
        if (id && type === 'click')
          listen(id, () => dispatch(node, new Event('click', { bubbles: true, cancelable: true })));
      }
      entries.push({ callback, capture, once: Boolean(options?.once), passive: Boolean(options?.passive) });
    };
    node.removeEventListener = (type, callback, options) => remove(node, String(type), callback, useCapture(options));
    node.dispatchEvent = event => dispatch(node, event);
  }
  class EventTarget {
    constructor() { attachEvents(this); }
  }
  Object.assign(globalThis, { Event, CustomEvent, EventTarget });
  attachEvents(globalThis);

  function relatedElement(id, start, step) {
    let candidate = inspect(id, start);
    while (candidate !== null && inspect(candidate, property.kind) !== 1)
      candidate = inspect(candidate, step);
    return wrap(candidate);
  }

  function children(id, elementsOnly) {
    const result = [];
    for (let child = inspect(id, property.first); child !== null; child = inspect(child, property.next))
      if (!elementsOnly || inspect(child, property.kind) === 1) result.push(wrap(child));
    return result;
  }

  function wrap(id) {
    if (id === null) return null;
    if (nodes.has(id)) return nodes.get(id);
    const kind = inspect(id, property.kind);
    const name = inspect(id, property.name);
    const node = {
      get nodeType() { return kind; },
      get nodeName() { return kind === 9 ? '#document' : kind === 3 ? '#text' : name.toUpperCase(); },
      get nodeValue() { return kind === 3 ? get(id) : null; },
      get ownerDocument() { return kind === 9 ? null : documentNode; },
      get parentNode() { return wrap(inspect(id, property.parent)); },
      get parentElement() {
        const parent = wrap(inspect(id, property.parent));
        return parent && parent.nodeType === 1 ? parent : null;
      },
      get firstChild() { return wrap(inspect(id, property.first)); },
      get lastChild() { return wrap(inspect(id, property.last)); },
      get nextSibling() { return wrap(inspect(id, property.next)); },
      get previousSibling() { return wrap(inspect(id, property.previous)); },
      get childNodes() { return children(id, false); },
      get textContent() { return kind === 9 ? null : get(id); },
      set textContent(value) { if (kind !== 9) set(id, value); }
    };
    attachEvents(node, () => kind === 9 ? globalThis : node.parentNode, id);
    node.contains = other => {
      for (let current = other; current && listeners.has(current); current = current.parentNode)
        if (current === node) return true;
      return false;
    };
    if (kind !== 3) {
      node.querySelector = selector => select(id, 0, selector);
      node.querySelectorAll = selector => select(id, 1, selector);
      Object.defineProperties(node, {
        children: { get: () => children(id, true) },
        childElementCount: { get: () => children(id, true).length },
        firstElementChild: { get: () => relatedElement(id, property.first, property.next) },
        lastElementChild: { get: () => relatedElement(id, property.last, property.previous) }
      });
    }
    if (kind === 1) {
      Object.defineProperties(node, {
        localName: { get: () => name },
        tagName: { get: () => name.toUpperCase() },
        id: { get: () => attribute(id, 'id') ?? '' },
        className: { get: () => attribute(id, 'class') ?? '' },
        nextElementSibling: { get: () => relatedElement(id, property.next, property.next) },
        previousElementSibling: { get: () => relatedElement(id, property.previous, property.previous) }
      });
      node.getAttribute = (key) => attribute(id, String(key));
      node.hasAttribute = (key) => attribute(id, String(key)) !== null;
      node.appendChild = (image) => {
        if (!detachedImages.has(image) || appendedImages.has(image))
          throw new TypeError('Expected a new img element');
        insertImage(id, String(image.src), String(image.alt));
        appendedImages.add(image);
        return image;
      };
      node.matches = selector => select(id, 2, selector) !== null;
      node.closest = selector => select(id, 3, selector);
    }
    nodes.set(id, node);
    return node;
  }

  function namedChild(node, name) {
    for (let child = node?.firstElementChild ?? null; child; child = child.nextElementSibling)
      if (child.localName === name) return child;
    return null;
  }

  const documentNode = wrap(0);
  Object.defineProperties(documentNode, {
    documentElement: { get: () => documentNode.firstElementChild },
    head: { get: () => namedChild(documentNode.documentElement, 'head') },
    body: { get: () => namedChild(documentNode.documentElement, 'body') },
    title: { get: () => inspect(0, property.title) },
    currentScript: { get: () => wrap(inspect(0, property.currentScript)) },
    scripts: { get: () => select(0, 1, 'script') },
    readyState: { get: () => readyState }
  });
  documentNode.createElement = (tag) => {
    if (String(tag).toLowerCase() !== 'img') throw new TypeError('Only img is supported');
    const image = { src: '', alt: '' };
    detachedImages.add(image);
    return image;
  };
  documentNode.getElementById = (name) => wrap(find(String(name)));

  globalThis.document = documentNode;

  if (readLocation) {
    const pageWindow = globalThis;
    const apply = Reflect.apply;
    const location = {};
    const assign = (url) => requestNavigation(String(url), 1);
    const replace = (url) => requestNavigation(String(url), 2);
    const properties = ['href', 'protocol', 'host', 'hostname', 'port', 'pathname', 'search', 'hash', 'origin'];
    properties.forEach((property, index) => {
      Object.defineProperty(location, property, {
        get: () => readLocation(index),
        set: index === 0 ? assign : undefined,
        enumerable: true
      });
    });
    Object.defineProperties(location, {
      toString: { value: () => location.href },
      assign: { value: assign },
      replace: { value: replace }
    });
    Object.freeze(location);
    Object.defineProperties(pageWindow, {
      window: { value: pageWindow },
      self: { value: pageWindow },
      location: { get: () => location, set: assign },
      performance: { value: Object.freeze({ now: performanceNow }) },
      navigator: { value: Object.freeze({ get cookieEnabled() { return cookiesEnabled(); } }) }
    });
    Object.defineProperties(documentNode, {
      defaultView: { value: pageWindow },
      URL: { get: () => location.href },
      location: { value: location },
      cookie: { get: readCookies, set: (value) => writeCookie(String(value)) }
    });
    const timer = repeat => (callback, delay, ...args) => {
      if (typeof callback !== 'function') throw new TypeError('Expected a timeout callback');
      const id = scheduleTimeout(() => apply(callback, pageWindow, args), Math.max(0, delay | 0), repeat);
      if (id === null) throw new RangeError('Could not schedule timeout');
      return id;
    };
    pageWindow.setTimeout = timer(0);
    pageWindow.setInterval = timer(1);
    pageWindow.clearTimeout = pageWindow.clearInterval = id => cancelTimeout(id | 0);
    const resolved = Promise.resolve();
    pageWindow.queueMicrotask = callback => {
      if (typeof callback !== 'function') throw new TypeError('Expected a function');
      resolved.then(() => callback()).catch(error => pageWindow.setTimeout(() => { throw error; }, 0));
    };
    pageWindow.btoa = function (value) {
      if (arguments.length === 0) throw new TypeError('btoa requires a value');
      const encoded = encodeBase64(`${value}`);
      if (encoded === undefined) {
        const error = new Error('btoa input must contain only Latin-1 characters');
        error.name = 'InvalidCharacterError';
        throw error;
      }
      if (encoded === null) throw new RangeError('Could not encode base64');
      return encoded;
    };

    const FetchPromise = Promise;
    const parseJSON = JSON.parse;
    const ownKeys = Reflect.ownKeys;
    pageWindow.fetch = (input, options) => new FetchPromise((resolve, reject) => {
      if (input === undefined) throw new TypeError('Expected a request URL');
      if (options !== undefined && options !== null) {
        if (typeof options !== 'object' || ownKeys(options).some(key => key !== 'method'))
          throw new TypeError('Unsupported fetch options');
        const method = options.method;
        if (method !== undefined && String(method).toUpperCase() !== 'GET')
          throw new TypeError('Only GET fetch requests are supported');
      }
      const id = requestFetch(String(input), (status, url, body) => {
        if (status === 0) {
          reject(new TypeError('Failed to fetch'));
          return;
        }
        let consumed = false;
        const readBody = () => {
          if (status === 204 || status === 205 || status === 304) return '';
          if (consumed) throw new TypeError('Response body already used');
          consumed = true;
          return body;
        };
        resolve({
          ok: status >= 200 && status <= 299,
          status,
          url,
          get bodyUsed() { return consumed; },
          async text() { return readBody(); },
          async json() { return parseJSON(readBody()); }
        });
      });
      if (id === null) throw new TypeError('Could not start fetch');
    });
  }

  return phase => {
    if (phase === 'DOMContentLoaded') {
      dispatch(documentNode, new Event(phase, { bubbles: true }));
      return;
    }
    readyState = phase;
    try {
      dispatch(documentNode, new Event('readystatechange'));
    } finally {
      if (phase === 'complete') dispatch(globalThis, new Event('load'), documentNode);
    }
  };
})(__find, __query, __get, __set, __inspect, __attribute, __listen, __appendImage,
   globalThis.__readLocation, globalThis.__requestNavigation, globalThis.__readCookies,
   globalThis.__writeCookie, globalThis.__scheduleTimeout, globalThis.__cancelTimeout, globalThis.__requestFetch,
   globalThis.__performanceNow, globalThis.__encodeBase64, globalThis.__cookiesEnabled);
