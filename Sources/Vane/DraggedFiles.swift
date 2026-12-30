import AppKit
import UniformTypeIdentifiers
import WebKit

/// The files a drag holds, in `dataTransfer.items` while it is still over the page. Chrome lists
/// them there (that each is a file, and its type; never a name or its contents), as the HTML
/// standard says. WebKit lists nothing until the drop (WebKit bug 233555), so a page that looks
/// for a file before it takes a drag refuses every one.
@MainActor enum DraggedFiles {
    private static let event = "vane-dragged-files"

    /// What the page gets matters only to itself, so it may as well see, or fake, the event.
    static let script = """
    (() => {
      const Transfer = window.DataTransfer && DataTransfer.prototype;
      const real = Transfer && Object.getOwnPropertyDescriptor(Transfer, 'items');
      if (!real || !real.get || !window.DataTransferItem || !window.DataTransferItemList) return;
      const get = real.get, lists = new WeakMap();
      const value = (value, enumerable = false) => ({ value, enumerable, configurable: true });
      // ponytail: a frame inside the page is not told what is dragged, and says one file of no
      // known type. Name each frame to `tell` if a site in a frame needs the type or the count.
      let types = [''];
      addEventListener('\(event)', e => {
        if (Array.isArray(e.detail)) types = e.detail;
        e.stopImmediatePropagation();
      }, true);
      const file = type => Object.create(DataTransferItem.prototype, {
        kind: value('file', true), type: value(type, true),
        getAsFile: value(() => null), getAsString: value(() => {}), webkitGetAsEntry: value(() => null),
        getAsFileSystemHandle: value(async () => null) });
      Object.defineProperty(Transfer, 'items', { ...real, get() {
        const items = get.call(this);
        // Files alone, none of them readable: files from the Mac, not dropped yet. A picture
        // dragged from a page also has its address and markup.
        const kinds = this.types;
        // A drop or a paste hands out the files themselves: what is missing then stays missing.
        if (window.event && /^(?:drop|paste)$/.test(window.event.type)) return items;
        if (items.length || !types.length || kinds.length !== 1 || kinds[0] !== 'Files' || this.files.length) return items;
        if (!lists.has(this)) {
          const own = { length: value(types.length), add: value(() => null), remove: value(() => {}), clear: value(() => {}) };
          types.forEach((type, index) => { own[index] = value(file(type), true); });
          lists.set(this, Object.create(DataTransferItemList.prototype, own));
        }
        return lists.get(this);
      } });
    })();
    """

    /// Before WebKit hears of the drag, so that the page knows by its first `dragenter`.
    static func tell(_ web: WKWebView, _ drag: any NSDraggingInfo) {
        let paths = drag.draggingPasteboard.propertyList(forType: .init("NSFilenamesPboardType")) as? [String] ?? []
        let types = paths.isEmpty ? [""] : paths.map(type)
        // Without a gesture: a drag passing over a page is not a click on it.
        let run = NSSelectorFromString("_evaluateJavaScriptWithoutUserGesture:completionHandler:")
        guard web.responds(to: run), let data = try? JSONEncoder().encode(types) else { return }
        web.perform(run, with: "dispatchEvent(new CustomEvent('\(event)', { detail: \(String(decoding: data, as: UTF8.self)) }))", with: nil)
    }

    /// By name alone, never opening the file; most folders have none.
    static func type(_ path: String) -> String {
        UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType ?? ""
    }
}
