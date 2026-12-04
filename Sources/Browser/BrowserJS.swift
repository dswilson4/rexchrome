import Foundation

enum BrowserJS {
  static func jsonLiteral(_ value: Any) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
          let str = String(data: data, encoding: .utf8) else { return "null" }
    return str
  }

  static func call(_ body: String, args: [String: Any]) -> String {
    "(async (args) => { \(body) })(\(jsonLiteral(args)))"
  }

  static let snapshot = #"""
  const max = args.max || 400;
  const sel = 'a[href],button,input,textarea,select,summary,[role=button],[role=link],[role=checkbox],[role=tab],[role=menuitem],[role=option],[role=switch],[contenteditable=""],[contenteditable=true],[onclick],[tabindex]:not([tabindex="-1"])';
  const vis = el => { const r = el.getBoundingClientRect(); const s = getComputedStyle(el);
    return r.width > 0 && r.height > 0 && s.visibility !== 'hidden' && s.display !== 'none'; };
  const name = el => (el.getAttribute('aria-label') || el.labels?.[0]?.innerText || el.innerText || el.value ||
    el.getAttribute('placeholder') || el.getAttribute('title') || el.getAttribute('alt') || el.getAttribute('name') || '')
    .replace(/\s+/g, ' ').trim().slice(0, 80);
  document.querySelectorAll('[data-rexchrome-ref]').forEach(e => e.removeAttribute('data-rexchrome-ref'));
  const lines = []; let n = 0;
  for (const el of document.querySelectorAll(sel)) {
    if (n >= max || !vis(el)) continue;
    const ref = 'e' + (++n); el.setAttribute('data-rexchrome-ref', ref);
    const tag = el.tagName.toLowerCase();
    const role = el.getAttribute('role') || (tag === 'a' ? 'link' : tag === 'input' ? (el.type || 'text') : tag);
    let extra = '';
    if (tag === 'a') extra = ' -> ' + el.getAttribute('href');
    if ('checked' in el && (el.type === 'checkbox' || el.type === 'radio')) extra += el.checked ? ' [checked]' : ' [ ]';
    if ((tag === 'textarea' || (tag === 'input' && !['checkbox','radio','password','hidden','submit','button'].includes(el.type))) && el.value) extra += ' value=' + JSON.stringify(el.value.slice(0, 60));
    if (el.disabled) extra += ' [disabled]';
    lines.push(`[${ref}] ${role} "${name(el)}"${extra}`);
  }
  const text = (document.body?.innerText || '').replace(/\n{3,}/g, '\n\n').slice(0, args.textMax || 6000);
  return { url: location.href, title: document.title, elements: lines.join('\n'), text };
  """#

  static let resolve = #"""
  const t = args.target;
  const el = /^@?e\d+$/.test(t) ? document.querySelector(`[data-rexchrome-ref="${t.replace('@','')}"]`) : document.querySelector(t);
  if (!el) return { error: 'no element for ' + t + ' (run snapshot first for e-refs)' };
  el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
  const r = el.getBoundingClientRect();
  return { x: r.left + r.width / 2, y: r.top + r.height / 2, tag: el.tagName.toLowerCase() };
  """#

  static let focusForType = #"""
  const t = args.target;
  const el = t ? (/^@?e\d+$/.test(t) ? document.querySelector(`[data-rexchrome-ref="${t.replace('@','')}"]`) : document.querySelector(t)) : document.activeElement;
  if (!el) return { error: 'no element for ' + t };
  el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
  el.focus();
  if (args.clear) {
    if (el.isContentEditable) {
      const range = document.createRange(); range.selectNodeContents(el);
      const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
      document.execCommand('delete');
    } else if ('value' in el) {
      const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : el instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
      const set = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
      if (set) set.call(el, ''); else el.value = '';
      el.dispatchEvent(new Event('input', { bubbles: true }));
    }
  }
  const r = el.getBoundingClientRect();
  return { ok: true, x: r.left + r.width / 2, y: r.top + r.height / 2 };
  """#

  static let fillFallback = #"""
  const t = args.target;
  const el = t ? (/^@?e\d+$/.test(t) ? document.querySelector(`[data-rexchrome-ref="${t.replace('@','')}"]`) : document.querySelector(t)) : document.activeElement;
  if (!el) return { error: 'no element for ' + t };
  el.focus();
  if (el.isContentEditable) {
    const range = document.createRange(); range.selectNodeContents(el);
    const sel = window.getSelection(); sel.removeAllRanges(); sel.addRange(range);
    if (args.clear) { document.execCommand('delete'); } else { sel.collapseToEnd(); }
    return { native: true };
  }
  const proto = el instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : el instanceof HTMLSelectElement ? HTMLSelectElement.prototype : HTMLInputElement.prototype;
  const set = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
  if (set) set.call(el, (args.clear ? '' : el.value) + args.text);
  else el.value = (args.clear ? '' : el.value) + args.text;
  el.dispatchEvent(new Event('input', { bubbles: true }));
  el.dispatchEvent(new Event('change', { bubbles: true }));
  if (args.submit) {
    const f = el.form; if (f) { f.requestSubmit ? f.requestSubmit() : f.submit(); }
    else el.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
  }
  return { ok: true };
  """#

  static let exists = #"""
  if (args.selector) return !!document.querySelector(args.selector);
  if (args.text) return (document.body?.innerText || '').includes(args.text);
  return document.readyState === 'complete';
  """#

  static func evalExpression(_ code: String, asExpression: Bool) -> String {
    let body = asExpression ? "return (\n\(code)\n);" : code
    return "(async () => { const __v = await (async () => { \(body) })(); try { return JSON.parse(JSON.stringify(__v === undefined ? null : __v)); } catch (e) { return String(__v); } })()"
  }
}
