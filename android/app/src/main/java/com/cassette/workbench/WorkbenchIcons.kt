@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package com.cassette.workbench

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp

@Composable
private fun IconHint(label: String, content: @Composable () -> Unit) {
    TooltipBox(positionProvider = TooltipDefaults.rememberPlainTooltipPositionProvider(),
        tooltip = { PlainTooltip { Text(label) } }, state = rememberTooltipState(), content = content)
}

@Composable
internal fun ActionIcon(@DrawableRes icon: Int, label: String, enabled: Boolean = true,
                        hasUpdate: Boolean = false, onClick: () -> Unit) {
    IconHint(label) {
        IconButton(onClick = onClick, enabled = enabled) {
            BadgedBox(badge = { if (hasUpdate) Badge() }) {
                Icon(painterResource(icon), label, Modifier.size(22.dp))
            }
        }
    }
}

@Composable
internal fun ClientIcon(client: String, modifier: Modifier = Modifier, label: String? = clientLabel(client)) {
    val drawable = when (client) {
        "codex" -> R.drawable.harness_codex
        "claude" -> R.drawable.harness_claude
        "agy" -> R.drawable.harness_agy
        else -> return
    }
    Icon(painterResource(drawable), label, modifier,
        tint = if (client == "agy") Color.Unspecified else LocalContentColor.current)
}

@Composable
internal fun ClientSelector(selected: String, clients: Collection<String>, enabled: Boolean = true,
                            onSelect: (String) -> Unit) {
    val shape = RoundedCornerShape(8.dp)
    Row(Modifier.selectableGroup().clip(shape).background(MaterialTheme.colorScheme.surfaceVariant)) {
        clients.forEach { id ->
            val active = id == selected
            IconHint(clientLabel(id)) {
                Box(Modifier.size(48.dp).clip(shape)
                    .background(if (active) MaterialTheme.colorScheme.primaryContainer else Color.Transparent)
                    .selectable(active, enabled = enabled, role = Role.RadioButton, onClick = { onSelect(id) }),
                    contentAlignment = Alignment.Center) {
                    ClientIcon(id, Modifier.size(24.dp))
                    if (active) HorizontalDivider(Modifier.align(Alignment.BottomCenter).width(20.dp),
                        thickness = 2.dp, color = MaterialTheme.colorScheme.primary)
                }
            }
        }
    }
}
