// Exercises the real worker bootstrap and host lifecycle via --smoke-jsc.
(() => {
  function check(condition, detail) {
    if (!condition) throw new Error(detail);
  }
  const params = new URLSearchParams(location.search);
  check(params.get('q') === 'cats' && params.get('missing') === null, 'query string');
  const fields = new URLSearchParams('?q=one+two&q=%2b&x=%E2%82%AC&empty&bad=%ff%zz');
  check(fields.getAll('q').join(',') === 'one two,+' && fields.get('x') === '€' &&
        fields.has('empty', '') && fields.get('bad') === '\ufffd%zz', 'form decoding');
  fields.delete('bad');
  fields.set('q', 'cats & dogs');
  fields.append('q', '~');
  fields.sort();
  check(String(new URLSearchParams(fields)) === 'empty=&q=cats+%26+dogs&q=%7E&x=%E2%82%AC', 'form encoding');
  const utf8 = new TextEncoder();
  const bytes = utf8.encode('a🐈\ud800');
  const decoder = new TextDecoder();
  check(utf8.encodeInto('a🐈', new Uint8Array(4)).read === 1 &&
        decoder.decode(bytes.subarray(0, 3), { stream: true }) === 'a' &&
        decoder.decode(bytes.subarray(3)) === '🐈\ufffd', 'UTF-8 streaming');
  let badUtf8 = false;
  try { new TextDecoder('utf8', { fatal: true }).decode(Uint8Array.of(0xc0)); }
  catch (error) { badUtf8 = error instanceof TypeError; }
  check(badUtf8 && atob(btoa('\x00\xff')) === '\x00\xff' && atob('Y Q\n') === 'a', 'binary conversion');
  let invalid = false;
  try { atob('ab='); } catch (error) { invalid = error.name === 'InvalidCharacterError'; }
  check(invalid, 'invalid base64 padding');
  const section = document.querySelector('body > section');
  const buttons = section.querySelectorAll('#nav-replace, button[type="button"]');
  const result = section.querySelector('[id=compat]');
  check(buttons.length === 3 && buttons.item(0).id === 'nav-fragment' &&
        buttons.item(3) === null && buttons[2] === document.getElementById('nav-replace') &&
        buttons[2].matches('section > button[id^=nav]') && buttons[2].closest('section') === section &&
        section.contains(buttons[2]) && !section.contains(document.body) &&
        !section.querySelector('#show-image'), 'scoped DOM query');
  check(!document.querySelector('script[nonce=fixtureNonce]') &&
        document.querySelector('script[nonce]').getAttribute('nonce') === '', 'nonce visibility');
  let rejected = false;
  try { document.querySelector('button, ['); } catch (error) { rejected = error.name === 'SyntaxError'; }
  check(rejected && typeof globalThis.__query === 'undefined', 'query validation');

  const trace = [];
  const custom = new CustomEvent('preview', { bubbles: true, cancelable: true, detail: 'cats' });
  window.addEventListener('preview', e => trace.push(e.eventPhase), { capture: true, once: true });
  buttons[0].addEventListener('preview', { handleEvent(e) { trace.push(e.detail); } });
  section.addEventListener('preview', function(e) {
    check(e.currentTarget === this && e.target === buttons[0], 'event target');
    trace.push(e.eventPhase);
    e.preventDefault();
    e.stopPropagation();
  });
  document.addEventListener('preview', () => trace.push('unexpected'));
  check(!buttons[0].dispatchEvent(custom) && custom.defaultPrevented && !custom.currentTarget &&
        trace.join(',') === '1,cats,3', 'event propagation');
  const target = new EventTarget();
  const once = () => trace.push('once');
  target.addEventListener('ping', once, { once: true });
  target.addEventListener('ping', once);
  target.dispatchEvent(new Event('ping'));
  target.dispatchEvent(new Event('ping'));
  check(trace.join(',') === '1,cats,3,once', 'duplicate event listener');

  let microtask = false;
  queueMicrotask(() => { microtask = true; });
  check(!microtask, 'synchronous microtask');
  window.addEventListener('DOMContentLoaded', e => {
    check(microtask && document.currentScript === null && document.scripts[0] === document.querySelector("script") && e.target === document && document.readyState === 'interactive', 'DOM ready');
    result.textContent = 'interactive';
  });
  window.addEventListener('load', e => {
    check(document.defaultView === window && e.target === document && e.currentTarget === window &&
          document.readyState === 'complete' && result.textContent === 'interactive' &&
          lifecycle.join(',') === 'interactive,deferred,DOMContentLoaded,complete', 'window load');
    result.textContent = 'loaded';
    let ticks = 0;
    const timer = setInterval(function(value) {
      check(this === window && value === 'cats', 'interval receiver');
      if (++ticks === 2) {
        clearTimeout(timer);
        document.querySelector('#interval').textContent = 'interval complete';
      }
    }, 1, 'cats');
  });
  clearInterval(setTimeout(() => { throw new Error('canceled timeout'); }, 0));
  const click = () => { throw new Error('removed click handler'); };
  buttons[0].addEventListener('click', click);
  buttons[0].removeEventListener('click', click);
  document.addEventListener('click', e => {
    if (e.target.id === 'show-image') result.textContent = 'click bubbled';
  });
})();
