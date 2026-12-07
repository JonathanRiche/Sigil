package dev.omarchy.gliff

import org.json.JSONObject

data class RemoteApp(val address: String,val app: String,val title: String,val workspace: Int,val monitor: Int)
data class RemoteOutput(val name: String,val width: Int,val height: Int,val focused: Boolean)
/** Colours of the desktop's active theme, as opaque ARGB values keyed by Omarchy's colour names. */
data class RemoteTheme(val name: String,val dark: Boolean,val colors: Map<String,Int>)
/** [monitor] is the output name the host reports for the workspace, empty when absent. */
data class RemoteWorkspace(val id: Int,val name: String,val monitor: String = "")
data class RemoteDesktopState(
    val apps: List<RemoteApp>, val outputs: List<RemoteOutput>, val workspaces: List<RemoteWorkspace>,
    val battery: String?, val capabilities: Set<String>, val theme: RemoteTheme? = null
) {
    companion object {
        fun parse(text: String): RemoteDesktopState {
            require(text.toByteArray(Charsets.UTF_8).size <= 65536)
            val root = JSONObject(text)
            fun clean(s: String) = s.filterNot { it.isISOControl() }.take(256)
            val clients = root.optJSONArray("clients")
            val apps = (0 until minOf(clients?.length() ?: 0,128)).mapNotNull { i ->
                val c = clients!!.optJSONObject(i) ?: return@mapNotNull null
                val address = c.optString("address")
                if (!address.matches(Regex("0x[0-9a-fA-F]{1,16}"))) return@mapNotNull null
                val workspace = c.opt("workspace")
                val id = if (workspace is JSONObject) workspace.optInt("id") else c.optInt("workspace")
                RemoteApp(address,clean(c.optString("class")),clean(c.optString("title")),id,c.optInt("monitor"))
            }
            val monitors = root.optJSONArray("outputs")
            val outputs = (0 until minOf(monitors?.length() ?: 0,32)).mapNotNull { i ->
                val o = monitors!!.optJSONObject(i) ?: return@mapNotNull null
                val name = o.optString("name")
                if (!name.matches(Regex("[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}"))) return@mapNotNull null
                RemoteOutput(name,o.optInt("width"),o.optInt("height"),o.optBoolean("focused"))
            }
            val spaces = root.optJSONArray("workspaces")
            val workspaces = (0 until minOf(spaces?.length() ?: 0,128)).mapNotNull { i ->
                val w = spaces!!.optJSONObject(i) ?: return@mapNotNull null
                val id = w.optInt("id"); val monitor = w.optString("monitor").takeIf { it.matches(Regex("[A-Za-z0-9][A-Za-z0-9_.:-]{0,127}")) }.orEmpty()
                if (id < 0) null else RemoteWorkspace(id,clean(w.optString("name")),monitor)
            }
            val b = root.optJSONObject("battery")
            val percent = b?.opt("percent") as? Number
            val battery = percent?.toInt()?.takeIf { it in 0..100 }?.let { "$it%" }
            val caps = root.optJSONObject("capabilities")
            val capabilities = listOf("overview","launcher","volume","brightness","media","text").filter { caps?.optBoolean(it,false) == true }.toSet()
            val themed = root.optJSONObject("theme")?.let { entry ->
                val listed = entry.optJSONObject("colors") ?: return@let null
                val colors = HashMap<String,Int>()
                var mode: String? = null
                for (key in listed.keys()) {
                    if (colors.size >= 64 || !key.matches(Regex("[a-z_]{1,32}"))) continue
                    val value = listed.optString(key)
                    if (key == "mode") mode = value
                    else if (value.matches(Regex("#[0-9A-Fa-f]{6}"))) colors[key] = (0xff000000 or value.substring(1).toLong(16)).toInt()
                }
                val background = colors["background"] ?: return@let null
                if (colors["foreground"] == null) return@let null
                val luminance = (android.graphics.Color.red(background)*299+android.graphics.Color.green(background)*587+android.graphics.Color.blue(background)*114)/1000
                RemoteTheme(clean(entry.optString("name")).take(64),if (mode == "dark") true else if (mode == "light") false else luminance < 128,colors)
            }
            return RemoteDesktopState(apps,outputs,workspaces,battery,capabilities,themed)
        }
    }
}
