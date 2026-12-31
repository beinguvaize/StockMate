/**
 * Just enough DOM for react-dom/client to mount a page in a node test, so
 * effects run and data hooks really fetch. The project has no jsdom /
 * happy-dom, and the unit runner is `environment: 'node'`.
 *
 * It is not a browser: no layout, no CSS, events are recorded and never
 * fired. Use it to render and READ a tree (textContent), nothing more.
 *
 *   const { container, cleanup } = installMiniDom();
 */

// react-dom reads `navigator` while its module loads, before any test code
// runs. Node 21+ has a global one; Node 20 (the build machine) does not. This
// module is imported before react-dom, so the stand-in is in place in time.
if (typeof globalThis.navigator === 'undefined') {
  Object.defineProperty(globalThis, 'navigator', {
    value: { userAgent: 'node', platform: 'node', onLine: true, language: 'en' },
    configurable: true, writable: true,
  });
}

class Node {
  constructor(nodeType, nodeName, doc) {
    this.nodeType = nodeType;
    this.nodeName = nodeName;
    this.ownerDocument = doc;
    this.childNodes = [];
    this.parentNode = null;
    this._listeners = {};
  }
  get firstChild() { return this.childNodes[0] || null; }
  get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
  get parentElement() { return this.parentNode && this.parentNode.nodeType === 1 ? this.parentNode : null; }
  get nextSibling() {
    const p = this.parentNode; if (!p) return null;
    return p.childNodes[p.childNodes.indexOf(this) + 1] || null;
  }
  get previousSibling() {
    const p = this.parentNode; if (!p) return null;
    return p.childNodes[p.childNodes.indexOf(this) - 1] || null;
  }
  _detach(c) { if (c.parentNode) c.parentNode.removeChild(c); }
  appendChild(c) {
    if (c.nodeType === 11) { for (const k of [...c.childNodes]) this.appendChild(k); return c; }
    this._detach(c); this.childNodes.push(c); c.parentNode = this; return c;
  }
  insertBefore(c, ref) {
    if (ref == null) return this.appendChild(c);
    if (c.nodeType === 11) { for (const k of [...c.childNodes]) this.insertBefore(k, ref); return c; }
    this._detach(c);
    const i = this.childNodes.indexOf(ref);
    this.childNodes.splice(i < 0 ? this.childNodes.length : i, 0, c);
    c.parentNode = this; return c;
  }
  removeChild(c) {
    const i = this.childNodes.indexOf(c);
    if (i >= 0) this.childNodes.splice(i, 1);
    c.parentNode = null; return c;
  }
  replaceChild(n, o) { this.insertBefore(n, o); this.removeChild(o); return o; }
  remove() { this.parentNode?.removeChild(this); }
  contains(n) { for (let x = n; x; x = x.parentNode) if (x === this) return true; return false; }
  get textContent() {
    if (this.nodeType === 3 || this.nodeType === 8) return this.nodeType === 3 ? this.data : '';
    return this.childNodes.map((c) => c.textContent).join('');
  }
  set textContent(v) {
    for (const c of this.childNodes) c.parentNode = null;
    this.childNodes = [];
    if (v != null && v !== '') this.appendChild(this.ownerDocument.createTextNode(String(v)));
  }
  addEventListener(t, f) { (this._listeners[t] ||= new Set()).add(f); }
  removeEventListener(t, f) { this._listeners[t]?.delete(f); }
  dispatchEvent(ev) { for (const f of [...(this._listeners[ev?.type] || [])]) f(ev); return true; }
  cloneNode() { return this; }
}

class Text extends Node {
  constructor(data, doc) { super(3, '#text', doc); this.data = data; }
  get nodeValue() { return this.data; }
  set nodeValue(v) { this.data = v; }
}
class Comment extends Node { constructor(data, doc) { super(8, '#comment', doc); this.data = data; } }

const styleObject = () => {
  const s = {};
  Object.defineProperty(s, 'setProperty', { value(k, v) { s[k] = v; } });
  Object.defineProperty(s, 'removeProperty', { value(k) { delete s[k]; } });
  Object.defineProperty(s, 'getPropertyValue', { value(k) { return s[k] ?? ''; } });
  return s;
};

