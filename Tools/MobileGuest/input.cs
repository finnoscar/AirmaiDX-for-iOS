using System;
using System.IO;
using System.Reflection;
using System.Threading;
using System.Net;
using MelonLoader;
using HarmonyLib;

[assembly: MelonInfo(typeof(AirmaiMobileInput), "AirmaiDX Mobile Input", "1.0.0", "AirmaiDX")]

public sealed class AirmaiMobileInput : MelonMod {
    const string Root = @"C:\AirmaiMobile\";
    const int Bits = 42;
    static readonly int[] map = new int[34];
    const int CabinetBits = 35;
    static readonly byte[] packet = new byte[72 + CabinetBits], edges = new byte[Bits], cabinetEdges = new byte[CabinetBits];
    static FieldInfo playerField;
    static FieldInfo selectField;
    static Delegate button, aux;
    static long guestTouch, guestButtons;
    static bool initialized, baseline, auxReady;
    static bool failed;
    static byte generation;
    static DateTime nextRegistration;
    const BindingFlags Members = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;

    public override void OnInitializeMelon() {
        AirmaiQRCamera.Install();
        AirmaiCardPrompt.Install();
        if (!File.Exists(Root + "touch")) return;
        AirmaiInputContext.Install();
        try {
            Type panel = AccessTools.TypeByName("MouseTouchPanel");
            Type area = AccessTools.TypeByName("Manager.InputManager+TouchPanelArea");
            playerField = panel.GetField("PlayerID", Members);
            int i = 0;
            foreach (string ring in new[] { "A", "B", "C", "D", "E" }) {
                for (int j = 1; j <= (ring == "C" ? 2 : 8); ++j) {
                    int index = Convert.ToInt32(Enum.Parse(area, ring + j));
                    if (index < 0 || index >= 64 || Array.IndexOf(map, index, 0, i) >= 0)
                        throw new InvalidDataException();
                    map[i++] = index;
                }
            }
            new HarmonyLib.Harmony("com.airmai.mobile.touch").Patch(panel.GetProperty("GetPushFlag", Members).GetGetMethod(true),
                postfix: new HarmonyMethod(typeof(AirmaiMobileInput).GetMethod("AfterDummyTouch")));
            initialized = true;
            File.WriteAllText(Root + "touch-ready", "touch");
        } catch (Exception e) { Log("Touch adapter unavailable: " + e.GetType().Name); }
    }

    static void Log(string text) {
        try { File.AppendAllText(Root + "input.log", text + Environment.NewLine); } catch (IOException) {}
    }

    public static void AfterDummyTouch(object __instance, ref ulong __result) {
        if (!initialized) return;
        try { if (Convert.ToInt32(playerField.GetValue(__instance)) == 0) __result |= (ulong)Interlocked.Read(ref guestTouch); }
        catch (Exception e) { initialized = false; Log("Touch adapter stopped: " + e.GetType().Name); }
    }

    public static bool ReadButton(int player, int oneBasedButton) {
        return player == 0 && oneBasedButton >= 1 && oneBasedButton <= 8 &&
               (Interlocked.Read(ref guestButtons) & (1L << (oneBasedButton - 1))) != 0;
    }

    public static T ReadAux<T>() {
        if ((Interlocked.Read(ref guestButtons) & 0x100) == 0) return default(T);
        object value = Activator.CreateInstance(typeof(T));
        selectField.SetValue(value, true);
        return (T)value;
    }

    public override void OnUpdate() {
        AirmaiUpdateTiming.Sample();
        AirmaiNetworkStatus.Sample();
        AirmaiInputContext.Publish();
        AirmaiMobileLED.Sample();
        AirmaiVirtualCoin.Poll();
        if (!initialized) return;
        if (!failed && (!auxReady || button == null) && DateTime.UtcNow >= nextRegistration) {
            nextRegistration = DateTime.UtcNow.AddSeconds(1);
            RegisterButtons();
        }
        ulong wire;
        ulong semantic = Sample(out wire);
        for (int i = 0; i < 34; ++i) {
            int logical = i <= 16 ? i : i - 1;
            if ((semantic & (1UL << logical)) != 0) wire |= 1UL << map[i];
        }
        Interlocked.Exchange(ref guestTouch, unchecked((long)wire));
        Interlocked.Exchange(ref guestButtons, (long)(semantic >> 33) & 0x1ff);
    }

    public override void OnApplicationQuit() { AirmaiMobileLED.Stop(); }

