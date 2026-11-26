using System;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using HarmonyLib;

/// Observe the screens the game actually opens. Never change their state or
/// start a guest-side read. Both monitors may open the same screen together.
public static class AirmaiCardPrompt {
    const string Root = @"C:\AirmaiMobile\";
    static readonly List<object> cardScreens = new List<object>(2);
    static FieldInfo screenType;
    static object confirmEntry;
    static MethodInfo unitCount, dbAlive, operationInstance;
    static FieldInfo readerAlive;
    static int opening;
    static long ticket;
    static bool enabled;

    public static void Install() {
        if (!File.Exists(Root + "AirmaiMobileReader.dll")) return;
        try {
            Type manager = AccessTools.TypeByName("Monitor.Entry.Parts.ScreenManager");
            Type screens = AccessTools.TypeByName("Monitor.Entry.Parts.ScreenType");
            Type process = AccessTools.TypeByName("Process.EntryProcess");
            if (manager == null || screens == null || process == null) return;
            screenType = AccessTools.Field(manager, "_currentScreenType");
            var open = AccessTools.Method(manager, "OpenScreen", new[] { screens, typeof(object[]) });
            var close = AccessTools.Method(manager, "CloseScreen", new[] { typeof(bool) });
            var release = AccessTools.Method(process, "OnRelease", Type.EmptyTypes);
            if (screenType == null || screenType.FieldType != screens || open == null || close == null || release == null) return;
            confirmEntry = Enum.Parse(screens, "ConfirmEntry");
            var harmony = new HarmonyLib.Harmony("com.airmai.mobile.cardprompt");
            harmony.Patch(open, prefix: Hook("BeforeOpen"), finalizer: Hook("FinishOpen"));
            harmony.Patch(close, postfix: Hook("AfterClose"));
            harmony.Patch(release, postfix: Hook("AfterRelease"));
            File.WriteAllText(Root + "card-prompt-ready", "screen");
            enabled = true;
        } catch (Exception error) { Log(error); }
    }

    static HarmonyMethod Hook(string name) { return new HarmonyMethod(typeof(AirmaiCardPrompt).GetMethod(name)); }
    static void Log(Exception error) {
        try { File.AppendAllText(Root + "input.log", "Card page: " + error.GetType().Name + "\r\n"); }
        catch (Exception) { }
    }

    public static void BeforeOpen() { ++opening; }

    // OpenScreen calls CloseScreen(true) internally. Read the actual screen
    // after the whole transition, so a refresh cannot trigger a second sheet.
    public static Exception FinishOpen(object __instance, Exception __exception) {
        --opening;
        if (__exception == null) Observe(__instance);
        return __exception;
    }

    public static void AfterClose(object __instance, bool __0) {
        if (opening == 0 && __0) Observe(__instance);
    }

    static void Observe(object manager) {
        if (!enabled) return;
        try {
            bool wasVisible = cardScreens.Count != 0;
            if (Equals(screenType.GetValue(manager), confirmEntry)) {
                if (!cardScreens.Contains(manager)) cardScreens.Add(manager);
            } else cardScreens.Remove(manager);
            bool visible = cardScreens.Count != 0;
            if (visible == wasVisible) return;
            Publish(visible ? ++ticket : 0);
            if (visible) RecordReaderState();
        } catch (Exception error) { Log(error); }
    }

    public static void AfterRelease() {
        if (cardScreens.Count == 0) return;
        cardScreens.Clear();
        Publish(0);
    }

    static void Publish(long value) {
        try { File.WriteAllText(Root + "card-page", value.ToString(System.Globalization.CultureInfo.InvariantCulture)); }
        catch (Exception error) { Log(error); }
    }

    static void RecordReaderState() {
        // No card identifiers, credentials, or network addresses are logged.
        try {
            if (unitCount == null) {
                Type aime = AccessTools.TypeByName("AMDaemon.Aime");
                Type operations = AccessTools.TypeByName("Manager.OperationManager");
                Type singleton = AccessTools.TypeByName("MAI2.Util.Singleton`1").MakeGenericType(operations);
                unitCount = AccessTools.PropertyGetter(aime, "UnitCount");
                dbAlive = AccessTools.PropertyGetter(aime, "IsDBAlive");
                operationInstance = AccessTools.PropertyGetter(singleton, "Instance");
                readerAlive = AccessTools.Field(operations, "IsAliveAimeReader");
            }
            string state = String.Format("units={0};db={1};reader={2}",
                unitCount.Invoke(null, null), dbAlive.Invoke(null, null),
                readerAlive.GetValue(operationInstance.Invoke(null, null)));
            File.WriteAllText(Root + "card-guest-state", state);
        } catch (Exception error) { Log(error); }
    }
}
