// Parse TeX before Markdown can consume backslashes, underscores or alignment markers.
window.workbenchMath = function (md) {
    const limit = 8192

    function closing(src, from, end, marker) {
        for (let i = from; i < end; ++i) {
            if (src.startsWith(marker, i)) return i
            if (src[i] === "\\") ++i
            else if (src[i] === "`" || (marker === "$" && src[i] === "\n")) break
        }
        return -1
    }

    function inline(state, silent) {
        const src = state.src, pos = state.pos
        const open = src.startsWith("$$", pos) ? "$$" : src[pos] === "$" ? "$"
            : src.startsWith("\\(", pos) ? "\\(" : src.startsWith("\\[", pos) ? "\\[" : null
        if (!open) return false
        const start = pos + open.length
        // Avoid swallowing currency, escaped markup or half-finished streaming delimiters.
        if (open === "$" && (src[pos - 1] === "$" || /\s/.test(src[start]))) return false
        const close = open === "\\(" ? "\\)" : open === "\\[" ? "\\]" : open
        const end = closing(src, start, Math.min(state.posMax, start + limit), close)
        if (end <= start || end + close.length > state.posMax) return false
        if (open === "$" && (/\s/.test(src[end - 1]) || /[0-9]/.test(src[end + 1]))) return false
        const content = src.slice(start, end)
        // A price and the opening delimiter of a later formula can touch in Chinese prose.
        if (open === "$" && /^\d[\d,.]*\s*(?:[，。；：！？\u3400-\u9fff]|\s[A-Za-z]{2,})/.test(content)) return false
        if (!silent) {
            const token = state.push("math_inline", "span", 0)
            token.content = content
            token.markup = open
            token.meta = { raw: src.slice(pos, end + close.length) }
        }
        state.pos = end + close.length
        return true
    }

    function block(state, start, end, silent) {
        if (state.sCount[start] - state.blkIndent >= 4) return false
        const offset = state.bMarks[start] + state.tShift[start]
        const first = state.src.slice(offset, state.eMarks[start])
        const match = /^(?:\$\$|\\\[|\\begin\{((?:align(?:ed|at)?|equation|gather(?:ed)?|[pbBvV]?matrix|cases)\*?)\})/.exec(first)
        if (!match) return false
        const [open, environment] = match
        const close = environment ? "\\end{" + environment + "}" : open === "$$" ? "$$" : "\\]"
        for (let line = start; line < end && state.eMarks[line] - offset <= limit; ++line) {
            if (line > start && state.sCount[line] < state.blkIndent && !state.isEmpty(line)) break
            const from = line === start ? offset + open.length : state.bMarks[line] + state.tShift[line]
            const content = state.src.slice(from, state.eMarks[line])
            if (line > start && /^(?:`{3}|~{3})/.test(content)) break
            const at = closing(content, 0, content.length, close)
            if (at < 0) continue
            if (content.slice(at + close.length).trim()) return false
            if (silent) return true
            const raw = state.getLines(start, line + 1, state.blkIndent, false).trim()
            const token = state.push("math_block", "div", 0)
            token.content = environment ? raw : raw.slice(open.length, -close.length)
            token.meta = { raw }
            token.map = [start, line + 1]
            state.line = line + 1
            return true
        }
        return false
    }

    function render(tokens, index) {
        const token = tokens[index]
        const display = token.block || token.markup === "$$" || token.markup === "\\["
        const tag = token.block ? "div" : "span"
        try {
            if (!token.content.trim()) throw new Error("Empty formula")
            const html = window.katex.renderToString(token.content, {
                displayMode: display, trust: false, throwOnError: true,
                maxSize: 20, maxExpand: 250, strict: "ignore"
            })
            return "<" + tag + ' class="' + (display ? "math-display" : "math-inline") + '">' + html + "</" + tag + ">"
        } catch {
            return '<code class="math-source">' + md.utils.escapeHtml(token.meta.raw) + "</code>"
        }
    }

    md.inline.ruler.before("escape", "math_inline", inline)
    md.block.ruler.before("fence", "math_block", block, { alt: ["paragraph", "reference", "blockquote", "list"] })
    md.renderer.rules.math_inline = render
    md.renderer.rules.math_block = render
}
