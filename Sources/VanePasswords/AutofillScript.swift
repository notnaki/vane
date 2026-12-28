import vane

@MainActor enum AutofillScript {
    /// Injected in every frame. The main frame's copy owns its own document and every
    /// exact-same-origin descendant. A cross-origin https frame (a sign-in widget such as
    /// Apple's idmsa iframe) owns its own document the same way, so its credentials are
    /// only ever its own origin's; the native side authenticates it by WKFrameInfo, never
    /// by anything this script says. Opaque (sandboxed) and non-https frames own nothing.
    static let source = """
    (function () {
      if (window.__vaneFill) return;
      if (window !== window.top) {
        if (window.origin === 'null' || location.protocol !== 'https:') return;
        // An exact-same-origin parent's copy already handles this document.
        try {
          if (Object.getPrototypeOf(window.parent) !== null && window.parent.origin === window.origin) return;
        } catch (_) {}
      }
      var topWindow = window, topOrigin = window.origin, contexts = new Map(), recentContext = null;
      // A cross-origin frame's copy names itself in every message: native takes the origin
      // from WebKit, and this id (unreadable by any page) for which frame a dismiss is from.
      var frameCopy = window !== window.top ? Array.from(window.crypto.getRandomValues(new Uint32Array(4))).join('-') : null;
      // Named form controls can shadow even tagName, action and elements.
      // Keep the isolated world's native accessors instead of reading form properties.
      var elementLocalName = Object.getOwnPropertyDescriptor(Element.prototype, 'localName').get;
      var elementGetAttribute = Element.prototype.getAttribute;
      var documentDomain = Object.getOwnPropertyDescriptor(Document.prototype, 'domain').get;
      var formElements = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'elements').get;
      function isForm(el) {
        try { return elementLocalName.call(el) === 'form'; } catch (_) { return false; }
      }
      // ponytail: fail closed. A named control (current, or remembered by WebKit's past-names
      // map after a rename) can shadow any property read here: parentNode, assignedSlot,
      // getAttribute, querySelectorAll... A form whose property no longer returns the native
      // value is never trusted, rather than hardening each read.
      var shadowable = ['tagName', 'localName', 'nodeName', 'nodeType', 'elements', 'children', 'childNodes',
       'firstChild', 'parentNode', 'parentElement', 'previousSibling', 'nextSibling', 'assignedSlot',
       'getRootNode', 'shadowRoot', 'isConnected', 'ownerDocument', 'contains', 'getAttribute',
       'hasAttribute', 'attributes', 'querySelector', 'querySelectorAll', 'matches', 'closest',
       'getBoundingClientRect', 'getClientRects', 'offsetWidth', 'offsetHeight', 'offsetParent',
       'clientTop', 'clientLeft', 'inert', 'hidden', 'addEventListener', 'removeEventListener',
       'dispatchEvent'];
      // Named controls appear as own properties; the native value lives on the form's own
      // (per-frame, per-world) prototype chain, which the page cannot modify from its world.
      function clobbered(form) {
        try {
          return shadowable.some(function (name) {
            for (var proto = Object.getPrototypeOf(form); proto; proto = Object.getPrototypeOf(proto)) {
              var d = Object.getOwnPropertyDescriptor(proto, name);
              if (d) return form[name] !== (d.get ? d.get.call(form) : d.value);
            }
            return true;
          });
        } catch (_) { return true; }
      }
      // Follow only public open roots. Slots participate in ancestor visibility;
      // closed roots never become reachable, even through a previously cached field.
      function composedParent(el) {
        return el.assignedSlot || el.parentElement || (el.getRootNode && el.getRootNode().host) || null;
      }
      function deepActive(document) {
        var active = document.activeElement;
        while (active && active.shadowRoot && active.shadowRoot.activeElement)
          active = active.shadowRoot.activeElement;
        return active;
      }
      function accessibleWindow(candidate) {
        // WindowProxy [[GetPrototypeOf]] silently returns null when DOM access is
        // forbidden. contentDocument instead makes WebKit log a security error.
        try { return !!candidate && Object.getPrototypeOf(candidate) !== null; }
        catch (_) { return false; }
      }
      function exactOriginWindow(candidate) {
        if (!accessibleWindow(candidate)) return false;
        var origin = candidate.origin;
        return origin !== 'null' && origin === topOrigin;
      }
      function install(window) {
        var document;
        try {
          if (!accessibleWindow(window)) return;
          // document.domain can make another host or port DOM-accessible. Credentials
          // still require the exact serialized origin, including inherited srcdoc origins.
          if (window !== topWindow && !exactOriginWindow(window)) return;
          document = window.document;
        } catch (_) { return; }
        if (!document) return;
        if (contexts.has(document)) { contexts.get(document).ready(); return; }
        var documentID = Array.from(topWindow.crypto.getRandomValues(new Uint32Array(4))).join('-'), fields = new WeakMap(), fieldSerial = 0;
        var retired = false, paused = false, observer = null, discoveryTimer = null, tickTimer = null;
        var shadowListeners = new Map(), credentialListeners = [];
        var listeners = [];
        function listen(target, name, fn, capture) {
          target.addEventListener(name, fn, capture);
          listeners.push([target, name, fn, capture]);
        }
        function pauseDiscovery() {
          paused = true;
          if (observer) observer.disconnect();
          if (discoveryTimer !== null) clearTimeout(discoveryTimer);
          if (tickTimer !== null) clearInterval(tickTimer);
          tickTimer = null; discoveryTimer = null; pending = false; changed = []; forced = false;
          shadowListeners.forEach(function (entries, root) {
            entries.forEach(function (entry) { root.removeEventListener(entry[0], entry[1], true); });
          });
          shadowListeners.clear();
        }
        function dispose() {
          retired = true; pauseDiscovery();
          listeners.forEach(function (l) {
            // The stored WindowProxy may now target a foreign document. Its old
            // global owns those listeners; do not probe methods on the new one.
            if (l[0] === window && !accessibleWindow(window)) return;
            l[0].removeEventListener(l[1], l[2], l[3]);
          });
          listeners = []; passwords = []; lastPair = lastCapturePair = lastGeneration = usernameStep = submittedAttempt = formless = null;
          selectedAccounts = new WeakMap();
        }
        function attachedDocument() {
          if (retired) return false;
          try {
            if (!accessibleWindow(window) || !accessibleWindow(topWindow)) return false;
            if (window.document !== document || window.origin !== topOrigin || topWindow.origin !== topOrigin) return false;
            var child = window;
            while (child !== topWindow) {
              if (!exactOriginWindow(child)) return false;
              var parent = child.parent;
              if (!exactOriginWindow(parent)) return false;
              var frame = child.frameElement;
              if (!frame || !frame.isConnected || frame.contentWindow !== child) return false;
              child = parent;
            }
            return true;
          } catch (_) { return false; }
        }
        function liveDocument() {
          if (!attachedDocument()) return false;
          for (var child = window; child !== topWindow; child = child.parent) {
            if (!shown(child.frameElement)) return false;
          }
          return true;
        }
        function focusedFrame() {
          if (!attachedDocument()) return false;
          try {
            for (var child = window; child !== topWindow; child = child.parent)
              if (deepActive(child.parent.document) !== child.frameElement) return false;
            return true;
          } catch (_) { return false; }
        }
        function fieldID(field) {
          if (!field) return '-';
          if (!fields.has(field)) fields.set(field, String(++fieldSerial));
          return fields.get(field);
        }
        function token(p) {
          var field = p && (p.pass || p.user);
          if (!field) return null;
          return documentID + ':' + fieldID(field) + (p.pass ? ':password:' : ':username:') + fieldID(p.user || p.linkedUser);
        }
        // React and friends install their own value setter; assigning .value directly updates
        // the DOM but not the component state, and the site then submits an empty field.
        function setValue(el, v) {
          var d = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value');
          if (d && d.set) { d.set.call(el, v); } else { el.value = v; }
          el.dispatchEvent(new window.Event('input', { bubbles: true, composed: true }));
          el.dispatchEvent(new window.Event('change', { bubbles: true, composed: true }));
        }
        // The page's own overflow scrolls or clips at the window, not at the box that sets it:
        // under html, body { height: 100% } that box ends where the first screen does.
        function clips(el, style) {
          return /(hidden|clip|scroll|auto)/.test(style.overflow + style.overflowX + style.overflowY) && el.localName !== 'html' &&
            (el.localName !== 'body' || el.ownerDocument.defaultView.getComputedStyle(el.parentElement).overflow !== 'visible');
        }
        // `scrolled` also takes a field scrolled up or down out of sight: a sign-up's password
        // is, once its button is reached. Never one that no scrolling brings back.
        function shown(el, scrolled) {
          if (!attachedDocument()) return false;
          var view = el.ownerDocument.defaultView;
          if (!accessibleWindow(view)) return false;
          var r = el.getBoundingClientRect(), box = r, style = view.getComputedStyle(el);
          for (var parent = el; parent; parent = composedParent(parent)) {
            var tree = parent.getRootNode();
            if (tree.host && tree.host.shadowRoot !== tree) return false;
            var ps = parent.ownerDocument.defaultView.getComputedStyle(parent);
            if (parent.hidden || parent.inert || parent.getAttribute('aria-hidden') === 'true' ||
                ps.display === 'none' || ps.visibility !== 'visible' || Number(ps.opacity) === 0 ||
                ps.contentVisibility === 'hidden' || ps.clipPath !== 'none') return false;
            if (parent !== el && clips(parent, ps)) {
              var pr = parent.getBoundingClientRect(), scrolls = scrolled && /scroll|auto/.test(ps.overflowY);
              if (box.right <= pr.left || box.left >= pr.right) return false;
              if (scrolls ? box.bottom + parent.scrollTop <= pr.top : box.bottom <= pr.top || box.top >= pr.bottom) return false;
              if (scrolls) box = pr;
            }
          }
          if (box.right <= 0 || box.left >= window.innerWidth) return false;
          if (scrolled ? box.bottom + window.scrollY <= 0 : box.bottom <= 0 || box.top >= window.innerHeight) return false;
          return el.isConnected && r.width > 0 && r.height > 0 && el.getClientRects().length > 0 &&
            style.visibility === 'visible' && !el.closest('[inert],[aria-hidden="true"]');
        }
        function usableInput(el) {
          return !el.disabled && !el.readOnly && el.type !== 'hidden' && !oneTimeCode(el) && shown(el);
        }
        // Many sign-in steps mask the emailed or texted code as a password field without the
        // autocomplete token, and checkouts mask a card's security code: never a saved
        // password's field, nor one to save from. Nor is a box for a single character.
        function oneTimeCode(el) {
          if (el.maxLength === 1) return true;
          if (hasRole(el, 'one-time-code') || /(^|\\s)cc-/i.test(el.autocomplete || '')) return true;
          if (hasRole(el, 'current-password') || hasRole(el, 'new-password')) return false;
          // otpCode and cardCVV are words too.
          var name = (el.name + ' ' + el.id).replace(/([a-z])([A-Z])/g, '$1 $2').replace(/([A-Z])([A-Z][a-z])/g, '$1 $2');
          return /(^|[^a-z])(otp|totp|hotp|2fa|mfa|cvv|cvc)([^a-z]|$)|one.?time|security.?code|(sms|verify|verification|auth|authentication|authenticator|two.?factor).?(code|token)/i.test(name);
        }
        function hasRole(el, role) { return (el.autocomplete || '').toLowerCase().split(/\\s+/).includes(role); }
        // What the field holds: webauthn only adds passkeys to its list.
        function rolesOf(el) {
          return el.autocomplete.toLowerCase().split(/\\s+/).filter(function (r) { return r && r !== 'webauthn'; });
        }
        function usernameInput(el) {
          var roles = rolesOf(el);
          // A password shown as text can be named user[password]: never an account name.
          return ['text', 'email', 'tel'].includes(el.type) && !revealed(el) &&
            (!roles.length || roles.every(function (r) { return r === 'on' || r === 'off' || r === 'username' || r === 'email' || r.startsWith('section-'); })) &&
            !oneTimeCode(el) &&
            !/captcha|verification|confirm|search/i.test(el.name + ' ' + el.id) &&
            (el.type === 'email' || hasRole(el, 'username') || /user|login|email|account|identifier/i.test(el.name + ' ' + el.id));
        }
        // Sign-ins by phone, member or customer number, where nothing is named like a username.
        // Without it every account of such a site is saved nameless, each over the last.
        function phoneOrNumberInput(el) {
          var roles = rolesOf(el);
          return ['text', 'tel'].includes(el.type) && !revealed(el) && !oneTimeCode(el) &&
            roles.every(function (r) { return r === 'on' || r === 'off' || r === 'tel' || r === 'tel-national' || r.startsWith('section-'); }) &&
            !/captcha|verification|confirm|search|code|pin/i.test(el.name + ' ' + el.id) &&
            (roles.some(function (r) { return r.startsWith('tel'); }) || /phone|mobile|member|customer|(^|[^a-z])(uid|uname|usr)([^a-z]|$)/i.test(el.name + ' ' + el.id));
        }
        // A form that names its account in its own language, or not at all: Steam's ids are
        // generated. The text field before the password is then the account, as a guess. One that
        // has been a password field, shown as text by the page, never is.
        function unnamedInput(el) {
          return ['text', 'email', 'tel'].includes(el.type) && !el.readOnly && !el.disabled && !wasShown.has(el) && !oneTimeCode(el) &&
            rolesOf(el).every(function (r) { return r === 'on' || r === 'off' || r === 'email' || r.startsWith('section-'); }) &&
            !/captcha|verification|confirm|search|code|pin|(first|last|full|display|nick|company).?name/i.test(named(el));
        }
        function plainTextInput(el) {
          return !el.disabled && !el.readOnly && !revealed(el) && !oneTimeCode(el) &&
            /^(on|off|)$/i.test((el.autocomplete || '').trim()) &&
            !/captcha|verification|confirm|search|code|pin/i.test(el.name + ' ' + el.id);
        }
        // Bound each scan; exhausting a budget refuses discovery rather than pairing
        // controls from a partial tree. No prototype patches in the page's world, with one
        // narrow exception: Autofill.shadowHint wraps attachShadow, which no isolated-world
        // observer can see. Its hint is untrusted and only schedules the paced pass below, so
        // a page faking it gets one bounded scan, as any attribute change already causes.
        function deepQuery(root, selector) {
          var result = [], nodes = 0, roots = 0, exceeded = false;
          function visit(scope, depth) {
            if (++roots > 128 || depth > 32) { exceeded = true; return; }
            // Admit a bounded tree before allocating native selector results. Count
            // its light DOM up front; nested roots share the same total budget.
            var elements = [], walker = document.createTreeWalker(scope, 1), el;
            while ((el = walker.nextNode())) {
              if (++nodes > 20000) { exceeded = true; return; }
              elements.push(el);
            }
            // Match in WebKit once per tree instead of crossing into its selector
            // engine for every decorative element. '*' needs no matching.
            var matching = selector === '*' ? null : new Set(scope.querySelectorAll(selector));
            for (var el of elements) {
              if (exceeded) break;
              if (!matching || matching.has(el)) result.push(el);
              if (el.shadowRoot) visit(el.shadowRoot, depth + 1);
            }
          }
          visit(root, 0);
          if (exceeded) result = [];
          result.complete = !exceeded;
          return result;
        }
        function rootFor(el) {
          if (el.form) return el.form;
          for (var parent = composedParent(el); parent; parent = composedParent(parent))
            if (parent.matches('form,[role="form"],fieldset')) return parent;
          return el.getRootNode();
        }
        function composedOrder(a, b) {
          if (a === b) return 0;
          var left = [], right = [];
          for (var node = a; node; node = composedParent(node)) left.push(node);
          for (var node = b; node; node = composedParent(node)) right.push(node);
          while (left.length && right.length && left[left.length - 1] === right[right.length - 1]) {
            left.pop(); right.pop();
          }
          if (!left.length) return -1;
          if (!right.length) return 1;
          var order = left[left.length - 1].compareDocumentPosition(right[right.length - 1]);
          return order & 4 ? -1 : (order & 2 ? 1 : 0);
        }
        function inputsFor(root) {
          var inputs = deepQuery(root, 'input');
          if (!inputs.complete) return [];
          // Include native form= associations outside the form's physical subtree.
          if (isForm(root)) {
            if (formElements.call(root).length > 20000) return [];
            var included = new Set(inputs);
            Array.from(formElements.call(root)).forEach(function (el) {
              if (el.localName === 'input' && !included.has(el)) { inputs.push(el); included.add(el); }
            });
            if (inputs.length > 20000) return [];
          }
          return inputs.filter(function (el) { return rootFor(el) === root; }).sort(composedOrder);
        }
        // action="javascript:void(0)", where the page's script does the sending, goes nowhere else.
        function ownTarget(url) {
          return url.protocol === 'javascript:' || (url.origin === topOrigin && url.protocol === 'https:');
        }
        function safeRoot(root) {
          try {
            // A form= control may live outside its native form and be slotted into
            // a different composed form. Inspect both routes, including external
            // controls, before discovery, capture, generation and each secret write.
            var forms = [], starts = [root], visited = new Set();
            if (isForm(root)) {
              if (formElements.call(root).length > 20000) return false;
              starts = starts.concat(Array.from(formElements.call(root)));
            }
            for (var start of starts) {
              for (var parent = start; parent; parent = composedParent(parent)) {
                if (visited.has(parent)) break;
                visited.add(parent);
                if (visited.size > 20000) return false;
                if (!isForm(parent)) continue;
                var nested = deepQuery(parent, 'form');
                if (!nested.complete) return false;
                forms.push(parent); forms = forms.concat(nested);
              }
            }
            return Array.from(new Set(forms)).every(function (form) {
              if (formElements.call(form).length > 20000 || clobbered(form)) return false;
              var action = new URL(elementGetAttribute.call(form, 'action') || document.baseURI, document.baseURI);
              if (!ownTarget(action)) return false;
              var overrides = deepQuery(form, '[formaction]');
              if (!overrides.complete) return false;
              overrides = overrides.concat(Array.from(formElements.call(form)).filter(function (el) { return el.hasAttribute('formaction'); }));
              return overrides.every(function (button) {
                var override = new URL(button.getAttribute('formaction') || document.baseURI, document.baseURI);
                return ownTarget(override);
              });
            });
          } catch (_) { return false; }
        }
        // Some sites mark their sign-in's own password as a new one, only to stop autofill. A
        // form whose id, name or action says it signs in, with that one password in it, is
        // believed over the mark, unless the form or the field also speaks of a new password.
        function signInForm(el) {
          var form = el.form;
          if (!isForm(form) || clobbered(form)) return false;
          var controls = Array.from(formElements.call(form));
          if (controls.filter(function (f) { return f === el || (f.localName === 'input' && (f.type === 'password' || wasShown.has(f))); }).length !== 1) return false;
          // Without the action's host: every form on login.example.com would sign in.
          var says = ['id', 'name', 'action'].map(function (name) {
            return (elementGetAttribute.call(form, name) || '').trim().replace(/^(https?:)?[/][/][^/?#]*/i, '');
          }).join(' ').replace(/([a-z])([A-Z])/g, '$1 $2');
          // An action's query can name the page to return to, so only its path can say sign in.
          return /(^|[^a-z])(log|sign)[-_ ]?(in|on)([^a-z]|$)/i.test(says.replace(/[?#].*/, '')) &&
            !/regist|sign[-_ ]?up|join|enrol|create|new|set[-_ ]?(up|pass|pwd)|reset|forgot|change|update|expire|recover|invit|activat/i.test(says) &&
            !/new|confirm|repeat|create/i.test(named(el));
        }
        function passwordPurpose(el) {
          if (hasRole(el, 'current-password')) return 'current';
          // Microsoft's sign-in calls its one password new once it has refused a try.
          if (el.id === 'passwordEntry' && el.name === 'passwd' && topOrigin === 'https://login.live.com') return 'current';
          if (hasRole(el, 'new-password')) return signInForm(el) ? 'current' : 'new';
          var name = el.name + ' ' + el.id + ' ' + (el.getAttribute('aria-label') || '');
          if (/current|old|existing/i.test(name)) return 'current';
          if (/new.?pass|confirm|repeat|create.?pass/i.test(name)) return 'new';
          return '';
        }
        // A password the user made visible is a text field by the time the form is sent. Its
        // name must still say so: a site can reuse one field for the username step.
        function revealed(el) {
          return el.type === 'text' && wasShown.has(el) && (!!passwordPurpose(el) || namedPassword(el));
        }
        function namedPassword(el) { return saysPassword(named(el)); }
        function saysPassword(text) {
          // Escaped: one wide letter doubles what the whole script takes in every page.
          return /pass|pwd|senha|contrase|kennwort|parol|sifre|\\u015fifre|wachtwoord|hasl|heslo|jelsz|\\u043f\\u0430\\u0440\\u043e\\u043b\\u044c|\\u5bc6\\u7801|\\u5bc6\\u78bc/i.test(text);
        }
        function named(el) { return el.name + ' ' + el.id + ' ' + (el.getAttribute('aria-label') || ''); }
        // Whether anything calls it a password, its label too, and what else it goes by: tells the
        // code after a sign-in from the password asked for again. The label first: ids are often made up anew.
        function askedFor(p) {
          var says = (Array.from(p.pass.labels || []).map(function (label) { return label.textContent; }).join(' ') + ' ' + p.pass.placeholder).trim();
          return { named: !!p.user || !!passwordPurpose(p.pass) || namedPassword(p.pass) || (saysPassword(says) && !/code|one.?time/i.test(says)),
            field: says || named(p.pass).trim() || '#' };
        }
        // A trap for robots or another step's field can sit hidden next to the real one.
        function shownFirst(list, test, scrolled) {
          return list.find(function (el) { return test(el) && shown(el, scrolled); }) || list.find(test);
        }
        // Prefer semantic autocomplete attributes, then the nearest preceding username.
        // Never use a registration/reset password as an existing sign-in password.
        // `scrolled` is for what is being sent: a list and a fill take only what is on screen.
        function pair(root, capture, scrolled) {
          if (!safeRoot(root)) return null;
          var inputs = inputsFor(root);
          if (!capture) inputs = inputs.filter(usableInput);
          var passwords = inputs.filter(function (el) {
            return (el.type === 'password' || (capture && revealed(el))) && !el.disabled &&
              !oneTimeCode(el) && (capture || passwordPurpose(el) !== 'new') &&
              (shown(el) || (scrolled && !!el.value && shown(el, true)));
          });
          var explicit = passwords.filter(function (el) { return passwordPurpose(el) === (capture ? 'new' : 'current'); });
          if (!capture && !explicit.length && inputs.some(function (el) { return el.type === 'password' && passwordPurpose(el) === 'new'; })) return null;
          var pw = explicit[0];
          if (capture) {
            // A submitted password change saves the new value, never the old one.
            // Multiple new-password fields are confirmations and must agree.
            if (explicit.length && explicit.some(function (el) { return el.value !== pw.value; })) return null;
            if (!pw && passwords.length === 1) pw = passwords[0];
            if (!pw && passwords.length > 1) {
              var news = passwords.filter(function (el) { return passwordPurpose(el) !== 'current'; });
              if (news.length === 3) news = news.slice(1);
              // Beside a current password, one more field may be a PIN, a passcode or a memorable word.
              if (news.length === 1 && (!namedPassword(news[0]) || /pass.?code/i.test(named(news[0])))) return null;
              if (!news.length || news.length > 3 || news.some(function (el) { return !el.value || el.value !== news[0].value; })) return null;
              pw = news[0];
            }
          } else {
            // Several unlabelled passwords may be signup/change fields. Never guess.
            if (explicit.length > 1) return null;
            if (!pw && passwords.length === 1) pw = passwords[0];
            if (!pw && passwords.length > 1) return null;
          }
          if (!capture && !pw && inputs.some(function (el) { return hasRole(el, 'new-password'); })) return null;
          if (pw && root === document) {
            var scope = rootFor(pw);
            if (scope !== document) return pair(scope, capture, scrolled);
            inputs = inputs.filter(function (el) { return rootFor(el) === document; });
          }
          var user, before = pw ? inputs.slice(0, inputs.indexOf(pw)).reverse() : inputs;
          user = before.find(function (el) { return hasRole(el, 'username') && !oneTimeCode(el) &&
              (['text', 'email', 'tel'].includes(el.type) || (capture && el.type === 'hidden' && el.value)); });
          if (!user && (!pw || root !== document)) {
            user = inputs.find(function (el) { return hasRole(el, 'username') && !oneTimeCode(el) &&
              (['text', 'email', 'tel'].includes(el.type) || (capture && el.type === 'hidden' && el.value)); });
          }
          var guess = false, lone = false;
          if (!user && pw) {
            user = shownFirst(before, usernameInput, scrolled);
            // A phone number beside a password can also be the thing being changed.
            if (!user) { user = shownFirst(before, phoneOrNumberInput, scrolled); guess = !!user; }
            // Nor where the account is known from the step before.
            if (!user && root !== document && !carriedAccount({ pass: pw }, true)) {
              // In a form that only signs in, a lone text field before the password is the name.
              // Counted with read-only ones, so filling and saving agree on the same field.
              if (signInForm(pw)) {
                var texts = inputsFor(root).filter(function (el) {
                  return ['text', 'email', 'tel'].includes(el.type) && el !== pw && composedOrder(el, pw) < 0 && shown(el, scrolled);
                });
                if (texts.length === 1 && before.includes(texts[0])) {
                  if (plainTextInput(texts[0])) { user = texts[0]; lone = true; }
                  else if (unnamedInput(texts[0])) { user = texts[0]; guess = true; }
                }
              } else {
                user = before.find(function (el) { return unnamedInput(el) && shown(el, scrolled); });
                guess = !!user;
              }
            }
          }
          if (!pw && !user) {
            user = shownFirst(inputs, function (el) {
              return usernameInput(el) && (el.type === 'email' || /user|login|email|account/i.test(el.name + ' ' + el.id));
            });
          }
          if (!pw && !user) return null;
          // `sets`: a sign-up or a change, whose password is chosen here and not asked for.
          // `lone`: the name, unless a page before this one asked for it.
          var result = { user: user, pass: pw, guess: guess, lone: lone, sets: capture && (!!explicit.length || passwords.length > 1) };
          if (!user) result.linkedUser = linkedStepUser(result);
          // The one it replaces tells which saved login a change without a name is about.
          var old = capture && pw ? passwords.filter(function (el) { return el.value && el.value !== pw.value; }) : [];
          if (old.length === 1) result.current = old[0].value;
          return result;
        }
        var lastPair = null, lastCapturePair = null, usernameStep = null;
        var selectedAccounts = new WeakMap();
        function rememberStep(p) {
          if (!p || !p.user) return;
          var root = p.user.form || p.user;
          if (!p.user.value) {
            if (usernameStep && (usernameStep.field === p.user || usernameStep.root === root)) usernameStep = null;
            return;
          }
          usernameStep = { field: p.user, account: p.user.value, root: root, paired: !!p.pass,
            parent: root.parentNode, before: root.previousSibling, after: root.nextSibling, at: Date.now() };
          watch();
        }
        function linkedStepUser(p) {
          var step = usernameStep, pass = p && p.pass;
          if (!step || !pass || Date.now() - step.at > 120000) return null;
          var refs = (pass.getAttribute('aria-labelledby') || '').trim().split(/\\s+/);
          var user = step.field, tree = pass.getRootNode();
          if (refs.length !== 1 || !user.id || refs[0] !== user.id || user.getRootNode() !== tree ||
              !user.isConnected || user.value !== step.account || !hasRole(user, 'username') ||
              (!user.readOnly && shown(user)) || !safeRoot(rootFor(user))) return null;
          var identified = tree.querySelectorAll('[id]');
          if (identified.length > 20000) return null;
          var matches = Array.from(identified).filter(function (el) { return el.id === refs[0]; });
          return matches.length === 1 && matches[0] === user ? user : null;
        }
        // `asked`: a form that had both and is put anew (a wrong password) asks for the name again.
        function carriedAccount(p, asked) {
          var linked = linkedStepUser(p);
          if (linked) return linked.value;
          if (selectedAccounts.has(p.pass)) return selectedAccounts.get(p.pass);
          var step = usernameStep, root = p.pass.form || p.pass;
          if (!step || (asked && step.paired) || (step.field.isConnected && step.field !== p.pass)) return '';
          if (root === step.root || (!step.root.isConnected && root.parentNode === step.parent &&
              root.previousSibling === step.before && root.nextSibling === step.after)) return step.field === p.pass ? step.account : step.field.value;
          return '';
        }
        function pairFor(el, capture) {
          if (!el || el.localName !== 'input') { return null; }
          var p = pair(rootFor(el), capture);
          return p && (el === p.user || el === p.pass) ? p : null;
        }
        var lastGeneration = null;
        function generationFor(el) {
          if (!el || el.localName !== 'input' || el.type !== 'password' || !usableInput(el)) return null;
          var root = rootFor(el);
          if (!safeRoot(root)) return null;
          var all = inputsFor(root).filter(function (f) { return f.type === 'password' && usableInput(f); });
          // Require autocomplete or an explicit new/confirmation name. Two unlabelled
          // passwords could be current + new; generation must never overwrite both.
          var news = all.filter(function (f) { return passwordPurpose(f) === 'new'; });
          if (!news.includes(el) || news.length > 2) return null;
          // The shortest password Vane generates is 12 characters; a field that takes fewer
          // could never be filled, so it gets no generator.
          var max = news.reduce(function (m, f) { return f.maxLength >= 0 ? Math.min(m, f.maxLength) : m; }, Infinity);
          if (max < 12) return null;
          return { root: root, fields: news, field: el, max: max === Infinity ? -1 : max };
        }
        function generationToken(g) {
          return g && documentID + ':new:' + g.fields.map(fieldID).join(':');
        }
        function generate(password, target) {
          var g = generationFor(deepActive(document)) || (lastGeneration && generationFor(lastGeneration.field));
          if (!g || !target || generationToken(g) !== target || !liveDocument() ||
              g.fields.some(function (f) { return f.maxLength >= 0 && password.length > f.maxLength; })) return false;
          if (!focusedFrame()) return false;
          for (var i = 0; i < g.fields.length; i++) {
            var current = generationFor(g.field), field = g.fields[i];
            if (!liveDocument() || !focusedFrame() || !current || generationToken(current) !== target ||
                !usableInput(field) || !safeRoot(g.root) || rootFor(field) !== g.root || !current.fields.includes(field)) return false;
            setValue(field, password);
          }
          return true;
        }
        function visible(p) {
          var field = p && (p.pass || p.user);
          return field && liveDocument() && shown(field);
        }
        function targetPair(capture) {
          var active = deepActive(document);
          var focused = pairFor(active, capture);
          // Focusing a different input is not permission to fill a cached login.
          if (active && active.localName === 'input' && !focused) return null;
          if (visible(focused)) { return focused; }
          // A SPA can replace the username alone. Re-pair from the cached password node
          // so a connected password never carries a detached username into a fill.
          var cached = capture ? lastCapturePair : lastPair;
          var recent = cached && pairFor(cached.pass || cached.user, capture);
          if (visible(recent)) { return recent; }
          var usernameStep = null;
          var scopes = Array.from(new Set(deepQuery(document, 'input').map(rootFor)));
          if (!scopes.length) return null;
          for (var i = 0; i < scopes.length; i++) {
            if (scopes[i] === document) continue;
            var candidate = pair(scopes[i], capture);
            if (!visible(candidate)) continue;
            if (candidate.pass) return candidate;
            if (!usernameStep) usernameStep = candidate;
          }
          var ungrouped = pair(document, capture);
          if (visible(ungrouped) && ungrouped.pass) return ungrouped;
          return usernameStep || (visible(ungrouped) ? ungrouped : null);
        }
        // Where a chooser should hang: under the username field, its width, in CSS pixels
        // relative to the viewport, which is exactly what the web view is showing.
        function anchor(proposed) {
          var p = proposed || targetPair();
          if (!p) { return null; }
          var field = deepActive(document);
          if (field !== p.user && field !== p.pass) field = p.user || p.pass;
          var r = field.getBoundingClientRect();
          var x = r.left, y = r.bottom, width = r.width, child = window;
          while (child !== topWindow) {
            var frame = child.frameElement, fr = frame.getBoundingClientRect();
            var sx = fr.width / frame.offsetWidth, sy = fr.height / frame.offsetHeight;
            // A rotated/skewed frame has no safe axis-aligned field anchor.
            var transform = frame.ownerDocument.defaultView.getComputedStyle(frame).transform;
            if (transform !== 'none') {
              var matrix = new topWindow.DOMMatrixReadOnly(transform);
              if (!matrix.is2D || matrix.b !== 0 || matrix.c !== 0 || matrix.a <= 0 || matrix.d <= 0) return null;
            }
            x = fr.left + (frame.clientLeft + x) * sx;
            y = fr.top + (frame.clientTop + y) * sy;
            width *= sx;
            child = child.parent;
          }
          var identity = targetPair(true);
          return { x: x, y: y, w: width, target: token(p),
            accountHint: identity && identity.user ? identity.user.value : (p.pass ? carriedAccount(p) : '') };
        }
        var listOpen = false;
        function send(m) {
          if (!liveDocument()) return;
          // An embedded form needs explicit focus; discovery alone cannot choose a frame.
          if (m.ready && window !== topWindow && !document.hasFocus()) return;
          // A document fill() refuses gets no list either, so nothing asks to unlock.
          if ((m.focus || m.ready) && relaxed()) return;
          if (m.focus || m.ready) {
            m.target = token(targetPair());
            var p = targetPair(true);
            m.accountHint = p && p.user ? p.user.value : (p && p.pass ? carriedAccount(p) : '');
            m.mainDocument = window === topWindow;
            // Hidden/read-only account identities validate the choice; they are not
            // editable username steps and must never be overwritten.
            m.passwordOnly = !!p && !!p.pass && (!p.user || !usableInput(p.user));
            // The account may be known from the page before; Vane tells it from a guessed field here.
            if (m.ready && p && p.pass && (p.guess || p.lone)) { m.passwordOnly = true; m.accountHint = ''; }
            if (m.ready && p && p.pass) Object.assign(m, askedFor(p));
          }
          if (m.focus) recentContext = context;
          if (m.focus || m.generate) listOpen = true;
          if (m.dismiss) listOpen = false;
          if (frameCopy) m.frame = frameCopy;
          watch();
          topWindow.webkit.messageHandlers.vanepw.postMessage(m);
        }
        function ours(el) { return !!pairFor(el) || !!generationFor(el); }
        // Chromium drops its list of saved accounts under the username field the moment you
        // focus it, and Arc inherits that. Capture phase throughout: a site that stops these
        // events from bubbling must not also stop the browser's own chrome from appearing -
        // or, worse, from going away again.
        function focused(el) {
          var captured = pairFor(el, true);
          if (captured) lastCapturePair = captured;
          var g = generationFor(el);
          if (g) {
            lastGeneration = g;
            var ga = anchor({ pass: el });
            if (ga) send({ generate: true, target: generationToken(g), x: ga.x, y: ga.y, w: ga.w, max: g.max });
            return;
          }
          var p = pairFor(el);
          if (!p) { return; }
          lastPair = p;
          var a = anchor();
          if (a) { send({ focus: true, x: a.x, y: a.y, w: a.w }); }
        }
        function eventField(e) {
          return e.composedPath().find(function (node) { return node.nodeType === 1; }) || e.target;
        }
        function credentialListener(name, fn, accept) {
          var handled = new WeakSet();
          var handler = function (e) {
            if (accept && !accept(e)) return;
            if (!attachedDocument()) return;
            if (handled.has(e)) return;
            handled.add(e);
            var field = eventField(e), tree = field.getRootNode && field.getRootNode();
            // Focus/click can arrive before the paced attachShadow scan. Admit its
            // public roots now so an immediate local submit/input is not missed.
            if (!paused && tree && tree.host && !shadowListeners.has(tree)) discoverRoots();
            fn(e);
          };
          credentialListeners.push([name, handler]);
          listen(document, name, handler, true);
          return handler;
        }
        // Script can dispatch focusin and click at a field nobody is in. Only the browser's
        // own events open the list; element.focus() still does, and really moves the focus.
        credentialListener('focusin', function (e) { if (e.isTrusted) focused(eventField(e)); });
        credentialListener('click', function (e) { if (e.isTrusted) focused(eventField(e)); });
        // Everything that means "not interested any more". The list is anchored to a point
        // that stops being true the moment any of these happens, so each one closes it.
        credentialListener('focusout', function (e) {
          if (ours(eventField(e))) { send({ dismiss: 'blur' }); }
        });
        // A script's synthetic pointerdown is not the user clicking elsewhere.
        credentialListener('pointerdown', function (e) {
          if (e.isTrusted && !ours(eventField(e))) { send({ dismiss: 'click' }); }
        });
        // Only while the list is actually up. A scroll handler that posts on every wheel
        // event of every page, forever, is a message per frame for a list that is not there.
        listen(window, 'scroll', credentialListener('scroll', function () {
          if (formless) formless.scrolled = true;
          if (listOpen) { send({ dismiss: 'scroll' }); }
        }), true);
        // A single-page app changes the form under us without a navigation.
        listen(window, 'popstate', function () { send({ dismiss: 'navigate' }); });
        var submittedAttempt = null;
        function replacesSubmitted(form) {
          var a = submittedAttempt;
          return a && form && !a.form.isConnected && a.formsAtSubmit.indexOf(form) < 0
            && form.parentNode === a.parent && form.previousSibling === a.before
            && form.nextSibling === a.after;
        }
        var attemptSerial = 0, lastOffered = null, lastOfferID = null;
        function offer(p) {
          if (!p) return;
          if (!p.pass) {
            if (p.user && usableInput(p.user) && p.user.value) {
              rememberStep(p);
              // An address on its own may be someone else's: an invitation, a newsletter.
              send({ usernameStep: p.user.value, target: token(p), mainDocument: window === topWindow,
                guess: !(hasRole(p.user, 'username') || /user|login|account/i.test(p.user.name + ' ' + p.user.id)) });
            }
            return;
          }
          if (!p.pass.value) return;
          offerCaptured({ token: token(p), asked: askedFor(p), account: p.user ? p.user.value : carriedAccount(p), guess: p.guess, lone: p.lone,
            password: p.pass.value, current: p.current, sets: p.sets });
        }
        function loginOf(c) {
          var m = Object.assign({ account: c.account, password: c.password }, c.asked);
          if (c.current) m.current = c.current;
          if (c.guess) m.guess = true;
          if (c.lone) m.lone = true;
          if (!c.sets) m.signIn = true;
          return m;
        }
        function signatureOf(c) { return c.token + '\\n' + c.account + '\\n' + c.password; }
        function offerCaptured(c) {
          if (lastOffered === signatureOf(c)) return;
          lastOffered = signatureOf(c);
          lastOfferID = documentID + ':' + (++attemptSerial);
          send(Object.assign(loginOf(c), { attempt: lastOfferID, mainDocument: window === topWindow }));
        }
        credentialListener('submit', function (e) {
          if (!e.isTrusted) return;
          var form = eventField(e);
          if (!isForm(form) || !safeRoot(form)) return;
          submittedAttempt = {
            form: form, parent: form.parentNode,
            before: form.previousSibling, after: form.nextSibling,
            formsAtSubmit: deepQuery(document, 'form'), retry: null, errors: shownErrors(form), at: Date.now()
          };
          // What was in the fields when the button was pressed: the page's own handler may have
          // cleared, hidden or encrypted them since.
          var pressed = formless && formless.form === form && Date.now() - formless.at < 10000 ? formless : null;
          if (pressed) { formless = null; offerCaptured(pressed); }
          else offer(pair(form, true, true));
        });
        // A failed sign-in can leave the page in place. An edited field starts a new attempt.
        credentialListener('input', function (e) {
          var p = pairFor(eventField(e));
          if (p) {
            if (e.isTrusted) send({ dismiss: 'input' });
            if (p.pass && eventField(e) === p.user) selectedAccounts.delete(p.pass);
            rememberStep(p);
          }
          var edited = pairFor(eventField(e), true);
          if (edited) lastOffered = null;
          // Typing again after a script-driven attempt replaces what that attempt captured.
          if (edited && formless && edited.pass === formless.pass) dropFormless();
          if (!submittedAttempt || !pairFor(eventField(e), true)) { return; }
          var form = eventField(e).form;
          if (form === submittedAttempt.form) { submittedAttempt = null; return; }
          // Only a newly created form in the submitted form's old slot is its retry.
          // Editing any other login form leaves the submitted offer in charge.
          submittedAttempt.retry = replacesSubmitted(form) ? form : null;
        });
        // Leaving a page is not a login attempt. For fetch-based forms, capture only
        // after a trusted submit-control activation or Enter in a credential field.
        var activated = null;
        // Script-driven sign-ins (fetch, no form, a type=button "Sign In") never submit.
        // A trusted button press or Enter beside a filled password captures that pair; it
        // is offered only when the page then hides, or the password field goes away with
        // no other password left on screen (the widget swapped to its next step). A form's own
        // button counts too: its page may sign in from the click and never submit the form.
        var formless = null;
        // What pagehide says is lost where the page goes on to another site, by then another
        // process's. Vane is told at the press, and counts it only if the page then goes there.
        function dropFormless() {
          if (formless && formless.held) send({ pressed: null });
          formless = null;
        }
        function activateFormless(el, otherWay) {
          var p = pair(rootFor(el), true, true);
          if (!p || !p.pass || !p.pass.value) return;
          if (otherWay) dropFormless();
          formless = { form: p.pass.form, pass: p.pass, scrolled: !shown(p.pass), token: token(p), asked: askedFor(p),
            account: p.user ? p.user.value : carriedAccount(p),
            guess: p.guess, lone: p.lone, password: p.pass.value, current: p.current, sets: p.sets, at: Date.now() };
          formless.held = window === topWindow && !frameCopy && !otherWay && lastOffered !== signatureOf(formless);
          if (formless.held) send({ pressed: loginOf(formless), mainDocument: true });
          watch();
        }
        function settleFormless() {
          var a = formless;
          if (!a) return;
          if (Date.now() - a.at > 30000) { dropFormless(); return; }
          // A sheet that slid away below is gone; a field out of sight at the press, or scrolled away since, is not.
          if (a.pass.isConnected && shown(a.pass, a.scrolled)) return;
          // A password still on screen is a retry, an error or a re-render: not a success.
          if (passwords.some(function (el) { return el !== a.pass && el.isConnected && shown(el); })) { dropFormless(); return; }
          formless = null;
          offerCaptured(a);
        }
        // Buttons beside a password that are not its sign-in: a show/hide eye, Cancel or
        // Back, another way in. Erring towards no offer: a missed offer costs a click in
        // Settings, a wrong one offers to save a password nobody signed in with.
        var notSignIn = /\\b(show|hide|reveal|cancel|close|back|forgot|reset|instead|sms|text me)\\b/i;
        var signsIn = /\\b(sign ?in|log ?in|continue|next|submit)\\b/i;
        // "Continue with Google" leaves for another site without the password beside it.
        var otherWay = /\\b(google|apple|facebook|microsoft|github|linkedin|sso|saml|passkey)\\b/i;
        function labelOf(button) {
          return [button.getAttribute('aria-label'), button.getAttribute('title'),
            button.textContent, button.localName === 'input' ? button.value : ''].join(' ');
        }
        function signInControl(button) {
          var p = pair(rootFor(button), true, true), pass = p && p.pass;
          if (!pass || button === pass) return false;
          if (button.hasAttribute('aria-pressed')) return false;
          var label = labelOf(button);
          if (notSignIn.test(label)) return false;
          // The field's own wrapper (no other text field in it) holds its eye or clear button,
          // unless the button says it signs in (a password step's arrow, e.g. Apple's).
          var wrapper = pass.parentElement;
          if (!signsIn.test(label) && wrapper && wrapper.contains(button) &&
              !Array.prototype.some.call(wrapper.querySelectorAll('input'), function (el) {
                return el !== pass && /^(text|email|tel|password)$/.test(el.type) && usableInput(el);
              })) return false;
          // A sign-in comes after what it signs in; 4 is FOLLOWING, 1 DISCONNECTED (shadow trees).
          var position = button.compareDocumentPosition(pass);
          if (!(position & 1) && (position & 4)) return false;
          return true;
        }
        credentialListener('click', function (e) {
          if (!e.isTrusted) return;
          var origin = eventField(e);
          var button = origin.closest && origin.closest('button,input[type="submit"]');
          if (button && button.form && button.type === 'submit') {
            activated = { form: button.form, at: Date.now() };
          } else button = origin.closest && origin.closest('button,[role="button"],input[type="submit"],input[type="button"]');
          // ASP.NET and DotNetNuke sign in from a link, whose script sends the form with no submit event.
          var link = !button && origin.closest && origin.closest('a[href^="javascript:"],a[href="#"],a:not([href])');
          if (link && signsIn.test(labelOf(link))) button = link;
          if (button && signInControl(button)) activateFormless(button, otherWay.test(labelOf(button)));
          // Going elsewhere with the password still there: that sign-in did not happen.
          else if (formless && origin.closest && origin.closest('a[href],button,[role="button"]')) { settleFormless(); dropFormless(); }
          // Google's Next belongs to no form, so its username step is never submitted.
          if (button && !(button.form && button.type === 'submit')) {
            var label = labelOf(button), step = signsIn.test(label) && !notSignIn.test(label) && pair(rootFor(button), true);
            if (step && !step.pass) offer(step);
          }
        });
        credentialListener('keydown', function (e) {
          var field = eventField(e), p = e.isTrusted && e.key === 'Enter' && pairFor(field, true);
          if (!p) return;
          activated = { form: field.form, at: Date.now() };
          activateFormless(field);
          if (!p.pass && !field.form) offer(p);
        });
        listen(window, 'pagehide', function () {
          if (formless && Date.now() - formless.at < 10000) offerCaptured(formless);
          else if (!submittedAttempt && activated && activated.form && Date.now() - activated.at < 10000)
            offer(pair(activated.form, true, true));
          else if (submittedAttempt && replacesSubmitted(submittedAttempt.retry))
            offer(pair(submittedAttempt.retry, true, true));
          formless = null;
          pauseDiscovery();
        });
        listen(window, 'pageshow', function (e) {
          if (retired || !attachedDocument()) return;
          // The first pageshow follows load: the pass at document end already ran and the
          // observer has watched since. Only a page back from the cache starts over. A
          // class or style can still have revealed a known or focused field by now.
          if (!e.persisted && !paused) {
            var active = deepActive(document);
            if (passwords.length || (active && active.localName === 'input')) ready();
            else if (active && (active.localName === 'iframe' || active.localName === 'frame'))
              contexts.forEach(function (ctx) { ctx.ready(); });
            return;
          }
          discoverFrames(observe()); ready();
        });
        // A document that set document.domain shares its DOM with other hosts that did the
        // same, and so does a frame whose different-origin parent can reach it. Neither is
        // filled. Native getters: a named element can shadow document.domain.
        function relaxed() {
          try {
            if (documentDomain.call(document) !== new URL(window.origin).hostname) return true;
            return !!frameCopy && accessibleWindow(window.parent) && window.parent.origin !== window.origin;
          } catch (_) { return true; }
        }
        // A list opened by focusing a field fills only while the focus is still in that
        // login. A page can keep the blur from reaching these listeners, so ask the
        // document. activeElement survives the window losing key to a row click or prompt.
        function holdsFocus(p) {
          var active = deepActive(document);
          return !!active && (active === p.user || active === p.pass);
        }
        // A page can show or keep Ada@Example.com as ada@example.com: the same account.
        function sameAccount(a, b) { return a.trim().toLowerCase() === b.trim().toLowerCase(); }
        function fill(account, password, automatic, target, continuation, focused) {
          if (relaxed()) return false;
          var p = targetPair();
          if (!visible(p) || (target && token(p) !== target)) { return false; }
          if (!focusedFrame() || (focused && !holdsFocus(p))) return false;
          // Read-only/hidden account hints are useful for validation, never for writing.
          // A login saved without a name contradicts none: whatever name is there stays.
          var identity = pair(rootFor(p.pass || p.user), true);
          if (identity && identity.user && identity.user !== p.user) {
            if (account && identity.user.value && !sameAccount(identity.user.value, account)) return false;
            if (!usableInput(identity.user)) p.user = null;
          }
          if (!p.pass && !p.user) return false;
          // The page before named the account: a field only guessed to be it is something else.
          var named = continuation && (p.guess || p.lone) && p.pass;
          // A phone number already typed stays, unless the login was picked in its own field.
          var kept = named ? p.user : p.guess && p.user && p.user.value && p.user.value !== account && p.user !== deepActive(document) ? p.user : null;
          if (kept && !named && (automatic || !p.pass)) return false;
          var root = rootFor(p.pass || p.user), expectedTarget = token(p);
          if (kept) p.user = null;
          if (automatic && [p.user, p.pass, rootFor(p.pass || p.user)].some(function (el) {
              return el && hasRole(el, 'off');
          })) return false;
          var carried = p.pass && !p.user && !(identity && identity.user && identity.user.value) ? carriedAccount(p) : '';
          if (carried && account && !sameAccount(carried, account)) return false;
          if (continuation && (!p.pass || p.user || carried)) return false;
          if (automatic && !p.pass && !hasRole(p.user, 'username') &&
              !/user|login|account/i.test(p.user.name + ' ' + p.user.id)) return false;
          if (automatic && ((p.user && p.user.value && p.user.value !== account) ||
                            (p.pass && p.pass.value))) return false;
          if (p.user && account) setValue(p.user, account);
          rememberStep(p);
          // Site input handlers can replace, hide, or reclassify fields synchronously.
          // Revalidate after the username events before handing over the secret.
          if (p.pass) {
            if (!liveDocument() || !focusedFrame() || (focused && !holdsFocus(p)) || !safeRoot(root) || !usableInput(p.pass) || passwordPurpose(p.pass) === 'new' ||
                rootFor(p.pass) !== root || token(targetPair()) !== expectedTarget ||
                (account && p.user && !sameAccount(p.user.value, account))) return false;
            var current = pairFor(p.pass), currentIdentity = pair(root, true);
            if (!current || token(current) !== expectedTarget) return false;
            var hint = currentIdentity && currentIdentity.user;
            if (account && !kept && hint && hint.value && !sameAccount(hint.value, account)) return false;
            if (account && !kept && current.user && (!hint || usableInput(hint)) && !sameAccount(current.user.value, account)) return false;
            if (!current.user || named) selectedAccounts.set(p.pass, account);
            setValue(p.pass, password);
          }
          return true;   // never auto-submit
        }
        // DOMContentLoaded precedes slow images/iframes. Newly mounted SPA forms get the
        // same notification. Mutation callbacks only schedule work: searching each added
        // subtree here competes with the framework's page construction in its microtasks.
        // One discovery pass after a burst also avoids searching nested additions twice.
        function shownErrors(form) {
          return new Map(deepQuery(form, 'input[aria-invalid="true"],[role="alert"]').filter(function (el) {
            // Bootstrap, Material UI and Chakra say "Password changed" as an alert too.
            return shown(el) && (el.localName === 'input' ? (el.type === 'password' || usernameInput(el)) :
              el.textContent.trim() && !/success/i.test(el.getAttribute('class') + ' ' + el.getAttribute('data-status')));
          }).map(function (el) { return [el, el.localName === 'input' ? '' : el.textContent.trim()]; }));
        }
        function rejectFailedAttempt() {
          if (!lastOfferID || !submittedAttempt || !submittedAttempt.form.isConnected) return;
          var earlier = submittedAttempt.errors, now = shownErrors(submittedAttempt.form);
          // The last try's error often stays up until this one is answered. It says nothing
          // about this one unless it changes, comes back, or is still there well after.
          var late = Date.now() - submittedAttempt.at > 5000;
          var invalid = Array.from(now).some(function (e) { return late || earlier.get(e[0]) !== e[1]; });
          Array.from(earlier.keys()).forEach(function (el) { if (!now.has(el)) earlier.delete(el); });
          // The same login sent again after a refusal (a captcha, a lost connection) is a new attempt.
          if (invalid) { send({ rejectedAttempt: lastOfferID }); lastOfferID = lastOffered = null; }
        }
        var seen = new WeakMap(), pending = false, passwords = [], wasShown = new WeakMap(), revealUntil = 0;
        function ready() {
          var p = targetPair(), field = p && (p.pass || p.user);
          if (!field || seen.get(field) === token(p)) return;
          seen.set(field, token(p));
          send({ ready: true });
          if (ours(deepActive(document))) focused(deepActive(document));
        }
        var context = { window: window, fill: fill, anchor: anchor, pair: targetPair, token: token, live: liveDocument, attached: attachedDocument, ready: ready, dispose: dispose,
          generate: generate, generation: function () { return generationToken(lastGeneration && generationFor(lastGeneration.field)); } };
        contexts.set(document, context);
        function discoverFrames(elements) {
          // Admit the actual WindowProxy before reading any protected properties,
          // including for redirects and CSP sandboxing absent from iframe attributes.
          // Root discovery already admitted these elements, including shadow frames.
          // A frame-load event admits only the frame that loaded: re-walking the whole
          // document per load made a page with many iframes quadratic before its load event.
          // Frames nested inside it are found by its own context's first pass.
          (elements || deepQuery(document, '*')).forEach(function (frame) {
            var name = frame.localName;
            if (name !== 'iframe' && name !== 'frame') return;
            try { install(frame.contentWindow); } catch (_) {}
          });
          // Remove navigated/detached documents rather than retaining their DOM and accounts.
          contexts.forEach(function (ctx, doc) { if (!ctx.attached()) { ctx.dispose(); contexts.delete(doc); if (recentContext === ctx) recentContext = null; } });
        }
        // Also on each shadow root: a frame's load inside one never reaches the document.
        credentialListener('load', function (e) { discoverFrames([e.target]); }, function (e) {
          // Every image and script load passes through here; only frames matter.
          var name = e.target && e.target.localName;
          return name === 'iframe' || name === 'frame';
        });
        // Only nodes that can hold a login, a frame or a shadow root warrant a pass. Feeds
        // and animations add and remove plenty of other nodes. Nodes are only collected
        // here; they are searched in the paced pass, never in the page's microtasks.
        var changed = [], forced = false, credentialNames = { input: 1, iframe: 1, frame: 1, form: 1, slot: 1 };
        function credentialNode(el) { return !!el.shadowRoot || credentialNames[el.localName] === 1; }
        function credentialChange(nodes) {
          var budget = 20000;   // one document's worth; beyond it, a full pass decides
          return nodes.some(function (node) {
            if (node.nodeType !== 1) return false;
            if (credentialNode(node)) return true;
            var elements = deepQuery(node, '*');
            budget -= elements.length;
            return budget < 0 || !elements.complete || elements.some(credentialNode);
          });
        }
        observer = new MutationObserver(function (records) {
          records.forEach(function (r) {
            if (r.type === 'attributes' || (lastOfferID && (r.type === 'characterData' || r.addedNodes.length))) forced = true;
            else if (!forced && r.type === 'childList') {
              changed.push.apply(changed, r.addedNodes);
              changed.push.apply(changed, r.removedNodes);
              if (changed.length > 1000) forced = true;
            }
          });
          if (forced) changed = [];
          if (forced || changed.length) schedule();
        });
        function schedule() {
          if (pending) return;
          pending = true;
          discoveryTimer = setTimeout(function () {
            discoveryTimer = null; pending = false;
            var nodes = changed, force = forced;
            changed = []; forced = false;
            if (!attachedDocument()) { dispose(); return; }
            if (!force && !credentialChange(nodes)) return;
            discoverFrames(discoverRoots());
            rejectFailedAttempt();
            settleFormless();
            var cached = lastPair;
            if (listOpen && !(lastGeneration && generationFor(lastGeneration.field)) &&
                (!visible(cached) || token(targetPair()) !== token(cached))) send({ dismiss: 'navigate' });
            ready();
          }, 80);
        }
        // Untrusted: anyone can dispatch it. It only asks for the same paced, bounded pass.
        listen(document, '\(Autofill.shadowHintEvent)', function () {
          if (paused || retired) return;
          forced = true; changed = []; schedule();
        });
        // No style or class: pages animate through them constantly. Visibility is checked
        // when a field is focused or filled, and by the watch below.
        var observation = { childList: true, subtree: true, attributes: true, characterData: true,
          attributeFilter: ['type', 'autocomplete', 'name', 'id', 'disabled', 'readonly', 'hidden', 'inert',
            'aria-hidden', 'aria-invalid', 'aria-labelledby', 'role', 'slot', 'form', 'action', 'formaction'] };
        function discoverRoots() {
          var elements = deepQuery(document, '*');
          var roots = new Set(elements.filter(function (el) { return el.shadowRoot; })
            .map(function (el) { return el.shadowRoot; }));
          // Disconnect first to stop observing detached trees; then re-admit only live roots.
          observer.disconnect();
          // The document itself: document.open() replaces <html>, never the document.
          observer.observe(document, observation);
          shadowListeners.forEach(function (entries, root) {
            if (roots.has(root)) return;
            entries.forEach(function (entry) { root.removeEventListener(entry[0], entry[1], true); });
            shadowListeners.delete(root);
          });
          roots.forEach(function (root) {
            observer.observe(root, observation);
            if (shadowListeners.has(root)) return;
            credentialListeners.forEach(function (entry) { root.addEventListener(entry[0], entry[1], true); });
            shadowListeners.set(root, credentialListeners.slice());
          });
          passwords = elements.filter(function (el) { return el.localName === 'input' && el.type === 'password'; });
          passwords.forEach(function (el) {
            if (wasShown.has(el)) return;
            var now = shown(el);
            wasShown.set(el, now);
            // A navigated-to password step may fade its field in by class or style alone.
            if (!now) revealUntil = Date.now() + 15000;
          });
          watch();
          return elements;
        }
        function observe() {
          paused = false;
          var elements = discoverRoots();
          watch();
          return elements;
        }
        // A class or style can reveal a field, show an error or hide the list without any
        // observed mutation. Re-measure only the known fields, and only while something
        // waits on them: an open list, an unresolved attempt or a username step.
        function watching() {
          // Each term is bounded: a fetch login that hides its form but keeps it attached
          // must not keep the tick alive for the life of the page.
          return listOpen ||
            !!(lastOfferID && submittedAttempt && submittedAttempt.form.isConnected && Date.now() - submittedAttempt.at < 30000) ||
            !!(usernameStep && Date.now() - usernameStep.at < 120000) ||
            !!(formless && Date.now() - formless.at < 30000) ||
            (Date.now() < revealUntil && passwords.some(function (el) { return wasShown.get(el) === false; }));
        }
        function watch() {
          // Hidden pages pause on visibilitychange; a page created hidden keeps the old behaviour.
          if (tickTimer !== null || paused || retired || !watching()) return;
          tickTimer = setInterval(function () {
            if (!attachedDocument()) { dispose(); return; }
            if (!watching()) { clearInterval(tickTimer); tickTimer = null; return; }
            rejectFailedAttempt();
            settleFormless();
            if (listOpen && !(lastGeneration && generationFor(lastGeneration.field)) && !visible(lastPair)) send({ dismiss: 'navigate' });
            // Announce a field once per hidden-to-shown change, not every second it stays shown.
            var revealed = false;
            passwords.forEach(function (el) {
              var now = shown(el);
              if (now && wasShown.get(el) === false) revealed = true;
              wasShown.set(el, now);
            });
            if (revealed) ready();
          }, 1000);
        }
        // A hidden page gets no input and shows no list: stop until it is shown again.
        listen(document, 'visibilitychange', function (e) {
          if (!e.isTrusted || retired || !attachedDocument()) return;
          if (!document.hidden) { discoverFrames(observe()); ready(); return; }
          paused = true;
          if (observer) observer.disconnect();
          if (discoveryTimer !== null) clearTimeout(discoveryTimer);
          if (tickTimer !== null) clearInterval(tickTimer);
          tickTimer = null; discoveryTimer = null; pending = false; changed = []; forced = false;
        });
        // The first pass walks every element and would hold up the page's own load event.
        // A sign-in page gets it now; any other gets the paced pass, which also finds
        // fields in shadow roots. The observer and focus listeners are on from here.
        if (document.querySelector('input[type="password"]')) { discoverFrames(observe()); ready(); }
        else { observer.observe(document, observation); forced = true; schedule(); }
      }
      function currentContext(target) {
        if (target) {
          return Array.from(contexts.values()).find(function (ctx) {
            return ctx.live() && (ctx.token(ctx.pair()) === target || ctx.generation() === target);
          });
        }
        if (!accessibleWindow(topWindow) || topWindow.origin !== topOrigin) return null;
        var doc = topWindow.document, active = deepActive(doc);
        try {
          while (active && (active.localName === 'iframe' || active.localName === 'frame')) {
            var child = active.contentWindow;
            if (!exactOriginWindow(child)) return null;
            doc = child.document;
            active = deepActive(doc);
          }
        } catch (_) { return null; }
        if (active && active.localName === 'input') return contexts.get(doc);
        return recentContext && recentContext.live() ? recentContext : contexts.get(doc);
      }
      topWindow.__vaneAnchor = function (target) {
        var ctx = currentContext(target);
        return JSON.stringify(ctx && ctx.live() ? ctx.anchor() : null);
      };
      topWindow.__vaneFill = function (account, password, automatic, target, continuation, focused) {
        var ctx = currentContext(target);
        return !!ctx && ctx.fill(account, password, automatic, target, continuation, focused);
      };
      topWindow.__vaneGenerate = function (password, target) {
        var ctx = currentContext(target);
        return !!ctx && ctx.generate(password, target);
      };
      // A cross-origin frame cannot know where it sits in the window. Once native has armed
      // the main frame with a nonce, it has the frame post that nonce up; the main frame's
      // copy, given the sender's WindowProxy, answers with the frame's placement.
      if (topWindow !== topWindow.top) {
        topWindow.__vaneLocate = function (nonce) {
          if (typeof nonce !== 'string' || !/^[0-9-]{1,64}$/.test(nonce)) return false;
          try { topWindow.top.postMessage({ vanePasswordFrame: nonce }, '*'); return true; } catch (_) { return false; }
        };
      }
      // The main frame places that frame: walk the sender's WindowProxy up to this window,
      // then down through frame elements. Only a chooser position comes of it; credentials
      // never cross frames.
      if (topWindow === topWindow.top) {
        var placed = false, armed = new Map();
        var disarmExpired = function () {
          var now = Date.now();
          armed.forEach(function (until, nonce) { if (until <= now) armed.delete(nonce); });
        };
        topWindow.__vaneArmPlacement = function (nonce) {
          if (typeof nonce !== 'string' || !/^[0-9-]{1,64}$/.test(nonce)) return false;
          disarmExpired();
          // A new focus is always answered: an unanswered older one gives up its place.
          if (armed.size >= 4) armed.delete(armed.keys().next().value);
          armed.set(nonce, Date.now() + 60000);
          return true;
        };
        var frameElementIn = function (doc, win) {
          var stack = [doc], seen = 0;
          while (stack.length) {
            var walker = doc.createTreeWalker(stack.pop(), 1), el;
            while ((el = walker.nextNode())) {
              if (++seen > 50000) return null;
              if ((el.localName === 'iframe' || el.localName === 'frame') && el.contentWindow === win) return el;
              if (el.shadowRoot) stack.push(el.shadowRoot);
            }
          }
          return null;
        };
        // Clickjacking: a frame the page has hidden, faded, filtered
        // or covered gets no saved-login list. ponytail: a cover with pointer-events: none
        // still passes the hit test; WebKit has no IntersectionObserver v2 to see paint.
        var shown = function (frame, view, r) {
          var left = Math.max(r.left, 0), top = Math.max(r.top, 0);
          var right = Math.min(r.right, view.innerWidth), bottom = Math.min(r.bottom, view.innerHeight);
          if (right - left < 8 || bottom - top < 8) return false;
          if (view.getComputedStyle(frame).visibility !== 'visible') return false;
          var opacity = 1;
          for (var el = frame; el; el = el.parentElement || (el.getRootNode() && el.getRootNode().host) || null) {
            var s = view.getComputedStyle(el);
            opacity *= parseFloat(s.opacity);
            // Only a filter that can hide or wash out the frame, and not on the root: a
            // dark-mode invert() or dim brightness(0.9) on <html>, or a drop-shadow on a
            // wrapper, is ordinary. Brightness or contrast counts only below 0.5.
            if (el !== el.ownerDocument.documentElement && s.filter
                && /opacity\\(|blur\\(|brightness\\(\\s*0*(\\.[0-4]\\d*)?\\)|contrast\\(\\s*0*(\\.[0-4]\\d*)?\\)/.test(s.filter)) return false;
          }
          if (!(opacity >= 0.9)) return false;
          // Most of it must be on top: a banner over one part is ordinary, a cover over the
          // whole frame is not.
          var root = frame.getRootNode(), at = root.elementFromPoint ? root : frame.ownerDocument, hits = 0;
          var w = right - left, h = bottom - top;
          [[0.5, 0.5], [0.25, 0.25], [0.75, 0.25], [0.25, 0.75], [0.75, 0.75]].forEach(function (p) {
            if (at.elementFromPoint(left + w * p[0], top + h * p[1]) === frame) hits++;
          });
          return hits >= 3;
        };
        var placement = function (source) {
          var chain = [], w = source;
          try {
            while (w && w !== topWindow && chain.length < 16) { chain.push(w); w = w.parent; }
          } catch (_) { return null; }
          if (w !== topWindow || !chain.length) return null;
          var doc = topWindow.document, x = 0, y = 0, sx = 1, sy = 1;
          for (var i = chain.length - 1; i >= 0; i--) {
            var frame = frameElementIn(doc, chain[i]);
            if (!frame || !frame.offsetWidth || !frame.offsetHeight) return null;
            var view = frame.ownerDocument.defaultView, r = frame.getBoundingClientRect(), cs = view.getComputedStyle(frame);
            if (!shown(frame, view, r)) return { x: 0, y: 0, sx: 1, sy: 1, hidden: 1 };
            if (cs.transform !== 'none') {
              var matrix = new topWindow.DOMMatrixReadOnly(cs.transform);
              if (!matrix.is2D || matrix.b !== 0 || matrix.c !== 0 || matrix.a <= 0 || matrix.d <= 0) return null;
            }
            var fx = r.width / frame.offsetWidth, fy = r.height / frame.offsetHeight;
            x += sx * (r.left + (frame.clientLeft + (parseFloat(cs.paddingLeft) || 0)) * fx);
            y += sy * (r.top + (frame.clientTop + (parseFloat(cs.paddingTop) || 0)) * fy);
            sx *= fx; sy *= fy;
            // The frames inside a cross-origin frame can't be measured from here: treated like
            // a hidden frame, with no list and no fill.
            if (i > 0) {
              if (!accessibleWindow(chain[i])) return { x: 0, y: 0, sx: 1, sy: 1, hidden: 1 };
              try { doc = chain[i].document; } catch (_) { return { x: 0, y: 0, sx: 1, sy: 1, hidden: 1 }; }
            }
          }
          return { x: x, y: y, sx: sx, sy: sy };
        };
        var placementMessage = function (e) {
          // Unarmed, no message is looked at: its data is the page's, and reading it here
          // would deserialize it a second time in this world. Only another frame asks.
          if (!armed.size) return;
          // A page can dispatch its own MessageEvent; only one the browser delivered counts.
          if (!e.isTrusted || !e.source || e.source === topWindow) return;
          var data = e.data, nonce = data && typeof data === 'object' ? data.vanePasswordFrame : null;
          // The time limit only ends the reading of the page's messages. A busy page can
          // deliver the frame's own later than that, and it is still the one asked for.
          if (typeof nonce !== 'string' || !armed.has(nonce)) { disarmExpired(); return; }
          armed.delete(nonce);
          // Vane's own message: it ends here.
          e.stopImmediatePropagation();
          var p = placement(e.source);
          if (!p) return;
          p.frameRect = nonce; placed = true;
          topWindow.webkit.messageHandlers.vanepw.postMessage(p);
        };
        topWindow.__vanePlacementMessage = placementMessage;
        if (!topWindow.__vanePlacementListener) topWindow.addEventListener('message', placementMessage, true);
        // The list hangs off a frame this window scrolls; the frame never hears about it.
        topWindow.addEventListener('scroll', function () {
          if (!placed) return;
          placed = false;
          topWindow.webkit.messageHandlers.vanepw.postMessage({ dismiss: 'scroll', frameScroll: true });
        }, true);
      }
      install(topWindow);
    })();
    """
}
