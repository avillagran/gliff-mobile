package cl.villagranquiroz.mgliff

import android.view.WindowManager
import androidx.activity.compose.LocalActivity
import androidx.compose.foundation.background
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ElevatedCard
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import uniffi.mgliff_core.EndReason

/** The computer's screen, edge to edge, and what goes over it. */
@Composable
fun SessionScreen(session: Session, publicKey: () -> String, copied: () -> String?, leave: () -> Unit) {
    FullScreen()
    val context = LocalContext.current
    val screen = remember(session) { ScreenView(context, session) }
    var panel by remember { mutableStateOf(false) }
    var statistics by remember { mutableStateOf(false) }
    Box(Modifier.fillMaxSize().background(Color.Black)) {
        AndroidView({ screen }, Modifier.fillMaxSize())
        Column(
            Modifier.align(Alignment.TopCenter),
            Arrangement.spacedBy(8.dp),
            Alignment.CenterHorizontally,
        ) {
            Surface(
                { panel = !panel },
                Modifier.padding(top = 4.dp).alpha(if (panel) 1f else 0.5f),
                shape = MaterialTheme.shapes.large,
                color = MaterialTheme.colorScheme.surfaceContainerHigh,
            ) {
                Text(
                    stringResource(if (panel) R.string.hide else R.string.controls),
                    Modifier.padding(14.dp, 4.dp),
                    style = MaterialTheme.typography.labelMedium,
                )
            }
            if (panel) {
                Surface(
                    shape = MaterialTheme.shapes.extraLarge,
                    color = MaterialTheme.colorScheme.surfaceContainerHigh,
                ) {
                    Row(
                        Modifier.horizontalScroll(rememberScrollState()).padding(12.dp, 4.dp),
                        Arrangement.spacedBy(8.dp),
                        Alignment.CenterVertically,
                    ) {
                        FilterChip(
                            screen.keyboardShown,
                            { screen.showKeyboard(!screen.keyboardShown) },
                            { Text(stringResource(R.string.keyboard)) },
                        )
                        TextButton({ copied()?.let { session.gliff?.setClipboardText(it) } }) {
                            Text(stringResource(R.string.send_clipboard))
                        }
                        FilterChip(statistics, { statistics = !statistics }, { Text(stringResource(R.string.statistics)) })
                        TextButton(leave) {
                            Text(stringResource(R.string.disconnect), color = MaterialTheme.colorScheme.error)
                        }
                    }
                }
            }
            if (statistics) Statistics(session)
        }
        if (screen.keyboardShown) KeyRow(screen, Modifier.align(Alignment.BottomCenter).imePadding())
        if (session.state != Session.State.Live) {
            ElevatedCard(Modifier.align(Alignment.Center).padding(16.dp).widthIn(max = 460.dp).imePadding()) {
                Column(
                    Modifier.verticalScroll(rememberScrollState()).padding(24.dp),
                    Arrangement.spacedBy(14.dp),
                    Alignment.CenterHorizontally,
                ) { Status(session, publicKey, leave) }
            }
        }
    }
}

/** Hide the system's bars and keep the display on while this is there. */
@Composable
private fun FullScreen() {
    val window = LocalActivity.current?.window ?: return
    DisposableEffect(window) {
        val bars = WindowCompat.getInsetsController(window, window.decorView)
        bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        bars.hide(WindowInsetsCompat.Type.systemBars())
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        onDispose {
            bars.show(WindowInsetsCompat.Type.systemBars())
            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        }
    }
}

@Composable
private fun Statistics(session: Session) {
    val info = session.info
    val size = if (info == null) "" else "${info.width}×${info.height}  "
    Surface(shape = MaterialTheme.shapes.large, color = MaterialTheme.colorScheme.surfaceContainerHigh) {
        Text(
            size + "%.0f fps  %.1f Mbit/s  %.1f ms".format(session.stats.fps, session.stats.mbit, session.decodeMs),
            Modifier.padding(12.dp, 6.dp),
            fontFamily = FontFamily.Monospace,
            style = MaterialTheme.typography.labelMedium,
        )
    }
}

/** The keys an on-screen keyboard lacks. */
@Composable
private fun KeyRow(screen: ScreenView, modifier: Modifier) {
    Surface(modifier.fillMaxWidth().height(ScreenView.KEY_ROW.dp)) {
        Row(
            Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 8.dp),
            Arrangement.spacedBy(4.dp),
            Alignment.CenterVertically,
        ) {
            val key = @Composable { name: String, code: UInt ->
                TextButton({ screen.press(code) }) { Text(name) }
            }
            key("esc", 1u)
            key("tab", 15u)
            for ((name, code) in listOf("ctrl" to 29u, "alt" to 56u, "super" to 125u, "shift" to 42u)) {
                // Stays down for the next key.
                FilterChip(
                    code in screen.held,
                    { screen.held = if (code in screen.held) screen.held - code else screen.held + code },
                    { Text(name) },
                )
            }
            key("←", 105u)
            key("↓", 108u)
            key("↑", 103u)
            key("→", 106u)
            key("home", 102u)
            key("end", 107u)
            key("pgup", 104u)
            key("pgdn", 109u)
            key("del", 111u)
        }
    }
}

