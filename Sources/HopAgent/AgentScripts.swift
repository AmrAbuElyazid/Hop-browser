import Foundation

/// JavaScript payloads for `AgentPageDriver`.
///
/// Every snapshot, interaction, and extraction script runs in Hop's isolated
/// `WKContentWorld` (`"hop-agent"`), leaving the page's own JS globals clean.
/// Only the opt-in `debugObserverScript` runs in `.page` world (and ONLY on
/// headless sessions or explicitly `--debug`-attached agent tabs), without
/// registering any `WKScriptMessageHandler` in `.page`.
nonisolated enum AgentScripts {
    /// Shared target-resolution & visibility helpers embedded into agent scripts.
    static let helpers = #"""
    const __hop = (function () {
      if (!globalThis.__hopAgent) {
        globalThis.__hopAgent = {
          gen: 0,
          refs: new Map(),
          clear() {
            this.gen += 1;
            this.refs.clear();
          }
        };
      }

      function normalizeText(s, maxLen) {
        if (!s) return '';
        const cleaned = String(s).replace(/\s+/g, ' ').trim();
        if (maxLen && cleaned.length > maxLen) {
          return cleaned.slice(0, maxLen - 1) + '…';
        }
        return cleaned;
      }

      function isVisible(el) {
        if (!el || el.nodeType !== 1) return false;
        if (el.hidden || el.getAttribute('aria-hidden') === 'true') return false;
        const win = el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
        const style = win.getComputedStyle(el);
        if (!style || style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse') {
          return false;
        }
        if (parseFloat(style.opacity) === 0 && el.tagName !== 'INPUT') {
          return false;
        }
        if (style.display === 'contents') return true;
        const rect = el.getBoundingClientRect();
        return rect.width > 0 || rect.height > 0;
      }

      function querySelectorDeep(root, selector) {
        try {
          const direct = root.querySelector(selector);
          if (direct) return direct;
        } catch (err) {
          throw new Error('Invalid CSS selector: ' + selector);
        }
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
        let node = walker.nextNode();
        while (node) {
          if (node.shadowRoot) {
            const hit = querySelectorDeep(node.shadowRoot, selector);
            if (hit) return hit;
          }
          if (node.tagName === 'IFRAME') {
            try {
              const doc = node.contentDocument;
              if (doc) {
                const hit = querySelectorDeep(doc, selector);
                if (hit) return hit;
              }
            } catch (_) {}
          }
          node = walker.nextNode();
        }
        return null;
      }

      function resolveTarget(target) {
        if (typeof target !== 'string' || !target.trim()) {
          return { ok: false, code: 'invalid_params', message: 'Target selector or @ref is empty' };
        }
        const trimmed = target.trim();
        if (trimmed.startsWith('@')) {
          const entry = globalThis.__hopAgent.refs.get(trimmed);
          if (!entry) {
            return {
              ok: false,
              code: 'stale_ref',
              message: `Ref ${trimmed} was not found in the current document; run 'hop snapshot' to refresh.`
            };
          }
          const el = entry.deref();
          if (!el || !el.isConnected) {
            return {
              ok: false,
              code: 'stale_ref',
              message: `Ref ${trimmed} is no longer attached to the page; run 'hop snapshot' to refresh.`
            };
          }
          return { ok: true, element: el };
        }
        try {
          const el = querySelectorDeep(document, trimmed);
          if (!el) {
            return { ok: false, code: 'not_found', message: `No element matches selector '${trimmed}'` };
          }
          return { ok: true, element: el };
        } catch (err) {
          return { ok: false, code: 'invalid_params', message: String(err && err.message ? err.message : err) };
        }
      }

      function deepestActiveElement(doc) {
        let active = (doc || document).activeElement;
        while (active) {
          if (active.shadowRoot && active.shadowRoot.activeElement) {
            active = active.shadowRoot.activeElement;
          } else if (active.tagName === 'IFRAME') {
            try {
              if (active.contentDocument && active.contentDocument.activeElement) {
                active = active.contentDocument.activeElement;
                continue;
              }
            } catch (_) {}
            break;
          } else {
            break;
          }
        }
        return active;
      }

      function viewportPoint(el) {
        let rect = el.getBoundingClientRect();
        let x = rect.left + rect.width / 2;
        let y = rect.top + rect.height / 2;
        let win = el.ownerDocument && el.ownerDocument.defaultView;
        while (win && win !== window) {
          try {
            const frame = win.frameElement;
            if (!frame) break;
            const fr = frame.getBoundingClientRect();
            x += fr.left;
            y += fr.top;
            win = frame.ownerDocument && frame.ownerDocument.defaultView;
          } catch (_) {
            break;
          }
        }
        return [x, y];
      }

      return { normalizeText, isVisible, querySelectorDeep, resolveTarget, deepestActiveElement, viewportPoint };
    })();
    """#

    /// Builds a compact ARIA/accessibility tree with deterministic `@e1`, `@e2`, … refs.
    static let snapshotScript = helpers + #"""
    const rootNode = selector ? __hop.resolveTarget(selector) : { ok: true, element: document.body || document.documentElement };
    if (!rootNode.ok) {
      return { ok: false, code: rootNode.code, message: rootNode.message };
    }
    const root = rootNode.element;
    if (!root) {
      return { ok: true, url: location.href, title: document.title || '', tree: '', refsCount: 0, truncated: false };
    }

    globalThis.__hopAgent.clear();
    let refCounter = 0;

    const INTERACTIVE_ROLES = new Set([
      'button', 'link', 'textbox', 'searchbox', 'checkbox', 'radio', 'switch',
      'combobox', 'listbox', 'option', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
      'tab', 'slider', 'spinbutton', 'treeitem'
    ]);

    const LANDMARK_ROLES = new Set([
      'banner', 'navigation', 'main', 'complementary', 'contentinfo',
      'form', 'search', 'region', 'dialog', 'alertdialog', 'alert', 'status',
      'heading', 'img', 'list', 'listitem', 'table', 'row', 'cell', 'columnheader',
      'article', 'tablist', 'tabpanel', 'menu', 'toolbar'
    ]);

    function implicitRole(el) {
      const explicit = (el.getAttribute('role') || '').trim().toLowerCase();
      if (explicit) {
        const first = explicit.split(/\s+/)[0];
        if (first && first !== 'none' && first !== 'presentation') return first;
      }
      const tag = el.tagName;
      switch (tag) {
        case 'A': return el.hasAttribute('href') ? 'link' : null;
        case 'BUTTON': return 'button';
        case 'SUMMARY': return 'button';
        case 'TEXTAREA': return 'textbox';
        case 'SELECT': return el.multiple ? 'listbox' : 'combobox';
        case 'OPTION': return 'option';
        case 'INPUT': {
          const type = (el.getAttribute('type') || 'text').toLowerCase();
          if (type === 'hidden') return null;
          if (type === 'button' || type === 'submit' || type === 'reset' || type === 'image') return 'button';
          if (type === 'checkbox') return 'checkbox';
          if (type === 'radio') return 'radio';
          if (type === 'range') return 'slider';
          if (type === 'number') return 'spinbutton';
          if (type === 'search') return 'searchbox';
          return 'textbox';
        }
        case 'H1': case 'H2': case 'H3': case 'H4': case 'H5': case 'H6': return 'heading';
        case 'IMG': return el.getAttribute('alt') ? 'img' : null;
        case 'NAV': return 'navigation';
        case 'MAIN': return 'main';
        case 'HEADER': return 'banner';
        case 'FOOTER': return 'contentinfo';
        case 'ASIDE': return 'complementary';
        case 'FORM': return 'form';
        case 'DIALOG': return 'dialog';
        case 'ARTICLE': return 'article';
        case 'SECTION': return (el.getAttribute('aria-label') || el.getAttribute('aria-labelledby')) ? 'region' : null;
        case 'UL': case 'OL': return 'list';
        case 'LI': return 'listitem';
        case 'TABLE': return 'table';
        case 'TR': return 'row';
        case 'TH': return 'columnheader';
        case 'TD': return 'cell';
        default:
          if (el.isContentEditable) return 'textbox';
          return null;
      }
    }

    function isInteractive(el, role) {
      if (role && INTERACTIVE_ROLES.has(role)) return true;
      if (el.isContentEditable) return true;
      const tabIndex = el.getAttribute('tabindex');
      if (tabIndex !== null && !Number.isNaN(Number(tabIndex)) && Number(tabIndex) >= 0) {
        return true;
      }
      return false;
    }

    function accessibleName(el, role) {
      const doc = el.ownerDocument || document;
      const labelledBy = el.getAttribute('aria-labelledby');
      if (labelledBy) {
        const parts = labelledBy.trim().split(/\s+/).map(id => {
          const ref = doc.getElementById(id);
          return ref ? __hop.normalizeText(ref.textContent, 120) : '';
        }).filter(Boolean);
        if (parts.length) return __hop.normalizeText(parts.join(' '), 120);
      }
      const ariaLabel = el.getAttribute('aria-label');
      if (ariaLabel) return __hop.normalizeText(ariaLabel, 120);

      const tag = el.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
        if (el.id) {
          const lbl = doc.querySelector(`label[for="${CSS.escape(el.id)}"]`);
          if (lbl) {
            const t = __hop.normalizeText(lbl.textContent, 120);
            if (t) return t;
          }
        }
        const wrapping = el.closest && el.closest('label');
        if (wrapping) {
          const clone = wrapping.cloneNode(true);
          clone.querySelectorAll('input,textarea,select').forEach(n => n.remove());
          const t = __hop.normalizeText(clone.textContent, 120);
          if (t) return t;
        }
        if (tag === 'INPUT') {
          const type = (el.getAttribute('type') || 'text').toLowerCase();
          if (type === 'button' || type === 'submit' || type === 'reset') {
            if (el.value) return __hop.normalizeText(el.value, 120);
          }
          if (type === 'image' && el.alt) return __hop.normalizeText(el.alt, 120);
        }
        if (el.placeholder) return __hop.normalizeText(el.placeholder, 120);
        if (el.name) return __hop.normalizeText(el.name, 80);
      }

      if (tag === 'IMG') return __hop.normalizeText(el.getAttribute('alt') || '', 120);
      if (el.getAttribute('title')) return __hop.normalizeText(el.getAttribute('title'), 120);

      if (role === 'button' || role === 'link' || role === 'heading' || role === 'tab'
          || role === 'menuitem' || role === 'option' || role === 'checkbox'
          || role === 'radio' || role === 'switch' || role === 'columnheader' || role === 'cell') {
        return __hop.normalizeText(el.innerText || el.textContent || '', 120);
      }
      return '';
    }

    function directOwnText(el) {
      let out = '';
      for (const child of el.childNodes) {
        if (child.nodeType === 3) {
          const t = __hop.normalizeText(child.nodeValue, 160);
          if (t) out += (out ? ' ' : '') + t;
        }
      }
      return __hop.normalizeText(out, 160);
    }

    function elementAnnotations(el, role) {
      const attrs = [];
      const tag = el.tagName;
      if (role === 'heading') {
        const lvl = el.getAttribute('aria-level') || (tag.length === 2 && tag[0] === 'H' ? tag[1] : null);
        if (lvl) attrs.push(`level=${lvl}`);
      }
      if (tag === 'INPUT') {
        const type = (el.getAttribute('type') || 'text').toLowerCase();
        if (type === 'password') attrs.push('type=password');
        else if (type === 'file') attrs.push('type=file');
      }
      if (el.disabled || el.getAttribute('aria-disabled') === 'true') attrs.push('disabled');
      if (el.required || el.getAttribute('aria-required') === 'true') attrs.push('required');
      if (role === 'checkbox' || role === 'radio' || role === 'switch') {
        const checked = el.checked === true || el.getAttribute('aria-checked') === 'true';
        attrs.push(checked ? 'checked' : 'unchecked');
      }
      const expanded = el.getAttribute('aria-expanded');
      if (expanded === 'true' || expanded === 'false') attrs.push(`expanded=${expanded}`);
      if (el.getAttribute('aria-selected') === 'true') attrs.push('selected');
      if (tag === 'INPUT' || tag === 'TEXTAREA') {
        const type = (el.getAttribute('type') || 'text').toLowerCase();
        if (type !== 'checkbox' && type !== 'radio' && type !== 'button' && type !== 'submit' && type !== 'reset') {
          const val = el.value || '';
          if (val) {
            const ac = (el.getAttribute('autocomplete') || '').toLowerCase();
            const sensitive = type === 'password'
              || /\b(current-password|new-password|one-time-code|cc-[a-z-]+)\b/.test(ac);
            attrs.push(sensitive ? 'value="••••"' : `value=${JSON.stringify(__hop.normalizeText(val, 80))}`);
          }
        }
      } else if (tag === 'SELECT') {
        const opt = el.selectedOptions && el.selectedOptions[0];
        if (opt) attrs.push(`value=${JSON.stringify(__hop.normalizeText(opt.textContent || opt.value, 60))}`);
      } else if (tag === 'A' && el.getAttribute('href')) {
        const href = el.getAttribute('href').trim();
        if (href && !href.startsWith('javascript:')) {
          attrs.push(`href=${JSON.stringify(__hop.normalizeText(href, 80))}`);
        }
      }
      return attrs;
    }

    const lines = [];
    let totalChars = 0;
    let truncated = false;

    function pushLine(depth, text) {
      if (truncated) return;
      const indent = compact ? ' '.repeat(Math.min(depth, 10)) : '  '.repeat(Math.min(depth, 12));
      const line = `${indent}- ${text}`;
      if (totalChars + line.length + 1 > maxChars) {
        truncated = true;
        return;
      }
      lines.push(line);
      totalChars += line.length + 1;
    }

    function walk(node, depth) {
      if (truncated || depth > maxDepth || !node || node.nodeType !== 1) return;
      const tag = node.tagName;
      if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE' || tag === 'META' || tag === 'LINK') {
        return;
      }
      if (!__hop.isVisible(node)) return;

      const role = implicitRole(node);
      const interactive = isInteractive(node, role);
      const name = accessibleName(node, role);

      let emitted = false;
      if (interactive) {
        refCounter += 1;
        const ref = `@e${refCounter}`;
        globalThis.__hopAgent.refs.set(ref, new WeakRef(node));
        const label = role || node.tagName.toLowerCase();
        const attrs = elementAnnotations(node, role);
        const namePart = name ? ` ${JSON.stringify(name)}` : '';
        const attrPart = attrs.length ? ` (${attrs.join(', ')})` : '';
        pushLine(interactiveOnly ? 0 : depth, `${label}${namePart} [${ref}]${attrPart}`);
        emitted = true;
      } else if (!interactiveOnly) {
        if (role && LANDMARK_ROLES.has(role)) {
          const attrs = elementAnnotations(node, role);
          const namePart = name ? ` ${JSON.stringify(name)}` : '';
          const attrPart = attrs.length ? ` (${attrs.join(', ')})` : '';
          if (namePart || attrPart || ['navigation', 'main', 'form', 'dialog', 'alertdialog', 'alert', 'table', 'list', 'article'].includes(role)) {
            pushLine(depth, `${role}${namePart}${attrPart}`);
            emitted = true;
          }
        } else {
          const own = directOwnText(node);
          if (own && own.length >= 2) {
            pushLine(depth, `text ${JSON.stringify(own)}`);
            emitted = true;
          }
        }
      }

      // Leaf interactive controls (buttons/links/headings/inputs) already fold their text into accessibleName,
      // except containers like dialog/form/menu or shadow hosts that may hold nested interactive elements.
      const nextDepth = emitted ? depth + 1 : depth;
      const isSimpleLeaf = (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'OPTION' || tag === 'IMG');
      if (isSimpleLeaf) return;

      if (node.shadowRoot) {
        for (const child of node.shadowRoot.children) {
          walk(child, nextDepth);
          if (truncated) return;
        }
      }
      if (tag === 'IFRAME') {
        try {
          const doc = node.contentDocument;
          if (doc && doc.body) {
            if (!interactiveOnly) {
              const title = __hop.normalizeText(node.getAttribute('title') || doc.title || '', 80);
              pushLine(nextDepth, `iframe${title ? ' ' + JSON.stringify(title) : ''}`);
            }
            for (const child of doc.body.children) {
              walk(child, nextDepth + 1);
              if (truncated) return;
            }
          }
        } catch (_) {}
        return;
      }

      // Skip recursing into leaf links/buttons/headings if they contain no interactive descendants.
      if (emitted && (role === 'heading' || role === 'link' || role === 'button')) {
        const hasNestedInteractive = node.querySelector && node.querySelector('a[href],button,input,textarea,select,[role],[tabindex]');
        if (!hasNestedInteractive) return;
      }

      for (const child of node.children) {
        walk(child, nextDepth);
        if (truncated) return;
      }
    }

    walk(root, 0);
    if (truncated) {
      lines.push(`... [truncated at ${maxChars} chars; narrow with -i, --selector, or --depth]`);
    }

    return {
      ok: true,
      url: location.href,
      title: document.title || '',
      tree: lines.join('\n'),
      refsCount: refCounter,
      truncated
    };
    """#

    /// Clicks a `@ref` or CSS target and returns its viewport center `[x, y]`.
    static let clickScript = helpers + #"""
    const hit = __hop.resolveTarget(target);
    if (!hit.ok) return hit;
    const el = hit.element;
    if (el.disabled || el.getAttribute('aria-disabled') === 'true') {
      return { ok: false, code: 'invalid_params', message: 'Target element is disabled' };
    }
    el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    const [vx, vy] = __hop.viewportPoint(el);
    const rect = el.getBoundingClientRect();
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    const win = el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;

    if (onlyLocate) {
      return { ok: true, x: vx, y: vy, tag: el.tagName.toLowerCase() };
    }

    const btn = button === 'right' ? 2 : (button === 'middle' ? 1 : 0);
    const common = { bubbles: true, cancelable: true, composed: true, view: win, clientX: cx, clientY: cy, button: btn, buttons: btn === 2 ? 2 : 1 };

    el.dispatchEvent(new PointerEvent('pointerover', common));
    el.dispatchEvent(new MouseEvent('mouseover', common));
    el.dispatchEvent(new PointerEvent('pointerdown', common));
    el.dispatchEvent(new MouseEvent('mousedown', common));
    if (typeof el.focus === 'function') {
      try { el.focus({ preventScroll: true }); } catch (_) {}
    }
    el.dispatchEvent(new PointerEvent('pointerup', { ...common, buttons: 0 }));
    el.dispatchEvent(new MouseEvent('mouseup', { ...common, buttons: 0 }));

    if (btn === 2) {
      el.dispatchEvent(new MouseEvent('contextmenu', { ...common, buttons: 0 }));
    } else if (clickCount >= 2) {
      el.click();
      el.click();
      el.dispatchEvent(new MouseEvent('dblclick', { ...common, detail: 2, buttons: 0 }));
    } else if (btn === 1) {
      el.dispatchEvent(new MouseEvent('auxclick', { ...common, buttons: 0 }));
    } else {
      el.click();
    }

    return { ok: true, x: vx, y: vy, tag: el.tagName.toLowerCase() };
    """#

    static let hoverScript = helpers + #"""
    const hit = __hop.resolveTarget(target);
    if (!hit.ok) return hit;
    const el = hit.element;
    el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    const rect = el.getBoundingClientRect();
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    const win = el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
    const opts = { bubbles: true, cancelable: true, composed: true, view: win, clientX: cx, clientY: cy };
    el.dispatchEvent(new PointerEvent('pointerover', opts));
    el.dispatchEvent(new MouseEvent('mouseover', opts));
    el.dispatchEvent(new PointerEvent('pointerenter', { ...opts, bubbles: false }));
    el.dispatchEvent(new MouseEvent('mouseenter', { ...opts, bubbles: false }));
    el.dispatchEvent(new PointerEvent('pointermove', opts));
    el.dispatchEvent(new MouseEvent('mousemove', opts));
    const [vx, vy] = __hop.viewportPoint(el);
    return { ok: true, x: vx, y: vy };
    """#

    /// Fills an `<input>`, `<textarea>`, or `contenteditable` element using native property setters
    /// so React/Vue/Svelte/Angular controlled inputs receive proper `input` and `change` events.
    static let fillScript = helpers + #"""
    const hit = __hop.resolveTarget(target);
    if (!hit.ok) return hit;
    const el = hit.element;
    if (el.disabled || el.readOnly) {
      return { ok: false, code: 'invalid_params', message: 'Target element is disabled or read-only' };
    }
    el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    if (typeof el.focus === 'function') {
      try { el.focus({ preventScroll: true }); } catch (_) {}
    }

    const win = el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
    const tag = el.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA') {
      const proto = tag === 'INPUT' ? win.HTMLInputElement.prototype : win.HTMLTextAreaElement.prototype;
      const descriptor = Object.getOwnPropertyDescriptor(proto, 'value');
      if (descriptor && descriptor.set) {
        descriptor.set.call(el, value);
      } else {
        el.value = value;
      }
      el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: value, inputType: 'insertReplacementText' }));
      el.dispatchEvent(new Event('change', { bubbles: true }));
      return { ok: true, valueLength: String(value).length };
    }

    if (el.isContentEditable) {
      el.textContent = value;
      el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: value, inputType: 'insertReplacementText' }));
      return { ok: true, valueLength: String(value).length };
    }

    return { ok: false, code: 'invalid_params', message: `Element <${tag.toLowerCase()}> is not fillable` };
    """#

    static let typeScript = helpers + #"""
    const el = __hop.deepestActiveElement(document);
    if (!el) return { ok: false, code: 'not_found', message: 'No focused element to type into' };
    const win = el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
    const tag = el.tagName;
    const isInput = tag === 'INPUT' || tag === 'TEXTAREA';

    for (const ch of Array.from(text)) {
      const kd = new KeyboardEvent('keydown', { key: ch, bubbles: true, cancelable: true, composed: true, view: win });
      const allowed = el.dispatchEvent(kd);
      if (allowed) {
        if (isInput) {
          const proto = tag === 'INPUT' ? win.HTMLInputElement.prototype : win.HTMLTextAreaElement.prototype;
          const desc = Object.getOwnPropertyDescriptor(proto, 'value');
          const cur = el.value || '';
          const start = typeof el.selectionStart === 'number' ? el.selectionStart : cur.length;
          const end = typeof el.selectionEnd === 'number' ? el.selectionEnd : cur.length;
          const next = cur.slice(0, start) + ch + cur.slice(end);
          if (desc && desc.set) desc.set.call(el, next);
          else el.value = next;
          try { el.setSelectionRange(start + ch.length, start + ch.length); } catch (_) {}
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: ch, inputType: 'insertText' }));
        } else if (el.isContentEditable) {
          el.textContent = (el.textContent || '') + ch;
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: ch, inputType: 'insertText' }));
        }
      }
      el.dispatchEvent(new KeyboardEvent('keyup', { key: ch, bubbles: true, cancelable: true, composed: true, view: win }));
    }
    return { ok: true, typed: text.length };
    """#

    static let pressScript = helpers + #"""
    const el = __hop.deepestActiveElement(document) || document.body || document.documentElement;
    const win = el && el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
    const parts = keySpec.split('+').map(p => p.trim()).filter(Boolean);
    let ctrlKey = false, altKey = false, shiftKey = false, metaKey = false;
    let mainKey = parts[parts.length - 1] || keySpec;
    for (let i = 0; i < parts.length - 1; i++) {
      const m = parts[i].toLowerCase();
      if (m === 'cmd' || m === 'meta' || m === 'command') metaKey = true;
      else if (m === 'ctrl' || m === 'control') ctrlKey = true;
      else if (m === 'alt' || m === 'opt' || m === 'option') altKey = true;
      else if (m === 'shift') shiftKey = true;
    }
    const aliases = {
      'enter': 'Enter', 'return': 'Enter', 'esc': 'Escape', 'escape': 'Escape',
      'tab': 'Tab', 'space': ' ', 'backspace': 'Backspace', 'delete': 'Delete',
      'up': 'ArrowUp', 'arrowup': 'ArrowUp', 'down': 'ArrowDown', 'arrowdown': 'ArrowDown',
      'left': 'ArrowLeft', 'arrowleft': 'ArrowLeft', 'right': 'ArrowRight', 'arrowright': 'ArrowRight'
    };
    const key = aliases[mainKey.toLowerCase()] || mainKey;
    const opts = { key, ctrlKey, altKey, shiftKey, metaKey, bubbles: true, cancelable: true, composed: true, view: win };
    const allowed = el.dispatchEvent(new KeyboardEvent('keydown', opts));
    if (allowed && !metaKey && !ctrlKey && !altKey) {
      if (key === 'Enter') {
        if (el.tagName === 'INPUT' && el.form) {
          if (typeof el.form.requestSubmit === 'function') el.form.requestSubmit();
          else el.form.submit();
        } else if (el.tagName === 'BUTTON' || el.tagName === 'A') {
          el.click();
        }
      } else if (key === 'Backspace' && (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA')) {
        const cur = el.value || '';
        if (cur.length > 0) {
          const proto = el.tagName === 'INPUT' ? win.HTMLInputElement.prototype : win.HTMLTextAreaElement.prototype;
          const desc = Object.getOwnPropertyDescriptor(proto, 'value');
          const next = cur.slice(0, -1);
          if (desc && desc.set) desc.set.call(el, next);
          else el.value = next;
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'deleteContentBackward' }));
        }
      }
    }
    el.dispatchEvent(new KeyboardEvent('keyup', opts));
    return { ok: true, key };
    """#

    static let selectScript = helpers + #"""
    const hit = __hop.resolveTarget(target);
    if (!hit.ok) return hit;
    const el = hit.element;
    if (el.tagName !== 'SELECT') {
      return { ok: false, code: 'invalid_params', message: `Element <${el.tagName.toLowerCase()}> is not a <select>` };
    }
    const opts = Array.from(el.options);
    const match = opts.find(o => o.value === value) || opts.find(o => __hop.normalizeText(o.textContent) === value);
    if (!match) {
      return { ok: false, code: 'not_found', message: `No option matches '${value}'` };
    }
    el.value = match.value;
    match.selected = true;
    el.dispatchEvent(new Event('input', { bubbles: true }));
    el.dispatchEvent(new Event('change', { bubbles: true }));
    return { ok: true, value: match.value, label: __hop.normalizeText(match.textContent) };
    """#

    static let checkScript = helpers + #"""
    const hit = __hop.resolveTarget(target);
    if (!hit.ok) return hit;
    const el = hit.element;
    const role = (el.getAttribute('role') || '').toLowerCase();
    const isBox = (el.tagName === 'INPUT' && (el.type === 'checkbox' || el.type === 'radio'))
      || role === 'checkbox' || role === 'switch' || role === 'radio';
    if (!isBox) {
      return { ok: false, code: 'invalid_params', message: 'Target is not a checkbox, radio, or switch' };
    }
    const current = el.tagName === 'INPUT' ? Boolean(el.checked) : el.getAttribute('aria-checked') === 'true';
    if (current !== desired) {
      el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      el.click();
    }
    const after = el.tagName === 'INPUT' ? Boolean(el.checked) : el.getAttribute('aria-checked') === 'true';
    return { ok: true, checked: after };
    """#

    static let scrollScript = helpers + #"""
    if (target) {
      const hit = __hop.resolveTarget(target);
      if (!hit.ok) return hit;
      hit.element.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      return { ok: true, scrollX: Math.round(window.scrollX), scrollY: Math.round(window.scrollY) };
    }
    const dist = amount || 500;
    switch (direction) {
      case 'down': window.scrollBy(0, dist); break;
      case 'up': window.scrollBy(0, -dist); break;
      case 'right': window.scrollBy(dist, 0); break;
      case 'left': window.scrollBy(-dist, 0); break;
      case 'top': window.scrollTo(0, 0); break;
      case 'bottom': window.scrollTo(0, document.documentElement.scrollHeight); break;
      default: return { ok: false, code: 'invalid_params', message: `Unknown scroll direction '${direction}'` };
    }
    return { ok: true, scrollX: Math.round(window.scrollX), scrollY: Math.round(window.scrollY) };
    """#

    static let elementBoundsScript = helpers + #"""
    const hit = __hop.resolveTarget(target);
    if (!hit.ok) return hit;
    const el = hit.element;
    el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    const rect = el.getBoundingClientRect();
    let x = rect.left, y = rect.top;
    let win = el.ownerDocument && el.ownerDocument.defaultView;
    while (win && win !== window) {
      try {
        const frame = win.frameElement;
        if (!frame) break;
        const fr = frame.getBoundingClientRect();
        x += fr.left; y += fr.top;
        win = frame.ownerDocument && frame.ownerDocument.defaultView;
      } catch (_) { break; }
    }
    return { ok: true, x, y, width: rect.width, height: rect.height };
    """#

    static let documentSizeScript = #"""
    return {
      width: Math.max(document.documentElement.scrollWidth || 0, window.innerWidth || 0),
      height: Math.max(document.documentElement.scrollHeight || 0, window.innerHeight || 0),
      viewportWidth: window.innerWidth || 0,
      viewportHeight: window.innerHeight || 0
    };
    """#

    /// Reader-mode article text extraction (same scoring philosophy as Hop's `Reader.swift`),
    /// falling back cleanly to normalized `innerText` when the page isn't an article.
    static let textScript = helpers + #"""
    function cleanText(raw, limit) {
      const text = String(raw || '')
        .replace(/\r\n?/g, '\n')
        .replace(/[ \t]+\n/g, '\n')
        .replace(/\n{3,}/g, '\n\n')
        .trim();
      if (limit && text.length > limit) {
        return { text: text.slice(0, limit) + '\n... [truncated]', truncated: true };
      }
      return { text, truncated: false };
    }

    if (selector) {
      const hit = __hop.resolveTarget(selector);
      if (!hit.ok) return hit;
      const out = cleanText(hit.element.innerText || hit.element.textContent || '', maxChars);
      return { ok: true, mode: 'selector', title: document.title || '', url: location.href, ...out };
    }

    if (reader) {
      const scores = new Map();
      function add(node, value) {
        if (node && node.nodeType === 1) scores.set(node, (scores.get(node) || 0) + value);
      }
      document.querySelectorAll('p, pre, td, blockquote').forEach(p => {
        const text = (p.textContent || '').trim();
        if (text.length < 25) return;
        const value = 1 + text.split(',').length + Math.min(3, Math.floor(text.length / 100));
        add(p.parentElement, value);
        if (p.parentElement) add(p.parentElement.parentElement, value / 2);
      });
      let best = null, top = 0;
      scores.forEach((score, node) => {
        const textLen = (node.textContent || '').length || 1;
        let links = 0;
        node.querySelectorAll('a').forEach(a => { links += (a.textContent || '').length; });
        let adjusted = score * (1 - Math.min(0.9, links / textLen));
        if (/article/i.test(node.tagName) || node.getAttribute('itemprop') === 'articleBody') adjusted *= 1.25;
        if (adjusted > top) { top = adjusted; best = node; }
      });
      if (best && (best.textContent || '').trim().length >= 300) {
        const copy = best.cloneNode(true);
        copy.querySelectorAll('script,style,noscript,iframe,form,button,input,select,textarea,nav,aside,footer,header,svg,canvas,dialog,[hidden],[aria-hidden=true]').forEach(n => n.remove());
        const blocks = [];
        copy.querySelectorAll('h1,h2,h3,h4,p,li,pre,blockquote').forEach(n => {
          const t = (n.textContent || '').replace(/\s+/g, ' ').trim();
          if (!t) return;
          if (/^H[1-4]$/.test(n.tagName)) blocks.push('#'.repeat(Number(n.tagName[1])) + ' ' + t);
          else if (n.tagName === 'LI') blocks.push('- ' + t);
          else if (n.tagName === 'BLOCKQUOTE') blocks.push('> ' + t);
          else blocks.push(t);
        });
        const joined = blocks.length ? blocks.join('\n\n') : (copy.textContent || '');
        const out = cleanText(joined, maxChars);
        return { ok: true, mode: 'reader', title: document.title || '', url: location.href, ...out };
      }
    }

    const out = cleanText(document.body ? document.body.innerText : '', maxChars);
    return { ok: true, mode: 'plain', title: document.title || '', url: location.href, ...out };
    """#

    /// Wait check script for selector / text / load / idle conditions.
    static let waitCheckScript = helpers + #"""
    if (kind === 'load') {
      return document.readyState === 'complete';
    }
    if (kind === 'selector') {
      const hit = __hop.resolveTarget(value);
      return Boolean(hit.ok && __hop.isVisible(hit.element));
    }
    if (kind === 'text') {
      const body = document.body ? (document.body.innerText || '') : '';
      return body.includes(value);
    }
    return false;
    """#

    /// Parse-only check run in Hop's isolated `hop-agent` world (unaffected by page CSP)
    /// to determine whether `expr` is a valid single JS expression before executing anything in `.page`.
    static let parseExpressionCheckScript = #"""
    const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
    try {
      new AsyncFunction('return (\n' + expr + '\n)');
      return true;
    } catch (_) {
      return false;
    }
    """#

    /// Opt-in `.page`-world diagnostic observer capturing console messages and fetch/XHR traffic
    /// into a capped closure ring buffer read via `Symbol.for('sh.amr.hop.agentDiag')`.
    /// Registers ZERO `WKScriptMessageHandler`s in `.page` world and captures builtins upfront
    /// so page prototype tampering cannot spoof or crash buffer reads.
    static let debugObserverScript = #"""
    (function () {
      const KEY = Symbol.for('sh.amr.hop.agentDiag');
      if (window[KEY]) return;

      const MAX_ENTRIES = 200;
      const MAX_TEXT = 2048;
      const consoleBuf = [];
      const networkBuf = [];
      let inflight = 0;

      const arrayPush = Array.prototype.push;
      const arrayShift = Array.prototype.shift;
      const arraySlice = Array.prototype.slice;
      const objToString = Object.prototype.toString;
      const objKeys = Object.keys;
      const xhrMeta = new WeakMap();

      function clip(s) {
        const str = String(s == null ? '' : s);
        return str.length > MAX_TEXT ? str.slice(0, MAX_TEXT) + '…' : str;
      }

      // Lightweight, side-effect-free formatter (avoids calling arbitrary page `toJSON` traps).
      function formatArg(a) {
        if (a === null) return 'null';
        if (a === undefined) return 'undefined';
        const t = typeof a;
        if (t === 'string') return a;
        if (t === 'number' || t === 'boolean' || t === 'bigint' || t === 'symbol') return String(a);
        if (t === 'function') return '[Function ' + (a.name || 'anonymous') + ']';
        if (a instanceof Error) return a.stack || a.message || String(a);
        try {
          if (Array.isArray(a)) {
            const items = [];
            const len = Math.min(a.length, 20);
            for (let i = 0; i < len; i++) {
              const v = a[i];
              items.push(typeof v === 'object' && v !== null ? objToString.call(v) : String(v));
            }
            if (a.length > len) items.push('…+' + (a.length - len));
            return '[' + items.join(', ') + ']';
          }
          const tag = objToString.call(a);
          if (tag === '[object Object]') {
            const keys = objKeys(a);
            const parts = [];
            const len = Math.min(keys.length, 15);
            for (let i = 0; i < len; i++) {
              const k = keys[i];
              const v = a[k];
              parts.push(k + ': ' + (typeof v === 'object' && v !== null ? objToString.call(v) : String(v)));
            }
            if (keys.length > len) parts.push('…+' + (keys.length - len));
            return '{' + parts.join(', ') + '}';
          }
          return tag;
        } catch (_) {
          return '[Object]';
        }
      }

      function pushCapped(buf, item) {
        arrayPush.call(buf, item);
        if (buf.length > MAX_ENTRIES) arrayShift.call(buf);
      }

      let enabled = true;
      const origConsole = {};
      const wrappedConsole = {};
      for (const level of ['log', 'info', 'warn', 'error', 'debug']) {
        const orig = console[level];
        if (typeof orig !== 'function') continue;
        origConsole[level] = orig;
        const wrapped = function (...args) {
          if (enabled) {
            try {
              const formatted = [];
              for (let i = 0; i < args.length; i++) arrayPush.call(formatted, formatArg(args[i]));
              pushCapped(consoleBuf, {
                ts: Date.now() / 1000,
                level,
                text: clip(formatted.join(' '))
              });
            } catch (_) {}
          }
          return orig.apply(this, args);
        };
        wrappedConsole[level] = wrapped;
        console[level] = wrapped;
      }

      const onError = (ev) => {
        if (!enabled) return;
        try {
          const msg = ev.error && (ev.error.stack || ev.error.message) ? (ev.error.stack || ev.error.message) : (ev.message || 'Uncaught error');
          pushCapped(consoleBuf, { ts: Date.now() / 1000, level: 'error', text: clip(msg) });
        } catch (_) {}
      };
      window.addEventListener('error', onError);

      const onRejection = (ev) => {
        if (!enabled) return;
        try {
          const r = ev.reason;
          const msg = r instanceof Error ? (r.stack || r.message) : formatArg(r);
          pushCapped(consoleBuf, { ts: Date.now() / 1000, level: 'error', text: clip('UnhandledRejection: ' + msg) });
        } catch (_) {}
      };
      window.addEventListener('unhandledrejection', onRejection);

      let origFetchRaw = null;
      let wrappedFetch = null;
      if (typeof window.fetch === 'function') {
        origFetchRaw = window.fetch;
        const origFetch = origFetchRaw.bind(window);
        wrappedFetch = function (input, init) {
          if (!enabled) return origFetch(input, init);
          const started = performance.now();
          const ts = Date.now() / 1000;
          const method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
          const rawURL = typeof input === 'string' ? input : (input && input.url ? input.url : String(input));
          inflight += 1;
          return origFetch(input, init).then(
            (res) => {
              inflight = Math.max(0, inflight - 1);
              if (enabled) {
                try {
                  pushCapped(networkBuf, {
                    ts,
                    kind: 'fetch',
                    method,
                    url: clip(res.url || rawURL),
                    status: res.status,
                    ok: Boolean(res.ok),
                    durationMs: Math.round(performance.now() - started),
                    error: null
                  });
                } catch (_) {}
              }
              return res;
            },
            (err) => {
              inflight = Math.max(0, inflight - 1);
              if (enabled) {
                try {
                  pushCapped(networkBuf, {
                    ts,
                    kind: 'fetch',
                    method,
                    url: clip(rawURL),
                    status: null,
                    ok: false,
                    durationMs: Math.round(performance.now() - started),
                    error: clip(err && err.message ? err.message : String(err))
                  });
                } catch (_) {}
              }
              throw err;
            }
          );
        };
        window.fetch = wrappedFetch;
      }

      let origOpen = null;
      let origSend = null;
      let wrappedOpen = null;
      let wrappedSend = null;
      if (typeof XMLHttpRequest === 'function') {
        origOpen = XMLHttpRequest.prototype.open;
        origSend = XMLHttpRequest.prototype.send;
        wrappedOpen = function (method, url) {
          if (enabled) {
            xhrMeta.set(this, {
              method: String(method || 'GET').toUpperCase(),
              url: String(url || '')
            });
          }
          return origOpen.apply(this, arguments);
        };
        wrappedSend = function () {
          if (!enabled) return origSend.apply(this, arguments);
          const started = performance.now();
          const ts = Date.now() / 1000;
          const meta = xhrMeta.get(this) || { method: 'GET', url: '' };
          let done = false;
          inflight += 1;
          const finish = (errMsg) => {
            if (done) return;
            done = true;
            inflight = Math.max(0, inflight - 1);
            if (!enabled) return;
            try {
              const status = typeof this.status === 'number' && this.status > 0 ? this.status : null;
              pushCapped(networkBuf, {
                ts,
                kind: 'xhr',
                method: meta.method,
                url: clip(this.responseURL || meta.url),
                status,
                ok: status !== null && status >= 200 && status < 400,
                durationMs: Math.round(performance.now() - started),
                error: errMsg ? clip(errMsg) : null
              });
            } catch (_) {}
          };
          const once = { once: true };
          this.addEventListener('load', () => finish(null), once);
          this.addEventListener('error', () => finish('Network error'), once);
          this.addEventListener('abort', () => finish('Aborted'), once);
          this.addEventListener('timeout', () => finish('Timeout'), once);
          try {
            return origSend.apply(this, arguments);
          } catch (err) {
            finish(err && err.message ? err.message : String(err));
            throw err;
          }
        };
        XMLHttpRequest.prototype.open = wrappedOpen;
        XMLHttpRequest.prototype.send = wrappedSend;
      }

      Object.defineProperty(window, KEY, {
        enumerable: false,
        configurable: true,
        value: Object.freeze({
          readConsole(clear) {
            const copy = arraySlice.call(consoleBuf, 0);
            if (clear) consoleBuf.length = 0;
            return copy;
          },
          readNetwork(clear) {
            const copy = arraySlice.call(networkBuf, 0);
            if (clear) networkBuf.length = 0;
            return copy;
          },
          inflightCount() {
            return inflight;
          },
          disable() {
            enabled = false;
            consoleBuf.length = 0;
            networkBuf.length = 0;
            inflight = 0;
            try { window.removeEventListener('error', onError); } catch (_) {}
            try { window.removeEventListener('unhandledrejection', onRejection); } catch (_) {}
            for (const level of objKeys(origConsole)) {
              if (console[level] === wrappedConsole[level]) console[level] = origConsole[level];
            }
            if (origFetchRaw && window.fetch === wrappedFetch) window.fetch = origFetchRaw;
            if (origOpen && typeof XMLHttpRequest === 'function' && XMLHttpRequest.prototype.open === wrappedOpen) {
              XMLHttpRequest.prototype.open = origOpen;
            }
            if (origSend && typeof XMLHttpRequest === 'function' && XMLHttpRequest.prototype.send === wrappedSend) {
              XMLHttpRequest.prototype.send = origSend;
            }
            try { delete window[KEY]; } catch (_) {}
          }
        })
      });
    })();
    """#

    static let disableDebugObserverScript = #"""
    const diag = window[Symbol.for('sh.amr.hop.agentDiag')];
    if (diag && typeof diag.disable === 'function') diag.disable();
    return true;
    """#

    static let readDebugScript = #"""
    const diag = window[Symbol.for('sh.amr.hop.agentDiag')];
    if (!diag) return { available: false, entries: [], inflight: 0 };
    if (kind === 'console') return { available: true, entries: diag.readConsole(Boolean(clear)) };
    if (kind === 'network') return { available: true, entries: diag.readNetwork(Boolean(clear)) };
    if (kind === 'inflight') return { available: true, inflight: diag.inflightCount() };
    return { available: false, entries: [], inflight: 0 };
    """#
}
