// AshFeatureFlags dashboard client. Appended after the Phoenix and LiveView
// browser bundles (globals `Phoenix` and `LiveView`); needs nothing from the
// host application's JavaScript.
(function () {
  var meta = function (name) {
    var el = document.querySelector("meta[name='" + name + "']");
    return el ? el.getAttribute("content") : null;
  };

  var socketPath = meta("aff-live-socket-path") || "/live";
  var liveSocket = new LiveView.LiveSocket(socketPath, Phoenix.Socket, {
    params: { _csrf_token: meta("csrf-token") }
  });

  liveSocket.connect();
  window.affLiveSocket = liveSocket;
})();
