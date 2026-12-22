import SwiftUI
import UIKit
import WebKit

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

struct LocalWebContentView: UIViewRepresentable {
    let fileURL: URL?
    let inlineHTML: String?
    let artifact: FileAttachment?
    var inlineMode: Bool = false
    var allowInternalScroll: Bool = false
    var onHeightChange: ((CGFloat) -> Void)? = nil
    let onStateChange: ([String: JSONValue]) -> Void
    let onSubmit: ([String: JSONValue], String?) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var themeName: String { colorScheme == .dark ? "dark" : "light" }
    private var uiStyle: UIUserInterfaceStyle { colorScheme == .dark ? .dark : .light }

    func makeCoordinator() -> Coordinator {
        Coordinator(initialTheme: themeName, onHeightChange: onHeightChange, onStateChange: onStateChange, onSubmit: onSubmit)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        let ucc = WKUserContentController()

        if artifact != nil || inlineMode {
            ucc.add(WeakScriptMessageHandler(target: context.coordinator), name: "xuyuBridge")
        }

        // 1. 全量注入絮语浅色/深色主题桥接（同步软件外观、CSS 变量、data-theme 与 window.xuyu.theme）
        let themeJS = """
        (function() {
          var currentTheme = \(Self.jsString(themeName));
          var themeListeners = [];

          function ensureThemeBase() {
            var root = document.documentElement;
            if (!root) return;
            var host = document.head || root;
            if (!document.querySelector('meta[name="color-scheme"]')) {
              var m = document.createElement('meta');
              m.name = 'color-scheme';
              m.content = 'light dark';
              host.appendChild(m);
            }
            if (!document.getElementById('xuyu-theme-base')) {
              var st = document.createElement('style');
              st.id = 'xuyu-theme-base';
              st.textContent = [
                ':root, html[data-theme="light"] {',
                '  color-scheme: light;',
                '  --xuyu-bg: #FAFAFA;',
                '  --xuyu-surface: #FFFFFF;',
                '  --xuyu-surface-subtle: #F1F1EF;',
                '  --xuyu-ink: #111113;',
                '  --xuyu-secondary-ink: #636366;',
                '  --xuyu-tertiary-ink: #9A9A9E;',
                '  --xuyu-border: rgba(0, 0, 0, 0.08);',
                '  --xuyu-accent: #111113;',
                '  --xuyu-accent-soft: #ECECE9;',
                '}',
                'html[data-theme="dark"] {',
                '  color-scheme: dark;',
                '  --xuyu-bg: #0C0C0E;',
                '  --xuyu-surface: #151518;',
                '  --xuyu-surface-subtle: #1A1A1D;',
                '  --xuyu-ink: #F2F2F0;',
                '  --xuyu-secondary-ink: #98989D;',
                '  --xuyu-tertiary-ink: #636368;',
                '  --xuyu-border: rgba(255, 255, 255, 0.10);',
                '  --xuyu-accent: #F2F2F0;',
                '  --xuyu-accent-soft: #242427;',
                '}',
                ':where(html, body) {',
                '  background-color: var(--xuyu-bg);',
                '  color: var(--xuyu-ink);',
                '}'
              ].join('\\n');
              host.insertBefore(st, host.firstChild);
            }
          }

          function applyTheme(next) {
            var t = (next === 'dark') ? 'dark' : 'light';
            var changed = (currentTheme !== t);
            currentTheme = t;
            ensureThemeBase();
            var root = document.documentElement;
            if (root) {
              root.setAttribute('data-theme', t);
              root.style.colorScheme = t;
              root.classList.toggle('dark', t === 'dark');
              root.classList.toggle('light', t === 'light');
            }
            if (window.xuyu) {
              window.xuyu.theme = t;
            }
            if (changed) {
              for (var i = 0; i < themeListeners.length; i++) {
                try { themeListeners[i](t); } catch (e) {}
              }
              try {
                window.dispatchEvent(new CustomEvent('xuyu:themechange', { detail: { theme: t } }));
              } catch (e) {}
            }
          }

          window.xuyu = Object.assign(window.xuyu || {}, {
            theme: currentTheme,
            onThemeChange: function(fn) {
              if (typeof fn === 'function') themeListeners.push(fn);
            }
          });
          window.__xuyuApplyTheme = applyTheme;

          applyTheme(currentTheme);
          document.addEventListener('DOMContentLoaded', function() { applyTheme(currentTheme); }, { once: true });
        })();
        """
        ucc.addUserScript(WKUserScript(source: themeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        // 2. 双向状态 Artifact 桥接与自动 DOM 采集（仅带 artifact 元数据时启用）
        if let art = artifact {
            let initJSON = JSONValue.encodeDictToJSONString(art.state ?? [:])
            let mode = art.mode ?? "synced"
            let status = art.status ?? "open"
            let js = """
            (function() {
              var initialState = \(initJSON);
              var lastManualAt = 0;
              var autoTimer = null;

              function postState(st) {
                try {
                  window.webkit.messageHandlers.xuyuBridge.postMessage({ type: 'setState', state: st });
                } catch (e) {}
              }

              window.xuyu = Object.assign(window.xuyu || {}, {
                artifactId: \(Self.jsString(art.id)),
                mode: \(Self.jsString(mode)),
                status: \(Self.jsString(status)),
                state: (initialState && typeof initialState === 'object' && !Array.isArray(initialState)) ? Object.assign({}, initialState) : {},
                _listeners: [],
                setState: function(next) {
                  if (!next || typeof next !== 'object' || Array.isArray(next)) return;
                  lastManualAt = Date.now();
                  this.state = Object.assign({}, next);
                  postState(this.state);
                  for (var i = 0; i < this._listeners.length; i++) {
                    try { this._listeners[i](this.state); } catch (e) {}
                  }
                },
                submit: function(payload, summary) {
                  var data = (payload && typeof payload === 'object' && !Array.isArray(payload)) ? payload : this.state;
                  this.state = Object.assign({}, data);
                  this.status = 'submitted';
                  try {
                    window.webkit.messageHandlers.xuyuBridge.postMessage({
                      type: 'submit',
                      state: this.state,
                      summary: (typeof summary === 'string') ? summary : ''
                    });
                  } catch (e) {}
                },
                onStateChange: function(fn) {
                  if (typeof fn === 'function') this._listeners.push(fn);
                }
              });

              function fieldKey(el) {
                if (!el || !el.tagName) return null;
                var tag = el.tagName.toLowerCase();
                if (tag !== 'input' && tag !== 'textarea' && tag !== 'select') return null;
                if (el.type === 'password' || el.type === 'file' || el.type === 'submit' || el.type === 'button') return null;
                return el.getAttribute('data-xuyu-key') || el.name || el.id || null;
              }

              function readControlValue(el) {
                var tag = el.tagName.toLowerCase();
                if (tag === 'select') {
                  if (el.multiple) {
                    return Array.prototype.slice.call(el.selectedOptions || []).map(function(o) { return o.value; });
                  }
                  return el.value;
                }
                if (el.type === 'checkbox') {
                  if (el.name) {
                    var peers = document.querySelectorAll('input[type="checkbox"][name="' + CSS.escape(el.name) + '"]');
                    if (peers.length > 1) {
                      return Array.prototype.slice.call(peers).filter(function(p) { return p.checked; }).map(function(p) { return p.value || 'on'; });
                    }
                  }
                  return !!el.checked;
                }
                if (el.type === 'radio') {
                  return el.checked ? el.value : undefined;
                }
                if (el.type === 'range' || el.type === 'number') {
                  var num = Number(el.value);
                  return isNaN(num) ? el.value : num;
                }
                return el.value;
              }

              function hydrateDOM() {
                var st = window.xuyu.state || {};
                var keys = Object.keys(st);
                if (!keys.length) return;
                var controls = document.querySelectorAll('input, textarea, select');
                for (var i = 0; i < controls.length; i++) {
                  var el = controls[i];
                  var k = fieldKey(el);
                  if (!k || !(k in st)) continue;
                  var val = st[k];
                  var tag = el.tagName.toLowerCase();
                  try {
                    if (el.type === 'checkbox') {
                      if (Array.isArray(val)) {
                        el.checked = val.indexOf(el.value) !== -1;
                      } else {
                        el.checked = !!val;
                      }
                    } else if (el.type === 'radio') {
                      el.checked = (String(el.value) === String(val));
                    } else if (tag === 'select' && el.multiple && Array.isArray(val)) {
                      for (var j = 0; j < el.options.length; j++) {
                        el.options[j].selected = val.indexOf(el.options[j].value) !== -1;
                      }
                    } else if (val !== null && val !== undefined) {
                      el.value = String(val);
                    }
                  } catch (e) {}
                }
              }

              function onAutoChange(ev) {
                var el = ev.target;
                var k = fieldKey(el);
                if (!k) return;
                var val = readControlValue(el);
                if (val === undefined) return;
                if (autoTimer) clearTimeout(autoTimer);
                autoTimer = setTimeout(function() {
                  if (Date.now() - lastManualAt < 120) return;
                  var next = Object.assign({}, window.xuyu.state || {});
                  next[k] = val;
                  window.xuyu.state = next;
                  postState(next);
                }, 220);
              }

              document.addEventListener('DOMContentLoaded', hydrateDOM, { once: true });
              document.addEventListener('input', onAutoChange, true);
              document.addEventListener('change', onAutoChange, true);
            })();
            """
            ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        // 3. 内联模式高度自适应监测（解除 100vh 撑高死循环，精确测量并上报真实内容高度）
        if inlineMode {
            let resizeJS = """
            (function() {
              var lastH = 0;
              var timer = null;
              function ensureInlineCSS() {
                if (document.getElementById('xuyu-inline-fit')) return;
                var host = document.head || document.documentElement;
                if (!host) return;
                var st = document.createElement('style');
                st.id = 'xuyu-inline-fit';
                st.textContent = [
                  'html, body { height: auto !important; min-height: 0 !important; }',
                  'iframe { min-height: 560px; }'
                ].join('\\n');
                host.appendChild(st);
              }
              function measureHeight() {
                var body = document.body;
                if (!body) return 0;
                var maxBottom = 0;
                var kids = body.children;
                for (var i = 0; i < kids.length; i++) {
                  var el = kids[i];
                  var cs = window.getComputedStyle(el);
                  if (cs.display === 'none' || cs.visibility === 'hidden' || cs.position === 'fixed') continue;
                  var r = el.getBoundingClientRect();
                  var mb = parseFloat(cs.marginBottom) || 0;
                  var b = r.bottom + (window.scrollY || 0) + mb;
                  if (b > maxBottom) maxBottom = b;
                }
                var pb = parseFloat(window.getComputedStyle(body).paddingBottom) || 0;
                var contentH = maxBottom > 0 ? Math.ceil(maxBottom + pb) : 0;
                var bodyH = Math.ceil(Math.max(body.offsetHeight || 0, body.getBoundingClientRect().height || 0));
                return Math.max(contentH, bodyH);
              }
              function report() {
                try {
                  ensureInlineCSS();
                  var h = measureHeight();
                  if (h > 20 && Math.abs(h - lastH) > 3) {
                    lastH = h;
                    window.webkit.messageHandlers.xuyuBridge.postMessage({ type: 'resize', height: h });
                  }
                } catch (e) {}
              }
              function schedule() {
                if (timer) clearTimeout(timer);
                timer = setTimeout(report, 100);
              }
              window.__xuyuReportHeight = function() {
                lastH = 0;
                report();
              };
              window.addEventListener('DOMContentLoaded', function() {
                ensureInlineCSS();
                report();
                setTimeout(report, 220);
                setTimeout(report, 650);
                if (typeof ResizeObserver !== 'undefined' && document.body) {
                  try { new ResizeObserver(schedule).observe(document.body); } catch (e) {}
                }
                if (typeof MutationObserver !== 'undefined' && document.body) {
                  try { new MutationObserver(schedule).observe(document.body, { childList: true, subtree: true, attributes: true }); } catch (e) {}
                }
              });
              window.addEventListener('load', schedule);
            })();
            """
            ucc.addUserScript(WKUserScript(source: resizeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        cfg.userContentController = ucc

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = context.coordinator
        web.overrideUserInterfaceStyle = uiStyle
        web.isOpaque = false
        let bg = inlineMode ? UIColor.clear : UIColor(Theme.background)
        web.backgroundColor = bg
        web.scrollView.backgroundColor = bg
        if inlineMode {
            web.scrollView.isScrollEnabled = allowInternalScroll
            web.scrollView.bounces = allowInternalScroll
        }
        if let html = inlineHTML {
            web.loadHTMLString(html, baseURL: fileURL?.deletingLastPathComponent())
        } else if let url = fileURL {
            web.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onHeightChange = onHeightChange
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onSubmit = onSubmit
        uiView.overrideUserInterfaceStyle = uiStyle
        let bg = inlineMode ? UIColor.clear : UIColor(Theme.background)
        uiView.backgroundColor = bg
        uiView.scrollView.backgroundColor = bg
        if inlineMode {
            uiView.scrollView.isScrollEnabled = allowInternalScroll
            uiView.scrollView.bounces = allowInternalScroll
        }
        if context.coordinator.lastTheme != themeName {
            context.coordinator.lastTheme = themeName
            uiView.evaluateJavaScript("window.__xuyuApplyTheme && window.__xuyuApplyTheme('\(themeName)');", completionHandler: nil)
        }
    }

    private static func jsString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var lastTheme: String
        var onHeightChange: ((CGFloat) -> Void)?
        var onStateChange: ([String: JSONValue]) -> Void
        var onSubmit: ([String: JSONValue], String?) -> Void

        init(initialTheme: String,
             onHeightChange: ((CGFloat) -> Void)?,
             onStateChange: @escaping ([String: JSONValue]) -> Void,
             onSubmit: @escaping ([String: JSONValue], String?) -> Void) {
            self.lastTheme = initialTheme
            self.onHeightChange = onHeightChange
            self.onStateChange = onStateChange
            self.onSubmit = onSubmit
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript("window.__xuyuApplyTheme && window.__xuyuApplyTheme('\(lastTheme)'); window.__xuyuReportHeight && window.__xuyuReportHeight();", completionHandler: nil)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            // App 切后台（例如从 Bark 通知跳回）时系统可能回收 WebContent 进程，自动重载杜绝白屏/空白
            webView.reload()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "xuyuBridge",
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            if type == "resize" {
                let rawH = (body["height"] as? NSNumber)?.doubleValue ?? 0
                if rawH > 0 {
                    DispatchQueue.main.async { [weak self] in
                        self?.onHeightChange?(CGFloat(rawH))
                    }
                }
                return
            }
            let rawState = body["state"] as? [String: Any] ?? [:]
            let mapped = rawState.mapValues { JSONValue.fromAny($0) }
            if type == "setState" {
                DispatchQueue.main.async { [weak self] in
                    self?.onStateChange(mapped)
                }
            } else if type == "submit" {
                let summary = (body["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async { [weak self] in
                    self?.onSubmit(mapped, (summary?.isEmpty ?? true) ? nil : summary)
                }
            }
        }
    }
}
