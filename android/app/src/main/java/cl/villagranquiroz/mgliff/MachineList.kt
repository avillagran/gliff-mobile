package cl.villagranquiroz.mgliff

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExtendedFloatingActionButton
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.LargeTopAppBar
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import uniffi.mgliff_core.Side

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MachineList(store: MachineStore, open: (Machine, Use) -> Unit) {
    var editing by remember { mutableStateOf<Machine?>(null) }
    Scaffold(
        topBar = { LargeTopAppBar(title = { Text(stringResource(R.string.app_name)) }) },
        floatingActionButton = {
            ExtendedFloatingActionButton(onClick = { editing = Machine() }) { Text(stringResource(R.string.add)) }
        },
    ) { inner ->
        if (store.machines.isEmpty()) {
            Box(Modifier.fillMaxSize().padding(inner).padding(32.dp), Alignment.Center) {
                Column(
                    Modifier.widthIn(max = 420.dp),
                    Arrangement.spacedBy(8.dp),
                    Alignment.CenterHorizontally,
                ) {
                    Text(stringResource(R.string.empty_title), style = MaterialTheme.typography.titleLarge)
                    Text(stringResource(R.string.empty_text), textAlign = TextAlign.Center)
                }
            }
        }
        LazyVerticalGrid(
            GridCells.Adaptive(320.dp),
            Modifier.padding(inner),
            contentPadding = PaddingValues(16.dp, 16.dp, 16.dp, 96.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
            horizontalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            items(store.machines, key = { it.id }) { machine ->
                MachineCard(machine, edit = { editing = machine }, open = { open(machine, it) })
            }
        }
    }
    editing?.let { machine ->
        MachineEditor(machine, known = store.machines.any { it.id == machine.id }, store) { editing = null }
    }
}

@Composable
private fun MachineCard(machine: Machine, edit: () -> Unit, open: (Use) -> Unit) {
    Card {
        Column(Modifier.padding(16.dp), Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(
                        machine.title,
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (machine.name.isNotEmpty()) {
                        Text(
                            machine.address,
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                TextButton(onClick = edit) { Text(stringResource(R.string.edit)) }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button({ open(Use.CONTROL) }, Modifier.weight(1f)) { Text(stringResource(R.string.control)) }
                FilledTonalButton({ open(Use.EXTRA_SCREEN) }, Modifier.weight(1f)) {
                    Text(stringResource(R.string.extra_screen))
                }
            }
        }
    }
}

@Composable
private fun MachineEditor(machine: Machine, known: Boolean, store: MachineStore, close: () -> Unit) {
    var draft by remember(machine.id) { mutableStateOf(machine) }
    AlertDialog(
        onDismissRequest = close,
        title = { Text(stringResource(if (known) R.string.edit_title else R.string.add)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), Arrangement.spacedBy(12.dp)) {
                OutlinedTextField(
                    draft.address,
                    { draft = draft.copy(address = it) },
                    Modifier.fillMaxWidth(),
                    label = { Text(stringResource(R.string.address)) },
                    placeholder = { Text(stringResource(R.string.address_example)) },
                    supportingText = { Text(stringResource(R.string.address_help)) },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Email, autoCorrectEnabled = false),
                )
                OutlinedTextField(
                    draft.name,
                    { draft = draft.copy(name = it) },
                    Modifier.fillMaxWidth(),
                    label = { Text(stringResource(R.string.name)) },
                    singleLine = true,
                )
                Text(stringResource(R.string.side), style = MaterialTheme.typography.labelLarge)
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    for ((side, name) in listOf(
                        Side.LEFT to R.string.left,
                        Side.RIGHT to R.string.right,
                        Side.ABOVE to R.string.above,
                        Side.BELOW to R.string.below,
                    )) {
                        FilterChip(
                            draft.side == side,
                            { draft = draft.copy(side = side) },
                            { Text(stringResource(name), maxLines = 1, style = MaterialTheme.typography.labelMedium) },
                        )
                    }
                }
                Text(stringResource(R.string.side_help), style = MaterialTheme.typography.bodySmall)
                if (known) {
                    TextButton({
                        store.remove(machine)
                        close()
                    }) { Text(stringResource(R.string.delete), color = MaterialTheme.colorScheme.error) }
                }
            }
        },
        confirmButton = {
            TextButton(
                {
                    store.put(draft)
                    close()
                },
                enabled = Address.parse(draft.address) != null,
            ) { Text(stringResource(R.string.save)) }
        },
        dismissButton = { TextButton(close) { Text(stringResource(R.string.cancel)) } },
    )
}
