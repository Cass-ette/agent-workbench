"use strict";
(() => {
    // Only the trusted copy-button clicks in chat.js request a copy. Do not
    // expose a WebView Java bridge or grant access to the system clipboard.
    function copy(text) {
        const onCopy = event => {
            event.preventDefault();
            event.clipboardData.setData("text/plain", text);
        };
        document.addEventListener("copy", onCopy);
        try { document.execCommand("copy"); }
        finally { document.removeEventListener("copy", onCopy); }
    }
    let follow = true;
    // chat.js only calls this handler synchronously from a trusted click.
    // The native side cancels every navigation, including this private URL.
    window.workbenchLink = rawHref => {
        if (typeof rawHref === "string" && rawHref.length <= 16384) {
            location.href = "workbench-link://open/" + encodeURIComponent(rawHref);
        }
    };
    const end = () => document.documentElement.scrollHeight;
    window.followChat = () => {
        follow = true;
        window.scrollTo(0, end());
    };
    window.addEventListener("scroll", () => {
        follow = end() - innerHeight - scrollY <= 3;
    }, {passive: true});
    window.addEventListener("resize", () => { if (follow) window.followChat(); });
    window.webkit = {messageHandlers: {transcript: {postMessage(data) {
        if (typeof data.copy === "string") copy(data.copy);
        if (data.height && follow) window.followChat();
    }}}};
    window.patchChat = patch => {
        const restore = !patch.preview && Number.isFinite(patch.restoreTop);
        if (patch.preview || restore) follow = false;
        window.updateChat(patch);
        if (restore) window.scrollTo(0, patch.restoreTop);
        if (follow) window.followChat();
        return true;
    };
})();
