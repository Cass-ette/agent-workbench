package com.cassette.workbench

import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.KeyboardArrowRight
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.*
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

private val inline = Regex("""\*\*([^*\n]+)\*\*|`([^`\n]+)`""")
private val heading = Regex("""^#{1,6}\s+""")

/** Text only. Agent replies may contain untrusted HTML, links and incomplete fences. */
internal fun chatMarkdown(text: String, codeBackground: Color): AnnotatedString = buildAnnotatedString {
    val code = SpanStyle(fontFamily = FontFamily.Monospace, fontSize = 14.sp, background = codeBackground)
    val bold = SpanStyle(fontWeight = FontWeight.SemiBold)
    var fenced = false
    for (raw in text.lineSequence()) {
        if (raw.trimStart().startsWith("```")) {
            fenced = !fenced
            continue
        }
        if (length > 0) append('\n')
        if (fenced) {
            withStyle(code) { append(raw) }
            continue
        }
        val header = heading.containsMatchIn(raw)
        val line = when {
            header -> raw.replaceFirst(heading, "")
            raw.startsWith("- ") || raw.startsWith("* ") -> "• " + raw.drop(2)
            else -> raw
        }
        if (header) pushStyle(bold)
        var index = 0
        for (match in inline.findAll(line)) {
            append(line.substring(index, match.range.first))
            if (match.groups[1] != null) withStyle(bold) { append(match.groupValues[1]) }
            else withStyle(code) { append(match.groupValues[2]) }
            index = match.range.last + 1
        }
        append(line.substring(index))
        if (header) pop()
    }
}

@Composable internal fun ChatMarkdown(text: String) {
    val bg = MaterialTheme.colorScheme.surfaceVariant
    val content = remember(text, bg) { chatMarkdown(text, bg) }
    Text(content, fontSize = 16.sp, lineHeight = 26.sp)
}

@Composable private fun Disclosure(title: String, trailing: @Composable RowScope.() -> Unit = {}, body: @Composable () -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(12.dp))) {
        Row(Modifier.fillMaxWidth().clickable { expanded = !expanded }.heightIn(min = 48.dp)
            .padding(horizontal = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(title, style = MaterialTheme.typography.labelLarge, modifier = Modifier.weight(1f))
            trailing()
            Icon(if (expanded) Icons.Outlined.KeyboardArrowDown else Icons.AutoMirrored.Outlined.KeyboardArrowRight,
                if (expanded) "收起" else "展开", Modifier.size(20.dp))
        }
        if (expanded) {
            HorizontalDivider()
            SelectionContainer { body() }
        }
    }
}

@Composable internal fun ChatActivities(items: List<String>) {
    Disclosure("本轮操作 · ${items.size}") {
        Text(items.joinToString("\n"), modifier = Modifier.padding(12.dp), lineHeight = 22.sp,
            style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
    }
}

private fun changeKind(line: String) = when {
    line.startsWith("+++") || line.startsWith("---") -> 0
    line.startsWith("+") -> 1
    line.startsWith("-") -> -1
    else -> 0
}

@Composable internal fun ChatChanges(diff: String) {
    val palette = LocalWorkbenchPalette.current
    val green = if (palette == WorkbenchPalette.light) Color(0xff276b32) else palette.color("green")
    val red = palette.color("red")
    val lines = remember(diff) { diff.lines() }
    val additions = remember(lines) { lines.count { changeKind(it) == 1 } }
    val deletions = remember(lines) { lines.count { changeKind(it) == -1 } }
    Disclosure("本轮文件改动", trailing = {
        Text("+$additions", color = green, style = MaterialTheme.typography.labelMedium)
        Text("−$deletions", color = red, style = MaterialTheme.typography.labelMedium)
    }) {
        val content = remember(lines, green, red) { buildAnnotatedString {
            lines.forEachIndexed { index, line ->
                if (index != 0) append('\n')
                when (changeKind(line)) {
                    1 -> withStyle(SpanStyle(color = green, background = green.copy(alpha = .1f))) { append(line) }
                    -1 -> withStyle(SpanStyle(color = red, background = red.copy(alpha = .1f))) { append(line) }
                    else -> append(line)
                }
            }
        } }
        Text(content, Modifier.padding(12.dp),
            style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace, lineHeight = 20.sp)
    }
}
