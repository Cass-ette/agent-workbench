"use strict";
(() => {
    const list = document.getElementById("messages");
    const md = window.markdownit({html: false, linkify: true, breaks: true})
        .use(window.workbenchMath);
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
        for (const link of content.querySelectorAll("a")) {
            if (!/^https?:\/\//i.test(link.getAttribute("href") || "")) link.removeAttribute("href");
        }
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
    window.updateChat = ({keep, messages, title, colors, icon}) => {
        const style = document.documentElement.style;
        for (const [key, value] of Object.entries(colors)) style.setProperty("--" + key, value);
        if (icon) style.setProperty("--icon", "url(data:image/png;base64," + icon + ")");
        while (list.childElementCount > keep) list.lastElementChild.remove();
        for (const row of messages) {
            list.append(row.role === "user" ? element("article", "user", row.text) : reply(row.text, title));
        }
        return Math.ceil(list.getBoundingClientRect().height);
    };
    // A loaded math font or split-view resize can reflow text after a patch.
    new ResizeObserver(() => {
        const height = Math.ceil(list.getBoundingClientRect().height);
        if (height) window.webkit.messageHandlers.transcript.postMessage({height});
    }).observe(list);
})();