// Before and after

@Composable
private fun Status(session: Session, publicKey: () -> String, leave: () -> Unit) {
    val name = session.machine.title
    when (val state = session.state) {
        Session.State.Connecting -> {
            CircularProgressIndicator()
            Body(stringResource(R.string.connecting, name))
            TextButton(leave) { Text(stringResource(R.string.cancel)) }
        }
        Session.State.Reconnecting -> {
            CircularProgressIndicator()
            Body(stringResource(R.string.reconnecting))
            TextButton(leave) { Text(stringResource(R.string.disconnect)) }
        }
        is Session.State.Ended -> Ending(session, state.reason, name, publicKey, leave)
        Session.State.Live -> {}
    }
}

@Composable
private fun Ending(
    session: Session,
    reason: EndReason,
    name: String,
    publicKey: () -> String,
    leave: () -> Unit,
) {
    val again = @Composable { Choices(R.string.try_again, leave) { session.connect() } }
    val back = @Composable { Button(leave) { Text(stringResource(R.string.back)) } }
    when (reason) {
        is EndReason.HostKeyUnknown -> {
            Title(stringResource(R.string.new_key_title))
            Body(stringResource(R.string.new_key_text, name))
            Code(reason.fingerprint)
            Detail(stringResource(R.string.new_key_help))
            Choices(R.string.trust, leave) { session.trustHostKey() }
        }
        is EndReason.HostKeyChanged -> {
            Title(stringResource(R.string.changed_key_title, name))
            Body(stringResource(R.string.changed_key_text))
            Code(reason.fingerprint)
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                TextButton({ session.trustHostKey() }) {
                    Text(stringResource(R.string.trust_new), color = MaterialTheme.colorScheme.error)
                }
                Button(leave) { Text(stringResource(R.string.cancel)) }
            }
        }
        is EndReason.LoginRefused -> {
            Title(stringResource(R.string.sign_in_title, name))
            if (reason.passwordAllowed) {
                SignIn(session, leave)
            } else {
                Body(stringResource(R.string.key_only))
                Code(publicKey())
                again()
            }
        }
        EndReason.ServerMissing -> {
            Title(stringResource(R.string.missing_title, name))
            Body(stringResource(R.string.missing_text))
            again()
        }
        EndReason.ExtraScreenUnsupported -> {
            Title(stringResource(R.string.no_extra_title, name))
            Body(stringResource(R.string.no_extra_text))
            back()
        }
        EndReason.EndedByHost -> {
            Title(stringResource(R.string.ended_by_host))
            again()
        }
        is EndReason.Unreachable -> {
            Title(stringResource(R.string.unreachable_title, name))
            Body(stringResource(R.string.unreachable_text))
            Detail(reason.message)
            again()
        }
        is EndReason.Incompatible -> {
            Title(stringResource(R.string.incompatible))
            Detail(reason.message)
            back()
        }
        is EndReason.Failed -> {
            Title(stringResource(R.string.failed))
            Detail(reason.message)
            again()
        }
        EndReason.Closed -> {
            Title(stringResource(R.string.closed))
            again()
        }
    }
}

@Composable
private fun SignIn(session: Session, leave: () -> Unit) {
    var password by remember { mutableStateOf("") }
    Body(stringResource(R.string.password_text))
    OutlinedTextField(
        password,
        { password = it },
        Modifier.fillMaxWidth(),
        label = { Text(stringResource(R.string.password)) },
        singleLine = true,
        visualTransformation = PasswordVisualTransformation(),
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
    )
    Choices(R.string.sign_in, leave) { if (password.isNotEmpty()) session.connect(password) }
}

@Composable
private fun Title(text: String) =
    Text(text, style = MaterialTheme.typography.titleLarge, textAlign = TextAlign.Center)

@Composable
private fun Body(text: String) = Text(text, textAlign = TextAlign.Center)

@Composable
private fun Detail(text: String) = Text(
    text,
    style = MaterialTheme.typography.bodySmall,
    color = MaterialTheme.colorScheme.onSurfaceVariant,
    textAlign = TextAlign.Center,
)

@Composable
private fun Code(text: String) = SelectionContainer {
    Text(text, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
}

@Composable
private fun Choices(go: Int, leave: () -> Unit, action: () -> Unit) {
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        FilledTonalButton(leave) { Text(stringResource(R.string.cancel)) }
        Button(action) { Text(stringResource(go)) }
    }
}
