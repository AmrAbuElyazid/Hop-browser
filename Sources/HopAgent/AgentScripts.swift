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
        if (style.display === 'contents' || el.tagName === 'FRAMESET' || el.tagName === 'FRAME' || el.tagName === 'SLOT') return true;
        const rect = el.getBoundingClientRect();
        if (rect.width > 0 || rect.height > 0) return true;
        // An empty box still shows what spills out of it, such as a dialog.
        return style.overflowX === 'visible' && style.overflowY === 'visible' && showsChild(el);
      }

      function showsChild(el) {
        const assigned = el.tagName === 'SLOT' ? el.assignedElements({ flatten: true }) : [];
        const children = assigned.length ? assigned : (el.shadowRoot || el).children;
        return Array.from(children).some(child => {
          if (!isVisible(child)) return false;
          // Neither of these has a box of its own.
          const boxless = child.tagName === 'SLOT' || getComputedStyle(child).display === 'contents';
          return !boxless || showsChild(child);
        });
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
          if (node.tagName === 'IFRAME' || node.tagName === 'FRAME') {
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
          } else if (active.tagName === 'IFRAME' || active.tagName === 'FRAME') {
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

      const NAMED_KEYS = {
        'Enter': { code: 'Enter', keyCode: 13, charCode: 13, keypress: true },
        'Tab': { code: 'Tab', keyCode: 9 },
        'Escape': { code: 'Escape', keyCode: 27 },
        'Backspace': { code: 'Backspace', keyCode: 8 },
        'Delete': { code: 'Delete', keyCode: 46 },
        ' ': { code: 'Space', keyCode: 32, charCode: 32, keypress: true },
        'ArrowLeft': { code: 'ArrowLeft', keyCode: 37 },
        'ArrowUp': { code: 'ArrowUp', keyCode: 38 },
        'ArrowRight': { code: 'ArrowRight', keyCode: 39 },
        'ArrowDown': { code: 'ArrowDown', keyCode: 40 },
        'Home': { code: 'Home', keyCode: 36 },
        'End': { code: 'End', keyCode: 35 },
        'PageUp': { code: 'PageUp', keyCode: 33 },
        'PageDown': { code: 'PageDown', keyCode: 34 },
        'Insert': { code: 'Insert', keyCode: 45 },
      };

      const PUNCT_KEYS = {
        '-': ['Minus', 189, false], '_': ['Minus', 189, true],
        '=': ['Equal', 187, false], '+': ['Equal', 187, true],
        '[': ['BracketLeft', 219, false], '{': ['BracketLeft', 219, true],
        ']': ['BracketRight', 221, false], '}': ['BracketRight', 221, true],
        '\\': ['Backslash', 220, false], '|': ['Backslash', 220, true],
        ';': ['Semicolon', 186, false], ':': ['Semicolon', 186, true],
        "'": ['Quote', 222, false], '"': ['Quote', 222, true],
        ',': ['Comma', 188, false], '<': ['Comma', 188, true],
        '.': ['Period', 190, false], '>': ['Period', 190, true],
        '/': ['Slash', 191, false], '?': ['Slash', 191, true],
        '`': ['Backquote', 192, false], '~': ['Backquote', 192, true],
        '!': ['Digit1', 49, true], '@': ['Digit2', 50, true],
        '#': ['Digit3', 51, true], '$': ['Digit4', 52, true],
        '%': ['Digit5', 53, true], '^': ['Digit6', 54, true],
        '&': ['Digit7', 55, true], '*': ['Digit8', 56, true],
        '(': ['Digit9', 57, true], ')': ['Digit0', 48, true],
      };

      function keyEventMeta(key, shiftFlag) {
        if (NAMED_KEYS[key]) {
          const m = NAMED_KEYS[key];
          return {
            code: m.code,
            keyCode: m.keyCode,
            which: m.keyCode,
            charCode: m.charCode || 0,
            keypress: Boolean(m.keypress),
            shiftKey: Boolean(shiftFlag)
          };
        }
        const fMatch = /^F([1-9]|1[0-2])$/i.exec(key);
        if (fMatch) {
          const n = Number(fMatch[1]);
          return { code: 'F' + n, keyCode: 111 + n, which: 111 + n, charCode: 0, keypress: false, shiftKey: Boolean(shiftFlag) };
        }
        if (key && key.length === 1) {
          const cc = key.charCodeAt(0);
          if (cc >= 97 && cc <= 122) {
            const upper = cc - 32;
            return { code: 'Key' + String.fromCharCode(upper), keyCode: upper, which: upper, charCode: cc, keypress: true, shiftKey: Boolean(shiftFlag) };
          }
          if (cc >= 65 && cc <= 90) {
            return { code: 'Key' + key, keyCode: cc, which: cc, charCode: cc, keypress: true, shiftKey: true };
          }
          if (cc >= 48 && cc <= 57) {
            return { code: 'Digit' + key, keyCode: cc, which: cc, charCode: cc, keypress: true, shiftKey: Boolean(shiftFlag) };
          }
          if (PUNCT_KEYS[key]) {
            const [code, kc, impliedShift] = PUNCT_KEYS[key];
            return { code, keyCode: kc, which: kc, charCode: cc, keypress: true, shiftKey: Boolean(shiftFlag || impliedShift) };
          }
          return { code: '', keyCode: cc, which: cc, charCode: cc, keypress: true, shiftKey: Boolean(shiftFlag) };
        }
        return { code: '', keyCode: 0, which: 0, charCode: 0, keypress: false, shiftKey: Boolean(shiftFlag) };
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

      return { normalizeText, isVisible, querySelectorDeep, resolveTarget, deepestActiveElement, keyEventMeta, viewportPoint };
    })();
    """#

    /// Builds a compact ARIA/accessibility tree with deterministic `@e1`, `@e2`, … refs.
    static let snapshotScript = helpers + #"""
    const isPDFDoc = document.contentType === 'application/pdf';
    const rootNode = selector ? __hop.resolveTarget(selector) : { ok: true, element: document.body || document.documentElement };
    if (!rootNode.ok) {
      return { ok: false, code: rootNode.code, message: rootNode.message };
    }
    const root = rootNode.element;
    if (!root) {
      return { ok: true, url: location.href, title: document.title || '', tree: '', refsCount: 0, truncated: false, isPDF: isPDFDoc };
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

    const hasExplicitDepth = typeof maxDepth === 'number' && isFinite(maxDepth);
    const maxDOMDepth = (interactiveOnly && hasExplicitDepth) ? Math.max(0, Math.floor(maxDepth)) : 100;
    const maxSemanticDepth = (!interactiveOnly && hasExplicitDepth) ? Math.max(0, Math.floor(maxDepth)) : 24;

    function walk(node, domDepth, indentDepth) {
      if (truncated || domDepth > maxDOMDepth || (!interactiveOnly && indentDepth > maxSemanticDepth) || !node || node.nodeType !== 1) return;
      const tag = node.tagName;
      if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'NOSCRIPT' || tag === 'TEMPLATE' || tag === 'META' || tag === 'LINK') {
        return;
      }
      if (!__hop.isVisible(node)) return;

      // Shadow DOM <slot>: render assigned light-DOM nodes when slotted, or fallback children when empty.
      if (tag === 'SLOT') {
        const assigned = typeof node.assignedNodes === 'function' ? node.assignedNodes({ flatten: true }) : [];
        if (assigned.length > 0) {
          for (const item of assigned) {
            if (item.nodeType === 1) {
              walk(item, domDepth, indentDepth);
            } else if (item.nodeType === 3 && !interactiveOnly) {
              const t = __hop.normalizeText(item.nodeValue, 160);
              if (t && t.length >= 2) pushLine(indentDepth, `text ${JSON.stringify(t)}`);
            }
            if (truncated) return;
          }
          return;
        }
        for (const child of node.children) {
          walk(child, domDepth + 1, indentDepth);
          if (truncated) return;
        }
        if (!interactiveOnly && node.children.length === 0) {
          const own = directOwnText(node);
          if (own && own.length >= 2) pushLine(indentDepth, `text ${JSON.stringify(own)}`);
        }
        return;
      }

      if (tag === 'IFRAME' || tag === 'FRAME') {
        try {
          const doc = node.contentDocument;
          const frameRoot = doc && (doc.body || doc.documentElement);
          if (frameRoot) {
            if (!interactiveOnly) {
              const title = __hop.normalizeText(node.getAttribute('title') || node.getAttribute('name') || doc.title || '', 80);
              const label = tag === 'FRAME' ? 'frame' : 'iframe';
              pushLine(indentDepth, `${label}${title ? ' ' + JSON.stringify(title) : ''}`);
            }
            const nextIndent = interactiveOnly ? indentDepth : indentDepth + 1;
            if (frameRoot.tagName === 'FRAMESET') {
              walk(frameRoot, domDepth + 1, nextIndent);
            } else {
              for (const child of frameRoot.children) {
                walk(child, domDepth + 1, nextIndent);
                if (truncated) return;
              }
              if (!interactiveOnly && frameRoot.children.length === 0) {
                const own = directOwnText(frameRoot);
                if (own && own.length >= 2) pushLine(nextIndent, `text ${JSON.stringify(own)}`);
              }
            }
          }
        } catch (_) {}
        return;
      }

      const role = implicitRole(node);
      const interactive = isInteractive(node, role);
      const name = accessibleName(node, role);

      let emitted = false;
      let consumedAllChildren = false;
      if (interactive) {
        refCounter += 1;
        const ref = `@e${refCounter}`;
        globalThis.__hopAgent.refs.set(ref, new WeakRef(node));
        const label = role || node.tagName.toLowerCase();
        const attrs = elementAnnotations(node, role);
        const namePart = name ? ` ${JSON.stringify(name)}` : '';
        const attrPart = attrs.length ? ` (${attrs.join(', ')})` : '';
        pushLine(interactiveOnly ? 0 : indentDepth, `${label}${namePart} [${ref}]${attrPart}`);
        emitted = true;
      } else if (!interactiveOnly) {
        if (role && LANDMARK_ROLES.has(role)) {
          const attrs = elementAnnotations(node, role);
          let effectiveName = name;
          if (!effectiveName && role === 'listitem' && node.children.length === 0 && !node.shadowRoot) {
            effectiveName = __hop.normalizeText(node.innerText || node.textContent || '', 160);
            if (effectiveName) consumedAllChildren = true;
          }
          const namePart = effectiveName ? ` ${JSON.stringify(effectiveName)}` : '';
          const attrPart = attrs.length ? ` (${attrs.join(', ')})` : '';
          const ownText = (!consumedAllChildren && !effectiveName) ? directOwnText(node) : '';
          const hasOwnText = ownText && ownText.length >= 2;
          if (namePart || attrPart || ['navigation', 'main', 'form', 'dialog', 'alertdialog', 'alert', 'table', 'list', 'article'].includes(role) || (role === 'listitem' && hasOwnText)) {
            if (role === 'listitem' && !namePart && !attrPart && hasOwnText) {
              pushLine(indentDepth, `listitem ${JSON.stringify(ownText)}`);
            } else {
              pushLine(indentDepth, `${role}${namePart}${attrPart}`);
              if (hasOwnText) {
                pushLine(indentDepth + 1, `text ${JSON.stringify(ownText)}`);
              }
            }
            emitted = true;
          } else if (hasOwnText) {
            pushLine(indentDepth, `text ${JSON.stringify(ownText)}`);
            emitted = true;
          }
        } else {
          const own = directOwnText(node);
          if (own && own.length >= 2) {
            pushLine(indentDepth, `text ${JSON.stringify(own)}`);
            emitted = true;
          }
        }
      }

      if (consumedAllChildren) return;

      // Leaf interactive controls (buttons/links/headings/inputs) already fold their text into accessibleName,
      // except containers like dialog/form/menu or shadow hosts that may hold nested interactive elements.
      const nextDOMDepth = domDepth + 1;
      const nextIndent = emitted ? indentDepth + 1 : indentDepth;
      const isSimpleLeaf = (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'OPTION' || tag === 'IMG');
      if (isSimpleLeaf) return;

      if (node.shadowRoot) {
        for (const child of node.shadowRoot.children) {
          walk(child, nextDOMDepth, nextIndent);
          if (truncated) return;
        }
        // Rendered light-DOM children of a shadow host are projected through <slot> above;
        // unslotted light-DOM children are not rendered by the browser.
        return;
      }

      // Skip recursing into leaf links/buttons/headings if they contain no interactive descendants.
      if (emitted && (role === 'heading' || role === 'link' || role === 'button')) {
        const hasNestedInteractive = node.querySelector && node.querySelector('a[href],button,input,textarea,select,[role],[tabindex]');
        if (!hasNestedInteractive) return;
      }

      for (const child of node.children) {
        walk(child, nextDOMDepth, nextIndent);
        if (truncated) return;
      }
    }

    walk(root, 0, 0);
    if (truncated) {
      lines.push(`... [truncated at ${maxChars} chars; narrow with -i, --selector, or --depth]`);
    }

    return {
      ok: true,
      url: location.href,
      title: document.title || '',
      tree: lines.join('\n'),
      refsCount: refCounter,
      truncated,
      isPDF: isPDFDoc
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
    const common = { bubbles: true, cancelable: true, composed: true, view: win, clientX: cx, clientY: cy, button: btn, buttons: [1, 4, 2][btn] };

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
      const doc = el.ownerDocument || document;
      let inserted = false;
      let beforeInputPrevented = false;
      const onBeforeInput = (ev) => {
        if (ev && ev.defaultPrevented) beforeInputPrevented = true;
      };
      doc.addEventListener('beforeinput', onBeforeInput);
      try {
        const range = doc.createRange();
        range.selectNodeContents(el);
        const sel = win.getSelection();
        if (sel) {
          sel.removeAllRanges();
          sel.addRange(range);
        }
        if (value === '') {
          inserted = doc.execCommand('delete', false);
        } else {
          inserted = doc.execCommand('insertText', false, value);
        }
      } catch (_) {
        inserted = false;
      } finally {
        doc.removeEventListener('beforeinput', onBeforeInput);
      }
      if (!inserted && !beforeInputPrevented) {
        // Yield a microtask so frameworks that apply edits asynchronously after beforeinput settle first.
        await Promise.resolve();
        if ((el.textContent || '') !== value) {
          el.textContent = value;
          el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: value, inputType: 'insertReplacementText' }));
        }
      }
      return { ok: true, valueLength: String(value).length, usedExecCommand: inserted || beforeInputPrevented };
    }

    return { ok: false, code: 'invalid_params', message: `Element <${tag.toLowerCase()}> is not fillable` };
    """#

    static let typeScript = helpers + #"""
    const el = __hop.deepestActiveElement(document);
    const tag = el ? el.tagName : '';
    // With nothing focused, the page's body stands in for it.
    if (!el || (['BODY', 'HTML', 'IFRAME', 'FRAME'].includes(tag) && !el.isContentEditable)) {
      return { ok: false, code: 'not_found', message: 'No focused element to type into' };
    }
    if (el.disabled || el.readOnly) {
      return { ok: false, code: 'invalid_params', message: 'Focused element is disabled or read-only' };
    }
    // Any other element may read the keys itself.
    const takesText = tag === 'INPUT' ? ['text', 'search', 'url', 'tel', 'email', 'password', 'number'].includes(el.type)
      : el.isContentEditable || !['BUTTON', 'A', 'SELECT'].includes(tag);
    if (!takesText) {
      return { ok: false, code: 'invalid_params', message: 'Focused element does not take text' };
    }
    const win = el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
    const isInput = tag === 'INPUT' || tag === 'TEXTAREA';

    for (const ch of Array.from(text)) {
      const meta = __hop.keyEventMeta(ch, false);
      const kdOpts = {
        key: ch,
        code: meta.code,
        keyCode: meta.keyCode,
        which: meta.which,
        shiftKey: meta.shiftKey,
        bubbles: true,
        cancelable: true,
        composed: true,
        view: win
      };
      const kd = new KeyboardEvent('keydown', kdOpts);
      const allowed = el.dispatchEvent(kd);
      let kpAllowed = true;
      if (allowed && meta.keypress) {
        const kp = new KeyboardEvent('keypress', {
          key: ch,
          code: meta.code,
          keyCode: meta.charCode,
          charCode: meta.charCode,
          which: meta.charCode,
          shiftKey: meta.shiftKey,
          bubbles: true,
          cancelable: true,
          composed: true,
          view: win
        });
        kpAllowed = el.dispatchEvent(kp);
      }
      if (allowed && kpAllowed) {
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
          const doc = el.ownerDocument || document;
          let inserted = false;
          let beforeInputPrevented = false;
          const prevText = el.textContent || '';
          const onBeforeInput = (ev) => {
            if (ev && ev.defaultPrevented) beforeInputPrevented = true;
          };
          doc.addEventListener('beforeinput', onBeforeInput);
          try {
            const sel = win.getSelection();
            if (sel && (sel.rangeCount === 0 || !el.contains(sel.anchorNode))) {
              const range = doc.createRange();
              range.selectNodeContents(el);
              range.collapse(false);
              sel.removeAllRanges();
              sel.addRange(range);
            }
            inserted = doc.execCommand('insertText', false, ch);
          } catch (_) {
            inserted = false;
          } finally {
            doc.removeEventListener('beforeinput', onBeforeInput);
          }
          if (!inserted && !beforeInputPrevented) {
            await Promise.resolve();
            if ((el.textContent || '') === prevText) {
              el.textContent = prevText + ch;
              el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: ch, inputType: 'insertText' }));
            }
          }
        }
      }
      el.dispatchEvent(new KeyboardEvent('keyup', kdOpts));
    }
    return { ok: true, typed: text.length };
    """#

    static let pressScript = helpers + #"""
    const el = __hop.deepestActiveElement(document) || document.body || document.documentElement;
    const win = el && el.ownerDocument && el.ownerDocument.defaultView ? el.ownerDocument.defaultView : window;
    let ctrlKey = false, altKey = false, shiftKey = false, metaKey = false;
    let remaining = String(keySpec || '').trim();
    if (!remaining) {
      return { ok: false, code: 'invalid_params', message: 'Key specification is empty' };
    }
    while (remaining !== '+') {
      const plusIdx = remaining.indexOf('+');
      if (plusIdx === -1) break;
      const mod = remaining.slice(0, plusIdx).trim().toLowerCase();
      const rest = remaining.slice(plusIdx + 1).trim();
      if (!rest) {
        return { ok: false, code: 'invalid_params', message: `Invalid key specification '${keySpec}'` };
      }
      if (mod === 'cmd' || mod === 'meta' || mod === 'command') metaKey = true;
      else if (mod === 'ctrl' || mod === 'control') ctrlKey = true;
      else if (mod === 'alt' || mod === 'opt' || mod === 'option') altKey = true;
      else if (mod === 'shift') shiftKey = true;
      else return { ok: false, code: 'invalid_params', message: `Unknown modifier '${remaining.slice(0, plusIdx).trim()}' in key '${keySpec}'` };
      remaining = rest;
    }
    const mainKey = remaining;
    const aliases = {
      'enter': 'Enter', 'return': 'Enter', 'esc': 'Escape', 'escape': 'Escape',
      'tab': 'Tab', 'space': ' ', 'backspace': 'Backspace', 'delete': 'Delete',
      'up': 'ArrowUp', 'arrowup': 'ArrowUp', 'down': 'ArrowDown', 'arrowdown': 'ArrowDown',
      'left': 'ArrowLeft', 'arrowleft': 'ArrowLeft', 'right': 'ArrowRight', 'arrowright': 'ArrowRight',
      'home': 'Home', 'end': 'End', 'pageup': 'PageUp', 'pagedown': 'PageDown'
    };
    const key = aliases[mainKey.toLowerCase()] || mainKey;
    const meta = __hop.keyEventMeta(key, shiftKey);
    const effectiveShift = shiftKey || meta.shiftKey;
    const opts = {
      key,
      code: meta.code,
      keyCode: meta.keyCode,
      which: meta.which,
      ctrlKey,
      altKey,
      shiftKey: effectiveShift,
      metaKey,
      bubbles: true,
      cancelable: true,
      composed: true,
      view: win
    };
    const allowed = el.dispatchEvent(new KeyboardEvent('keydown', opts));
    let kpAllowed = true;
    if (allowed && meta.keypress && !metaKey && !ctrlKey && !altKey) {
      kpAllowed = el.dispatchEvent(new KeyboardEvent('keypress', {
        ...opts,
        keyCode: meta.charCode,
        charCode: meta.charCode,
        which: meta.charCode
      }));
    }
    if (allowed && kpAllowed && !metaKey && !ctrlKey && !altKey) {
      if (key === 'Enter') {
        if (el.tagName === 'TEXTAREA') {
          if (!el.disabled && !el.readOnly) {
            const desc = Object.getOwnPropertyDescriptor(win.HTMLTextAreaElement.prototype, 'value');
            const cur = el.value || '';
            const start = typeof el.selectionStart === 'number' ? el.selectionStart : cur.length;
            const end = typeof el.selectionEnd === 'number' ? el.selectionEnd : cur.length;
            const maxLen = typeof el.maxLength === 'number' && el.maxLength >= 0 ? el.maxLength : -1;
            const next = cur.slice(0, start) + '\n' + cur.slice(end);
            if (maxLen < 0 || next.length <= maxLen) {
              if (desc && desc.set) desc.set.call(el, next);
              else el.value = next;
              try { el.setSelectionRange(start + 1, start + 1); } catch (_) {}
              el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: '\n', inputType: 'insertLineBreak' }));
            }
          }
        } else if (el.isContentEditable) {
          const doc = el.ownerDocument || document;
          try {
            if (shiftKey) {
              doc.execCommand('insertLineBreak', false);
            } else if (!doc.execCommand('insertParagraph', false)) {
              doc.execCommand('insertLineBreak', false);
            }
          } catch (_) {}
        } else if (el.tagName === 'INPUT' && el.form && !el.disabled) {
          if (typeof el.form.requestSubmit === 'function') el.form.requestSubmit();
          else el.form.submit();
        } else if ((el.tagName === 'BUTTON' || el.tagName === 'A') && !el.disabled) {
          el.click();
        }
      } else if (key === 'Backspace') {
        if ((el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') && !el.disabled && !el.readOnly) {
          const cur = el.value || '';
          if (cur.length > 0) {
            const proto = el.tagName === 'INPUT' ? win.HTMLInputElement.prototype : win.HTMLTextAreaElement.prototype;
            const desc = Object.getOwnPropertyDescriptor(proto, 'value');
            const start = typeof el.selectionStart === 'number' ? el.selectionStart : cur.length;
            const end = typeof el.selectionEnd === 'number' ? el.selectionEnd : cur.length;
            let next, caret;
            if (start !== end) {
              next = cur.slice(0, start) + cur.slice(end);
              caret = start;
            } else if (start > 0) {
              next = cur.slice(0, start - 1) + cur.slice(start);
              caret = start - 1;
            } else {
              next = cur;
              caret = 0;
            }
            if (next !== cur) {
              if (desc && desc.set) desc.set.call(el, next);
              else el.value = next;
              try { el.setSelectionRange(caret, caret); } catch (_) {}
              el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'deleteContentBackward' }));
            }
          }
        } else if (el.isContentEditable) {
          try { (el.ownerDocument || document).execCommand('delete', false); } catch (_) {}
        }
      } else if (key === 'Delete') {
        if ((el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') && !el.disabled && !el.readOnly) {
          const cur = el.value || '';
          if (cur.length > 0) {
            const proto = el.tagName === 'INPUT' ? win.HTMLInputElement.prototype : win.HTMLTextAreaElement.prototype;
            const desc = Object.getOwnPropertyDescriptor(proto, 'value');
            const start = typeof el.selectionStart === 'number' ? el.selectionStart : cur.length;
            const end = typeof el.selectionEnd === 'number' ? el.selectionEnd : cur.length;
            let next = cur;
            if (start !== end) {
              next = cur.slice(0, start) + cur.slice(end);
            } else if (start < cur.length) {
              next = cur.slice(0, start) + cur.slice(start + 1);
            }
            if (next !== cur) {
              if (desc && desc.set) desc.set.call(el, next);
              else el.value = next;
              try { el.setSelectionRange(start, start); } catch (_) {}
              el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'deleteContentForward' }));
            }
          }
        } else if (el.isContentEditable) {
          try { (el.ownerDocument || document).execCommand('forwardDelete', false); } catch (_) {}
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

    function extractDocText(doc, depth) {
      if (!doc || depth > 6) return '';
      const parts = [];
      if (doc.body && doc.body.tagName !== 'FRAMESET') {
        const t = (doc.body.innerText || '').trim();
        if (t) parts.push(t);
      }
      const frames = doc.querySelectorAll ? doc.querySelectorAll('iframe, frame') : [];
      for (const fr of frames) {
        if (!__hop.isVisible(fr)) continue;
        try {
          const childDoc = fr.contentDocument;
          if (!childDoc || childDoc === doc) continue;
          const childText = extractDocText(childDoc, depth + 1);
          if (childText) parts.push(childText);
        } catch (_) {}
      }
      return parts.join('\n\n');
    }

    const isPDFDoc = document.contentType === 'application/pdf';
    const rawText = extractDocText(document, 0);
    const out = cleanText(rawText, maxChars);
    return { ok: true, mode: isPDFDoc && !out.text ? 'pdf' : 'plain', isPDF: isPDFDoc, title: document.title || '', url: location.href, ...out };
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
      // While someone has taken the tab back, nothing is kept, nor is a request under way at either end of that.
      let recording = true;
      let holds = 0;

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

      function formatError(err, fallbackMsg) {
        if (!err || typeof err !== 'object') return String(fallbackMsg || err || 'Uncaught error');
        const name = err.name ? String(err.name) : '';
        const message = err.message ? String(err.message) : '';
        const header = (name && message) ? (name + ': ' + message) : (message || name || fallbackMsg || 'Uncaught error');
        const stack = err.stack ? String(err.stack).trim() : '';
        if (!stack) return header;
        return stack.indexOf(header) === 0 ? stack : (header + '\n' + stack);
      }

      // Lightweight, side-effect-free formatter (avoids calling arbitrary page `toJSON` traps).
      function formatArg(a) {
        if (a === null) return 'null';
        if (a === undefined) return 'undefined';
        const t = typeof a;
        if (t === 'string') return a;
        if (t === 'number' || t === 'boolean' || t === 'bigint' || t === 'symbol') return String(a);
        if (t === 'function') return '[Function ' + (a.name || 'anonymous') + ']';
        if (a instanceof Error) return formatError(a, String(a));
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
          if (enabled && recording) {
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
        if (!enabled || !recording) return;
        try {
          const fallback = ev.message || 'Uncaught error';
          const msg = ev.error ? formatError(ev.error, fallback) : fallback;
          pushCapped(consoleBuf, { ts: Date.now() / 1000, level: 'error', text: clip(msg) });
        } catch (_) {}
      };
      window.addEventListener('error', onError);

      const onRejection = (ev) => {
        if (!enabled || !recording) return;
        try {
          const r = ev.reason;
          const msg = r instanceof Error ? formatError(r, String(r)) : formatArg(r);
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
          const startedIn = recording ? holds : -1;
          inflight += 1;
          return origFetch(input, init).then(
            (res) => {
              inflight = Math.max(0, inflight - 1);
              if (enabled && recording && startedIn === holds) {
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
              if (enabled && recording && startedIn === holds) {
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
          const startedIn = recording ? holds : -1;
          let done = false;
          inflight += 1;
          const finish = (errMsg) => {
            if (done) return;
            done = true;
            inflight = Math.max(0, inflight - 1);
            if (!enabled || !recording || startedIn !== holds) return;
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
          record(on) {
            if (!on && recording) holds += 1;
            recording = on;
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

    static let recordDebugScript = #"""
    const diag = window[Symbol.for('sh.amr.hop.agentDiag')];
    if (diag && typeof diag.record === 'function') diag.record(on);
    return true;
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

    // MARK: - Experimental WebMCP (navigator.modelContext / document.modelContext)

    /// Lightweight opt-in WebMCP polyfill shim (runs ONLY in headless sessions or explicitly enabled
    /// agent tabs; never injected on normal Hop tabs; registers ZERO WKScriptMessageHandlers).
    static let webMCPShimScript = #"""
    (function () {
      const KEY = Symbol.for('sh.amr.hop.webmcp');
      if (window[KEY]) return;
      if (navigator.modelContext || document.modelContext) return;

      const MAX_TOOLS = 100;
      const MAX_SCHEMA_BYTES = 16 * 1024;
      const MAX_TOTAL_SCHEMA_BYTES = 256 * 1024;
      const jsonStringify = JSON.stringify;
      const jsonParse = JSON.parse;
      const objFreeze = Object.freeze;
      const isArr = Array.isArray;
      const MapCtor = Map;
      const PromiseCtor = Promise;
      const setTimer = window.setTimeout.bind(window);
      const clearTimer = window.clearTimeout.bind(window);

      const tools = new MapCtor();
      let totalSchemaBytes = 0;
      const clip = (s, n) => {
        const str = String(s || '').trim();
        return str.length > n ? str.slice(0, n - 1) + '…' : str;
      };

      function registerOne(def) {
        if (!def || typeof def !== 'object') throw new TypeError('Tool definition must be an object');
        const name = String(def.name || '').trim();
        if (!name || name.length > 128) throw new TypeError('Invalid WebMCP tool name');
        if (typeof def.execute !== 'function') throw new TypeError('WebMCP tool must provide an execute() function');
        const existing = tools.get(name);
        if (!existing && tools.size >= MAX_TOOLS) {
          throw new RangeError('Maximum WebMCP tools limit reached');
        }
        let schema = { type: 'object', properties: {} };
        let schemaBytes = 33;
        if (def.inputSchema && typeof def.inputSchema === 'object') {
          let raw = '';
          try {
            raw = jsonStringify(def.inputSchema) || '';
          } catch (_) {
            throw new TypeError('WebMCP tool inputSchema must be JSON-serializable');
          }
          if (raw.length > MAX_SCHEMA_BYTES) {
            throw new RangeError(`WebMCP tool inputSchema exceeds ${MAX_SCHEMA_BYTES}-byte limit`);
          }
          if (raw) {
            schema = jsonParse(raw);
            schemaBytes = raw.length;
          }
        }
        const nextTotal = totalSchemaBytes - (existing ? existing.schemaBytes : 0) + schemaBytes;
        if (nextTotal > MAX_TOTAL_SCHEMA_BYTES) {
          throw new RangeError(`Total WebMCP inputSchema size exceeds ${MAX_TOTAL_SCHEMA_BYTES}-byte limit`);
        }
        totalSchemaBytes = nextTotal;
        tools.set(name, {
          name,
          description: clip(def.description || '', 500),
          inputSchema: schema,
          schemaBytes,
          execute: def.execute
        });
      }

      const context = objFreeze({
        registerTool(def) {
          registerOne(def);
        },
        unregisterTool(name) {
          const key = String(name || '');
          const existing = tools.get(key);
          if (existing) {
            totalSchemaBytes = Math.max(0, totalSchemaBytes - existing.schemaBytes);
            tools.delete(key);
          }
        },
        provideContext(opts) {
          tools.clear();
          totalSchemaBytes = 0;
          const list = opts && isArr(opts.tools) ? opts.tools : [];
          for (const def of list) registerOne(def);
        },
        clearContext() {
          tools.clear();
          totalSchemaBytes = 0;
        }
      });

      try {
        Object.defineProperty(navigator, 'modelContext', {
          value: context,
          enumerable: false,
          configurable: true
        });
      } catch (_) {}
      try {
        Object.defineProperty(document, 'modelContext', {
          value: context,
          enumerable: false,
          configurable: true
        });
      } catch (_) {}

      Object.defineProperty(window, KEY, {
        enumerable: false,
        configurable: true,
        value: objFreeze({
          list() {
            const out = [];
            for (const t of tools.values()) {
              out.push({
                name: t.name,
                description: t.description,
                kind: 'imperative',
                inputSchema: t.inputSchema
              });
            }
            return out;
          },
          async call(name, args, timeoutMs) {
            const t = tools.get(String(name || ''));
            if (!t) return { ok: false, code: 'not_found', message: `WebMCP tool '${name}' is not registered` };
            const boundedMs = (typeof timeoutMs === 'number' && isFinite(timeoutMs))
              ? Math.max(500, Math.min(300000, Math.floor(timeoutMs)))
              : 15000;
            let timerId = null;
            try {
              const execPromise = PromiseCtor.resolve().then(() => t.execute(args && typeof args === 'object' ? args : {}));
              const timeoutPromise = new PromiseCtor((_, reject) => {
                timerId = setTimer(() => reject(new Error(`__HOP_WEBMCP_TIMEOUT__:${boundedMs}`)), boundedMs);
              });
              const res = await PromiseCtor.race([execPromise, timeoutPromise]);
              let safe = null;
              try {
                const json = jsonStringify(res);
                if (json && json.length > 65536) {
                  safe = json.slice(0, 65536) + '… [truncated]';
                } else if (json !== undefined) {
                  safe = jsonParse(json);
                }
              } catch (_) {
                safe = String(res);
              }
              return { ok: true, result: safe };
            } catch (err) {
              const msg = String(err && err.message ? err.message : err);
              if (msg.startsWith('__HOP_WEBMCP_TIMEOUT__:')) {
                return { ok: false, code: 'timeout', message: `WebMCP tool '${name}' timed out after ${boundedMs}ms` };
              }
              return { ok: false, code: 'js_error', message: msg };
            } finally {
              if (timerId !== null) clearTimer(timerId);
            }
          },
          disable() {
            tools.clear();
            totalSchemaBytes = 0;
            try { if (navigator.modelContext === context) delete navigator.modelContext; } catch (_) {}
            try { if (document.modelContext === context) delete document.modelContext; } catch (_) {}
            try { delete window[KEY]; } catch (_) {}
          }
        })
      });
    })();
    """#

    static let disableWebMCPShimScript = #"""
    const bridge = window[Symbol.for('sh.amr.hop.webmcp')];
    if (bridge && typeof bridge.disable === 'function') bridge.disable();
    return true;
    """#

    /// Lists imperative tools registered on `window[Symbol.for('sh.amr.hop.webmcp')]` (runs in `.page`).
    static let listImperativeWebMCPToolsScript = #"""
    const bridge = window[Symbol.for('sh.amr.hop.webmcp')];
    if (!bridge || typeof bridge.list !== 'function') return [];
    const MAX_TOOLS = 100;
    const MAX_SCHEMA_BYTES = 16 * 1024;
    const MAX_TOTAL_BYTES = 256 * 1024;
    let timerId = null;
    try {
      const listPromise = Promise.resolve().then(() => bridge.list());
      const timeoutPromise = new Promise((_, reject) => {
        timerId = setTimeout(() => reject(new Error('timeout')), 2000);
      });
      const raw = await Promise.race([listPromise, timeoutPromise]);
      if (!Array.isArray(raw)) return [];
      const out = [];
      let totalBytes = 0;
      for (const item of raw.slice(0, MAX_TOOLS)) {
        if (!item || typeof item !== 'object') continue;
        const name = String(item.name || '').trim();
        if (!name || name.length > 128) continue;
        let schema = { type: 'object', properties: {} };
        let schemaLen = 33;
        if (item.inputSchema && typeof item.inputSchema === 'object') {
          try {
            const json = JSON.stringify(item.inputSchema);
            if (json && json.length <= MAX_SCHEMA_BYTES) {
              schema = JSON.parse(json);
              schemaLen = json.length;
            }
          } catch (_) {}
        }
        if (totalBytes + schemaLen > MAX_TOTAL_BYTES) break;
        totalBytes += schemaLen;
        out.push({
          name,
          description: String(item.description || '').slice(0, 500),
          kind: 'imperative',
          inputSchema: schema
        });
      }
      return out;
    } catch (_) {
      return [];
    } finally {
      if (timerId !== null) clearTimeout(timerId);
    }
    """#

    /// Invokes an imperative WebMCP tool by name with JSON arguments (runs in `.page`).
    static let callImperativeWebMCPToolScript = #"""
    const bridge = window[Symbol.for('sh.amr.hop.webmcp')];
    if (!bridge || typeof bridge.call !== 'function') {
      return { ok: false, code: 'not_found', message: 'No imperative WebMCP tools registered on this page' };
    }
    const ms = (typeof timeoutMs === 'number' && isFinite(timeoutMs))
      ? Math.max(500, Math.min(300000, Math.floor(timeoutMs)))
      : 15000;
    let timerId = null;
    try {
      const callPromise = Promise.resolve().then(() => bridge.call(toolName, toolArgs, ms));
      const timeoutPromise = new Promise((_, reject) => {
        timerId = setTimeout(() => reject(new Error(`__HOP_WEBMCP_TIMEOUT__:${ms}`)), ms);
      });
      return await Promise.race([callPromise, timeoutPromise]);
    } catch (err) {
      const msg = String(err && err.message ? err.message : err);
      if (msg.startsWith('__HOP_WEBMCP_TIMEOUT__:')) {
        return { ok: false, code: 'timeout', message: `WebMCP tool '${toolName}' timed out after ${ms}ms` };
      }
      return { ok: false, code: 'js_error', message: msg };
    } finally {
      if (timerId !== null) clearTimeout(timerId);
    }
    """#

    /// Discovers declarative WebMCP HTML forms (`<form toolname="...">`) in `hop-agent` world
    /// (requires ZERO `.page`-world scripts).
    static let listDeclarativeWebMCPToolsScript = helpers + #"""
    const clip = (s, n) => {
      const str = String(s || '').replace(/\s+/g, ' ').trim();
      return str.length > n ? str.slice(0, n - 1) + '…' : str;
    };
    const IGNORED_TYPES = new Set(['submit', 'button', 'reset', 'hidden', 'image', 'file']);
    const forms = [];
    function collect(root) {
      root.querySelectorAll('form[toolname]').forEach(f => forms.push(f));
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
      let node = walker.nextNode();
      while (node) {
        if (node.shadowRoot) collect(node.shadowRoot);
        node = walker.nextNode();
      }
    }
    collect(document);

    const out = [];
    for (const form of forms.slice(0, 100)) {
      const name = (form.getAttribute('toolname') || '').trim();
      if (!name) continue;
      const description = clip(form.getAttribute('tooldescription') || form.getAttribute('aria-label') || '', 500);
      const autosubmit = form.hasAttribute('toolautosubmit');
      const props = {};
      const required = [];
      const radioOptions = new Map();
      const controls = form.querySelectorAll('input[name], textarea[name], select[name]');
      for (const el of controls) {
        if (el.disabled || el.readOnly) continue;
        const paramName = el.getAttribute('name');
        if (!paramName) continue;
        const typeAttr = el.tagName === 'INPUT' ? (el.getAttribute('type') || 'text').toLowerCase() : el.tagName.toLowerCase();
        if (IGNORED_TYPES.has(typeAttr)) continue;

        let label = el.getAttribute('toolparamdescription') || el.getAttribute('aria-label') || el.getAttribute('placeholder') || '';
        if (!label && el.id) {
          const lbl = (form.ownerDocument || document).querySelector(`label[for="${CSS.escape(el.id)}"]`);
          if (lbl) label = lbl.textContent || '';
        }

        if (typeAttr === 'radio') {
          let entry = radioOptions.get(paramName);
          if (!entry) {
            entry = { values: [], description: label, required: false };
            radioOptions.set(paramName, entry);
          }
          if (!entry.values.includes(el.value)) entry.values.push(el.value);
          if (!entry.description && label) entry.description = label;
          if (el.required) entry.required = true;
          continue;
        }

        let schemaType = 'string';
        if (typeAttr === 'checkbox') schemaType = 'boolean';
        else if (typeAttr === 'number' || typeAttr === 'range') schemaType = 'number';
        const prop = { type: schemaType };
        if (label) prop.description = clip(label, 200);
        if (el.tagName === 'SELECT') {
          prop.enum = Array.from(el.options).filter(o => !o.disabled).map(o => o.value);
        }
        props[paramName] = prop;
        if (el.required && !required.includes(paramName)) required.push(paramName);
      }
      for (const [paramName, entry] of radioOptions.entries()) {
        const prop = { type: 'string', enum: entry.values };
        if (entry.description) prop.description = clip(entry.description, 200);
        props[paramName] = prop;
        if (entry.required && !required.includes(paramName)) required.push(paramName);
      }
      const inputSchema = { type: 'object', properties: props };
      if (required.length > 0) inputSchema.required = required;
      out.push({ name, description, kind: 'declarative', autosubmit, inputSchema });
    }
    return out;
    """#

    /// Fills (and submits only when `toolautosubmit` is present and valid) a declarative
    /// `<form toolname="...">` in `hop-agent` world.
    static let callDeclarativeWebMCPToolScript = helpers + #"""
    const IGNORED_TYPES = new Set(['submit', 'button', 'reset', 'hidden', 'image', 'file']);
    let targetForm = null;
    function findForm(root) {
      for (const f of root.querySelectorAll('form[toolname]')) {
        if ((f.getAttribute('toolname') || '').trim() === toolName) return f;
      }
      const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
      let node = walker.nextNode();
      while (node) {
        if (node.shadowRoot) {
          const hit = findForm(node.shadowRoot);
          if (hit) return hit;
        }
        node = walker.nextNode();
      }
      return null;
    }
    targetForm = findForm(document);
    if (!targetForm) {
      return { ok: false, code: 'not_found', message: `WebMCP tool '${toolName}' not found` };
    }

    // Build an explicit allowlist of declared writable fields so hidden/CSRF/file/disabled/unlisted
    // inputs can never be tampered with.
    const allowedFields = new Map();
    const controls = targetForm.querySelectorAll('input[name], textarea[name], select[name]');
    for (const el of controls) {
      if (el.disabled || el.readOnly) continue;
      const paramName = el.getAttribute('name');
      if (!paramName) continue;
      const typeAttr = el.tagName === 'INPUT' ? (el.getAttribute('type') || 'text').toLowerCase() : el.tagName.toLowerCase();
      if (IGNORED_TYPES.has(typeAttr)) continue;
      if (typeAttr === 'radio') {
        let group = allowedFields.get(paramName);
        if (!group || group.kind !== 'radio') {
          group = { kind: 'radio', elements: [] };
          allowedFields.set(paramName, group);
        }
        group.elements.push(el);
      } else {
        allowedFields.set(paramName, { kind: typeAttr, element: el });
      }
    }

    const win = targetForm.ownerDocument && targetForm.ownerDocument.defaultView ? targetForm.ownerDocument.defaultView : window;
    const args = (toolArgs && typeof toolArgs === 'object') ? toolArgs : {};
    const parseBool = (v) => {
      if (typeof v === 'boolean') return v;
      if (typeof v === 'number') return v !== 0;
      if (typeof v === 'string') {
        const s = v.trim().toLowerCase();
        if (s === 'false' || s === '0' || s === '' || s === 'no' || s === 'off') return false;
        if (s === 'true' || s === '1' || s === 'yes' || s === 'on') return true;
      }
      return Boolean(v);
    };

    // Pass 1: validate every argument before mutating any form field so invalid calls never leave the form half-filled.
    const planned = [];
    for (const [k, v] of Object.entries(args)) {
      const field = allowedFields.get(k);
      if (!field) {
        return { ok: false, code: 'invalid_params', message: `Parameter '${k}' is not a writable field on form '${toolName}'` };
      }
      if (field.kind === 'radio') {
        const wanted = v === null || v === undefined ? '' : String(v);
        const match = field.elements.find(r => r.value === wanted);
        if (!match) {
          return { ok: false, code: 'invalid_params', message: `Invalid option '${wanted}' for radio parameter '${k}'` };
        }
        planned.push({ key: k, kind: 'radio', element: match });
      } else if (field.kind === 'select') {
        const el = field.element;
        const wanted = v === null || v === undefined ? '' : String(v);
        const opt = Array.from(el.options).find(o => !o.disabled && (o.value === wanted || __hop.normalizeText(o.textContent) === wanted));
        if (!opt) {
          return { ok: false, code: 'invalid_params', message: `Invalid option '${wanted}' for select parameter '${k}'` };
        }
        planned.push({ key: k, kind: 'select', element: el, option: opt });
      } else if (field.kind === 'checkbox') {
        planned.push({ key: k, kind: 'checkbox', element: field.element, want: parseBool(v) });
      } else {
        const strVal = v === null || v === undefined ? '' : String(v);
        planned.push({ key: k, kind: 'text', element: field.element, strVal });
      }
    }

    // Pass 2: apply validated mutations cleanly.
    const filled = [];
    for (const item of planned) {
      if (item.kind === 'radio') {
        const match = item.element;
        if (!match.checked) {
          match.click();
          if (!match.checked) {
            match.checked = true;
            match.dispatchEvent(new Event('input', { bubbles: true }));
            match.dispatchEvent(new Event('change', { bubbles: true }));
          }
        }
        filled.push(item.key);
      } else if (item.kind === 'select') {
        const el = item.element;
        el.value = item.option.value;
        item.option.selected = true;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        filled.push(item.key);
      } else if (item.kind === 'checkbox') {
        const el = item.element;
        if (el.checked !== item.want) {
          el.click();
          if (el.checked !== item.want) {
            el.checked = item.want;
            el.dispatchEvent(new Event('input', { bubbles: true }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
        }
        filled.push(item.key);
      } else {
        const el = item.element;
        const proto = el.tagName === 'INPUT' ? win.HTMLInputElement.prototype : win.HTMLTextAreaElement.prototype;
        const desc = Object.getOwnPropertyDescriptor(proto, 'value');
        if (desc && desc.set) desc.set.call(el, item.strVal);
        else el.value = item.strVal;
        el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: item.strVal, inputType: 'insertReplacementText' }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        filled.push(item.key);
      }
    }

    const autoSubmit = targetForm.hasAttribute('toolautosubmit');
    if (!autoSubmit) {
      return { ok: true, result: { submitted: false, pendingUserSubmit: true, tool: toolName, filled } };
    }

    if (typeof targetForm.checkValidity === 'function' && !targetForm.checkValidity()) {
      const invalidFields = [];
      for (const el of targetForm.querySelectorAll(':invalid')) {
        const n = el.getAttribute('name') || el.id || el.tagName.toLowerCase();
        invalidFields.push(el.validationMessage ? `${n}: ${el.validationMessage}` : n);
      }
      return {
        ok: false,
        code: 'invalid_params',
        message: `Form '${toolName}' failed validation${invalidFields.length ? ` (${invalidFields.join('; ')})` : ''}`
      };
    }

    if (typeof targetForm.requestSubmit === 'function') {
      targetForm.requestSubmit();
    } else {
      targetForm.submit();
    }
    return { ok: true, result: { submitted: true, tool: toolName, filled } };
    """#
}
