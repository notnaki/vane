import WebKit

/// Whether a page is sharing a screen or window (Meet presenting, Zoom, Teams…), for the
/// yellow outline on its page. WebKit has no public display-capture state, so the page's
/// own `getDisplayMedia` is watched instead.
///
/// ponytail: main frame only, in the page's world. A page can spoof this, but all that buys
/// it is an outline on itself. A capture started in an iframe goes unmarked; watch frames
/// if a calling site turns out to share from one.
@MainActor enum ScreenShare {
    static let messageName = "vanescreenshare"

    static let script = """
    (() => {
      const devices = navigator.mediaDevices;
      if (!devices || typeof devices.getDisplayMedia !== 'function') return;
      const handler = webkit.messageHandlers.vanescreenshare;
      const live = new Set();
      let shown = false;
      function report() {
        const on = Array.from(live).some(track => track.readyState === 'live');
        // Never let the indicator break the page's own call.
        if (on !== shown) { shown = on; try { handler.postMessage(on); } catch {} }
      }
      function drop(track) { live.delete(track); report(); }
      function watch(track) {
        live.add(track);
        track.addEventListener('ended', () => drop(track));
      }
      const getDisplayMedia = devices.getDisplayMedia;
      devices.getDisplayMedia = async function (...args) {
        const stream = await getDisplayMedia.apply(this, args);
        stream.getVideoTracks().forEach(watch);
        report();
        return stream;
      };
      // 'ended' only fires when the browser stops a track; Meet's own Stop presenting calls
      // stop(). A clone keeps the capture alive after its original stops.
      const proto = MediaStreamTrack.prototype, stop = proto.stop, clone = proto.clone;
      proto.stop = function () { stop.call(this); if (live.has(this)) drop(this); };
      proto.clone = function () { const copy = clone.call(this); if (live.has(this)) watch(copy); return copy; };
    })();
    """

    static func receive(_ message: WKScriptMessage, tab: Tab) {
        guard message.frameInfo.isMainFrame, let on = message.body as? Bool else { return }
        tab.sharingScreen = on
    }
}
