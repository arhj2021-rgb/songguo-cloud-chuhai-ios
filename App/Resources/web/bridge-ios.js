(function () {
  "use strict";

  var pending = {};
  var seq = 0;

  window.__iosResolve = function (id, json) {
    var resolve = pending[id];
    if (!resolve) return;
    delete pending[id];
    try {
      resolve(JSON.parse(json));
    } catch (e) {
      resolve({ ok: false, error: "返回数据异常" });
    }
  };

  var names = [
    "bootstrap", "get_state", "parse_all", "select_node", "set_mode",
    "refresh_latency", "connect", "disconnect", "back_home", "traffic", "set_page",
    "set_keep_alive", "read_clipboard", "scan_qr",
    "get_history", "connect_history", "delete_history", "clear_history"
  ];

  var api = {};
  names.forEach(function (name) {
    api[name] = function () {
      var args = Array.prototype.slice.call(arguments);
      return new Promise(function (resolve) {
        var id = String(++seq);
        pending[id] = resolve;
        try {
          window.webkit.messageHandlers.native.postMessage({
            id: id,
            method: name,
            args: args
          });
        } catch (e) {
          delete pending[id];
          resolve({ ok: false, error: "本地接口调用失败" });
        }
      });
    };
  });

  window.pywebview = { api: api };
  window.dispatchEvent(new Event("pywebviewready"));
})();