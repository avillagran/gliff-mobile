package cl.villagranquiroz.mgliff

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext

class MainActivity : ComponentActivity() {
    private val store by lazy { MachineStore(getSharedPreferences("machines", Context.MODE_PRIVATE)) }
    private val key by lazy { DeviceKey(getSharedPreferences("key", Context.MODE_PRIVATE)) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val clipboard = getSystemService(ClipboardManager::class.java)
        setContent {
            var session by remember { mutableStateOf<Session?>(null) }
            Theme {
                val current = session
                if (current == null) {
                    MachineList(store) { machine, use ->
                        session = Session(machine, use, store, key) { text ->
                            clipboard.setPrimaryClip(ClipData.newPlainText("mGliff", text))
                        }
                    }
                } else {
                    val leave = {
                        current.disconnect()
                        session = null
                    }
                    BackHandler(onBack = leave)
                    SessionScreen(
                        current,
                        publicKey = { key.load().publicKey },
                        copied = { clipboard.primaryClip?.getItemAt(0)?.coerceToText(this)?.toString() },
                        leave = leave,
                    )
                }
            }
        }
    }
}

@Composable
private fun Theme(content: @Composable () -> Unit) {
    val dark = isSystemInDarkTheme()
    val context = LocalContext.current
    val colors = when {
        android.os.Build.VERSION.SDK_INT >= 31 ->
            if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)
        dark -> darkColorScheme(primary = Color(0xFF8AB4FF))
        else -> lightColorScheme(primary = Color(0xFF2F5FE8))
    }
    MaterialTheme(colors, content = content)
}
