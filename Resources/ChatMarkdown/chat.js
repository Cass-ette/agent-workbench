"use strict";
(() => {
    const list = document.getElementById("messages");
    const md = window.markdownit({html: false, linkify: true, breaks: true})
        .use(window.workbenchMath);
    // Linkify otherwise includes the rest of a Chinese sentence in a URL.
    // Keep the same indices in the original text. Explicit links are unchanged.
    for (const method of ["match", "matchAtStart"]) {
        const find = md.linkify[method].bind(md.linkify);
        md.linkify[method] = text => find(text.replace(/[。，：；！？、）】》」”’]/g, " "));
    }
    const validate = md.validateLink;
    md.validateLink = href => /^file:\/\/\/(?!\/)/i.test(href) || validate(href);
    // Even markdown image destinations must never issue background requests.
    md.renderer.rules.image = (tokens, i) => md.utils.escapeHtml(tokens[i].content || "[图片]");
    md.renderer.rules.table_open = () => '<div class="table"><table>';
    md.renderer.rules.table_close = () => '</table></div>';
    const element = (tag, cls, text) => {
        const node = document.createElement(tag);
        if (cls) node.className = cls;
        if (text) node.textContent = text;
        return node;
    };

    function copyButton(text, label) {
        const copy = element("button", "copy");
        copy.title = label;
        copy.setAttribute("aria-label", label);
        copy.addEventListener("click", event => {
            if (!event.isTrusted) return;
            window.webkit.messageHandlers.transcript.postMessage({copy: text});
            copy.classList.add("copied");
            setTimeout(() => copy.classList.remove("copied"), 1000);
        });
        return copy;
    }

    // Keep the destination relative to the conversation, never to the HTML
    // resource. Only the native reader can resolve files in its own project.
    function bindLink(link) {
        const href = (link.getAttribute("href") || "").replace(/^file:\/\/\//i, "/");
        const web = /^https?:\/\/[^/\\\s]/i.test(href);
        link.removeAttribute("href");
        if (!href || href.length > 16384 || /[\u0000-\u001f\u007f]/.test(href)) return;
        if (web) {
            try {
                const url = new URL(href);
                if (!url.hostname || url.username || url.password || href.includes("\\")) {
                    return;
                }
            } catch { return; }
            link.setAttribute("href", href);
            link.title = href;
        } else {
            let path;
            try { path = decodeURIComponent(href.split(/[?#]/, 1)[0]); } catch { return; }
            if (!path || /^[/\\]{2}|[\u0000-\u001f\u007f]/.test(path) ||
                (/^[a-z][a-z\d+.-]*:/i.test(path) && !/^[a-z]:[/\\]/i.test(path))) return;
            link.title = path;
            link.setAttribute("role", "link");
            link.tabIndex = 0;
        }
        link.classList.add("chat-link");
        const open = event => {
            event.preventDefault();
            if (!event.isTrusted) return;
            if (window.workbenchLink) window.workbenchLink(href);
            else window.webkit.messageHandlers.transcript.postMessage({link: href});
        };
        link.addEventListener("click", open);
        if (!web) link.addEventListener("keydown", event => {
            if (event.key === "Enter" && !event.repeat) open(event);
        });
    }

    // Preserve user input literally, including Markdown punctuation.
    function question(text) {
        const article = element("article", "user");
        let index = 0;
        const source = text.replace(/[\u3400-\u9fff](?=https?:\/\/)/gi, " ");
        for (const match of md.linkify.match(source) || []) {
            if (!/^https?:\/\//i.test(match.raw)) continue;
            const link = element("a", "", text.slice(match.index, match.lastIndex));
            link.setAttribute("href", md.normalizeLink(match.url));
            bindLink(link);
            article.append(text.slice(index, match.index), link);
            index = match.lastIndex;
        }
        article.append(text.slice(index));
        return article;
    }

    function reply(text, title) {
        const article = element("article", "assistant");
        const header = element("header");
        header.append(element("span", "mark"), element("strong", "", title), copyButton(text, "复制原文"));
        const content = element("div", "markdown");
        try {
            content.innerHTML = md.render(text);
        } catch {
            content.append(element("div", "plain", text));
        }
        for (const link of content.querySelectorAll("a")) bindLink(link);
        for (const code of content.querySelectorAll("pre > code")) {
            const pre = code.parentElement;
            const language = code.className.replace(/^language-/, "");
            const source = code.textContent;
            const box = element("div", "code");
            const bar = element("header");
            bar.append(element("span", "", language), copyButton(source, "复制代码"));
            if (language === "diff") {
                code.replaceChildren(...source.split("\n").map(line => {
                    const cls = line.startsWith("+") ? "addition" : line.startsWith("-") ? "removal" : "";
                    return element("div", cls, line);
                }));
            }
            pre.replaceWith(box);
            box.append(bar, pre);
        }
        article.append(header, content);
        return article;
    }

    // The native scroll view and activity disclosures stay mounted. Keep
    // previous replies (including selections) intact during streaming.
    window.updateChat = ({keep, messages, title, colors, icon, preview}) => {
        const style = document.documentElement.style;
        document.body.classList.toggle("preview", !!preview);
        for (const [key, value] of Object.entries(colors)) style.setProperty("--" + key, value);
        if (icon) style.setProperty("--icon", 'url("data:image/png;base64,' + icon + '")');
        while (list.childElementCount > keep) list.lastElementChild.remove();
        for (const row of messages) {
            list.append(row.role === "user" ? question(row.text) : reply(row.text, title));
        }
        return Math.ceil(list.getBoundingClientRect().height);
    };
    // A loaded math font or split-view resize can reflow text after a patch.
    new ResizeObserver(() => {
        const height = Math.ceil(list.getBoundingClientRect().height);
        if (height) window.webkit.messageHandlers.transcript.postMessage({height});
    }).observe(list);
})();