class Element extends Node {
  constructor(tag, doc, ns = 'http://www.w3.org/1999/xhtml') {
    super(1, String(tag).toUpperCase(), doc);
    this.tagName = this.nodeName;
    this.localName = String(tag).toLowerCase();
    this.namespaceURI = ns;
    this._attrs = new Map();
    this.style = styleObject();
  }
  setAttribute(k, v) { this._attrs.set(k, String(v)); }
  setAttributeNS(_ns, k, v) { this._attrs.set(k, String(v)); }
  getAttribute(k) { return this._attrs.has(k) ? this._attrs.get(k) : null; }
  hasAttribute(k) { return this._attrs.has(k); }
  removeAttribute(k) { this._attrs.delete(k); }
  removeAttributeNS(_ns, k) { this._attrs.delete(k); }
  get attributes() { return [...this._attrs].map(([name, value]) => ({ name, value })); }
  get children() { return this.childNodes.filter((c) => c.nodeType === 1); }
  /** A <select>'s options (react-dom reads them to set the chosen one). */
  get options() {
    const under = (el) => el.children.flatMap((c) => (c.nodeName === 'OPTION' ? [c] : under(c)));
    return this.nodeName === 'SELECT' ? under(this) : undefined;
  }
  get className() { return this.getAttribute('class') || ''; }
  set className(v) { this.setAttribute('class', v); }
  set innerHTML(v) { this.textContent = String(v).replace(/<[^>]+>/g, ''); }
  get innerHTML() { return this.textContent; }
  focus() { this.ownerDocument.activeElement = this; }
  blur() { this.ownerDocument.activeElement = this.ownerDocument.body; }
  click() {}
  scrollIntoView() {}
  getBoundingClientRect() { return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
  get offsetWidth() { return 0; }
  get offsetHeight() { return 0; }
  get clientWidth() { return 0; }
  get clientHeight() { return 0; }
  querySelector() { return null; }
  querySelectorAll() { return []; }
  closest() { return null; }
  matches() { return false; }
  getElementsByTagName() { return []; }
}

class Document extends Node {
  constructor() {
    super(9, '#document', null);
    this.ownerDocument = this;
    this.documentElement = new Element('html', this);
    this.head = new Element('head', this);
    this.body = new Element('body', this);
    this.documentElement.appendChild(this.head);
    this.documentElement.appendChild(this.body);
    this.appendChild(this.documentElement);
    this.activeElement = this.body;
    this.visibilityState = 'visible';
    this.hidden = false;
  }
  createElement(tag) { return new Element(tag, this); }
  createElementNS(ns, tag) { return new Element(tag, this, ns); }
  createTextNode(d) { return new Text(d, this); }
  createComment(d) { return new Comment(d, this); }
  createDocumentFragment() { const f = new Node(11, '#document-fragment', this); return f; }
  getElementById() { return null; }
  querySelector() { return null; }
  querySelectorAll() { return []; }
  getElementsByTagName() { return []; }
  hasFocus() { return true; }
}

const memoryStorage = () => {
  const m = new Map();
  return {
    getItem: (k) => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => { m.set(k, String(v)); },
    removeItem: (k) => { m.delete(k); },
    clear: () => m.clear(),
    key: (i) => [...m.keys()][i] ?? null,
    get length() { return m.size; },
  };
};

/** Installs window/document globals. Returns the mount container. */
export function installMiniDom() {
  const doc = new Document();
  const g = globalThis;
  const saved = {};
  const set = (k, v) => { saved[k] = Object.getOwnPropertyDescriptor(g, k); Object.defineProperty(g, k, { value: v, configurable: true, writable: true }); };
  class HTMLElement extends Element {}
  class HTMLIFrameElement extends Element {}
  class Observer { observe() {} unobserve() {} disconnect() {} takeRecords() { return []; } }
  const listeners = {};
  set('document', doc);
  set('window', g);
  set('HTMLElement', HTMLElement);
  set('HTMLIFrameElement', HTMLIFrameElement);
  set('Element', Element);
  set('Node', Node);
  set('localStorage', memoryStorage());
  set('sessionStorage', memoryStorage());
  set('location', { href: 'http://localhost/', origin: 'http://localhost', protocol: 'http:', host: 'localhost', hostname: 'localhost', pathname: '/', search: '', hash: '', reload() {}, assign() {}, replace() {} });
  set('matchMedia', () => ({ matches: false, addListener() {}, removeListener() {}, addEventListener() {}, removeEventListener() {} }));
  set('ResizeObserver', Observer);
  set('IntersectionObserver', Observer);
  set('MutationObserver', Observer);
  set('requestAnimationFrame', (f) => setTimeout(() => f(Date.now()), 16));
  set('cancelAnimationFrame', (h) => clearTimeout(h));
  set('getComputedStyle', () => styleObject());
  set('scrollTo', () => {});
  set('addEventListener', (t, f) => { (listeners[t] ||= new Set()).add(f); });
  set('removeEventListener', (t, f) => { listeners[t]?.delete(f); });
  set('dispatchEvent', (ev) => { for (const f of [...(listeners[ev?.type] || [])]) f(ev); return true; });
  set('innerWidth', 1280);
  set('innerHeight', 800);
  set('devicePixelRatio', 1);
  set('IS_REACT_ACT_ENVIRONMENT', true);
  const container = doc.createElement('div');
  doc.body.appendChild(container);
  return {
    container,
    document: doc,
    cleanup() { for (const [k, d] of Object.entries(saved)) { if (d) Object.defineProperty(g, k, d); else delete g[k]; } },
  };
}