    static ulong Sample(out ulong physical) {
        physical = 0;
        try {
            int length;
            using (var file = new FileStream(Root + "touch", FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
                long size = file.Length;
                if (size != packet.Length && size != 64) return 0;
                length = (int)size;
                if (file.Read(packet, 0, length) != length) return 0;
            }
            long now = (DateTime.UtcNow.Ticks - 621355968000000000L) / 10000;
            long age = now - BitConverter.ToInt64(packet, 4);
            if (BitConverter.ToUInt32(packet, 0) != 0x31544d41 || age < -30 || age > 400) return 0;
            ulong result = BitConverter.ToUInt64(packet, 12) & ((1UL << Bits) - 1);
            byte epoch = packet[20];
            for (int i = 0; i < Bits; ++i) {
                byte current = packet[21 + i];
                if (baseline && epoch == generation && current != edges[i]) result |= 1UL << i;
                edges[i] = current;
            }
            if (length == packet.Length) {
                // Hardware already uses the raw bit order expected by the Mac
                // TouchStatusProvider. Keep C1 and C2 as distinct electrodes.
                physical = BitConverter.ToUInt64(packet, 64) & ((1UL << CabinetBits) - 1);
                for (int i = 0; i < CabinetBits; ++i) {
                    byte current = packet[72 + i];
                    if (baseline && epoch == generation && current != cabinetEdges[i]) physical |= 1UL << i;
                    cabinetEdges[i] = current;
                }
            }
            baseline = true; generation = epoch;
            return result;
        } catch (IOException) { return 0; }
    }

    static void RegisterButtons() {
        try {
            Type type = AccessTools.TypeByName("AquaMai.Core.Helpers.JvsSwitchHook");
            if (type == null) return;
            if (button == null) {
                MethodInfo method = type.GetMethod("RegisterButtonChecker", BindingFlags.Public | BindingFlags.Static);
                var callback = Delegate.CreateDelegate(method.GetParameters()[0].ParameterType, typeof(AirmaiMobileInput).GetMethod("ReadButton"));
                method.Invoke(null, new object[] { callback });
                button = callback;
                File.WriteAllText(Root + "buttons-ready", "buttons");
            }
            if (aux == null) {
                MethodInfo method = type.GetMethod("RegisterAuxiliaryStateProvider", BindingFlags.Public | BindingFlags.Static);
                if (method == null) { auxReady = true; return; }
                Type callbackType = method.GetParameters()[0].ParameterType;
                Type value = callbackType.GetMethod("Invoke").ReturnType;
                selectField = value.GetField("select1P");
                if (selectField == null || selectField.FieldType != typeof(bool)) { auxReady = true; return; }
                var callback = Delegate.CreateDelegate(callbackType, typeof(AirmaiMobileInput).GetMethod("ReadAux").MakeGenericMethod(value));
                method.Invoke(null, new object[] { callback });
                aux = callback;
                auxReady = true;
                File.WriteAllText(Root + "select-ready", "select");
            }
        } catch (Exception e) { failed = true; Log("Button provider unavailable: " + e.GetType().Name); }
    }
}

// AquaMai owns the credit buffer. Use its local authenticated endpoint instead
// of guessing at game internals or injecting a synthetic JVS coin pulse.
public static class AirmaiVirtualCoin {
    const string Root = @"C:\AirmaiMobile\";
    static DateTime seen;
    static DateTime nextRetry;
    static bool busy;
    public static void Poll() {
        if (busy) return;
        try {
            DateTime stamp = File.GetLastWriteTimeUtc(Root + "coin-request");
            if (stamp <= seen || stamp < DateTime.UtcNow.AddSeconds(-2) || DateTime.UtcNow < nextRetry) return;
            busy = true;
            string password = File.ReadAllText(Root + "coin-password").Trim();
            var request = (HttpWebRequest)WebRequest.Create(
                "http://127.0.0.1:7654/add?password=" + Uri.EscapeDataString(password));
            request.Timeout = 1000;
            request.ReadWriteTimeout = 1000;
            using (var response = (HttpWebResponse)request.GetResponse()) {
                if ((int)response.StatusCode >= 200 && (int)response.StatusCode < 300) {
                    seen = stamp;
                    File.WriteAllText(Root + "coin-ready", DateTime.UtcNow.Ticks.ToString());
                }
            }
        } catch (WebException error) {
            nextRetry = DateTime.UtcNow.AddMilliseconds(500);
            try { File.AppendAllText(Root + "input.log", "Coin bridge: " + error.Status + Environment.NewLine); } catch (IOException) { }
        } catch (Exception error) {
            nextRetry = DateTime.UtcNow.AddMilliseconds(500);
            try { File.AppendAllText(Root + "input.log", "Coin bridge unavailable: " + error.GetType().Name + Environment.NewLine); } catch (IOException) { }
        } finally { busy = false; }
    }
}

// Observe real process transitions, rather than guessing from elapsed time or
// screen coordinates. Only music selection uses single-target menu input.
public static class AirmaiInputContext {
    static readonly DiagnosticFile output = new DiagnosticFile(@"C:\AirmaiMobile\input-context");
    static object selection;
    static bool installed;
    public static void Install() {
        try {
            Type menu = AccessTools.TypeByName("Process.MusicSelectProcess");
            Type play = AccessTools.TypeByName("Process.GameProcess");
            if (menu == null || play == null) return;
            MethodInfo start = AccessTools.DeclaredMethod(menu, "OnStart", Type.EmptyTypes);
            MethodInfo release = AccessTools.DeclaredMethod(menu, "OnRelease", Type.EmptyTypes);
            MethodInfo gameStart = AccessTools.DeclaredMethod(play, "OnStart", Type.EmptyTypes);
            if (start == null || release == null || gameStart == null) return;
            var harmony = new HarmonyLib.Harmony("com.airmai.mobile.inputcontext");
            harmony.Patch(start, postfix: Hook("MenuStarted"));
            harmony.Patch(release, prefix: Hook("MenuReleased"));
            harmony.Patch(gameStart, prefix: Hook("GameStarted"));
            installed = true;
        } catch (Exception error) {
            try { File.AppendAllText(@"C:\AirmaiMobile\input.log", "Input context unavailable: " + error.GetType().Name + "\r\n"); }
            catch (IOException) { }
        }
    }
    static HarmonyMethod Hook(string name) { return new HarmonyMethod(typeof(AirmaiInputContext).GetMethod(name)); }
    public static void MenuStarted(object __instance) { selection = __instance; }
    public static void MenuReleased(object __instance) { if (ReferenceEquals(selection, __instance)) selection = null; }
    public static void GameStarted() { selection = null; }
    public static void Publish() {
        if (!installed) return;
        string context = selection != null ? "navigation" : "gameplay";
        if (!output.HasWritten(context)) output.TryWrite(context);
    }
}
