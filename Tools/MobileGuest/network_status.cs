using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Threading;
using HarmonyLib;

// AMDaemon getters stay on Unity's update thread. Only immutable diagnostic
// text crosses to the worker, and failed writes can be retried on the next poll.
public static class AirmaiNetworkStatus {
    static readonly Stopwatch clock = Stopwatch.StartNew();
    static readonly string[] items = { "IpAddress", "Gateway", "LanDns", "Hops", "LineType", "AllnetAuth", "Aime" };
    static readonly DiagnosticFile output = new DiagnosticFile(@"C:\AirmaiMobile\network-state");
    static readonly DiagnosticFile daemonOutput = new DiagnosticFile(@"C:\AirmaiMobile\daemon-state");
    static MethodInfo errorInfo;
    static Type errorInfoType;
    static PropertyInfo errorOccurred, errorNumber, errorSubNumber;
    static long next;
    static string previous;
    static MethodInfo coreReady, lan, wan, authGood, aimeAlive, powerOnInfo, getState, getResult;
    static Type testItem, infoType;
    static KeyValuePair<string, object[]>[] tests;
    static bool resolved;

    static bool Resolve() {
        Type core = AccessTools.TypeByName("AMDaemon.Core");
        Type network = AccessTools.TypeByName("AMDaemon.Network");
        Type auth = AccessTools.TypeByName("AMDaemon.Allnet.Auth");
        Type aime = AccessTools.TypeByName("AMDaemon.Aime");
        testItem = AccessTools.TypeByName("AMDaemon.NetworkTestItem");
        if (core == null || network == null || auth == null || aime == null || testItem == null || !testItem.IsEnum) return false;
        coreReady = AccessTools.PropertyGetter(core, "IsReady");
        Type error = AccessTools.TypeByName("AMDaemon.Error");
        if (error != null) errorInfo = AccessTools.PropertyGetter(error, "Info");
        lan = AccessTools.PropertyGetter(network, "IsLanAvailable");
        wan = AccessTools.PropertyGetter(network, "IsWanAvailable");
        authGood = AccessTools.PropertyGetter(auth, "IsGood");
        aimeAlive = AccessTools.PropertyGetter(aime, "IsDBAlive");
        powerOnInfo = AccessTools.PropertyGetter(network, "PowerOnTestInfo");
        if (coreReady == null) return false;
        var known = new List<KeyValuePair<string, object[]>>(items.Length);
        foreach (string name in items) {
            if (Enum.IsDefined(testItem, name)) {
                known.Add(new KeyValuePair<string, object[]>(name, new[] {Enum.Parse(testItem, name)}));
            }
        }
        tests = known.ToArray();
        return true;
    }

    public static void Sample() {
        long now = clock.ElapsedMilliseconds;
        if (now < next) return;
        next = now + 3000;
        try {
            if (!resolved) resolved = Resolve();
            if (!resolved) return;
            bool ready = Equals(coreReady.Invoke(null, null), true);
            // Error.Info can report an API/daemon mismatch before Core is ready.
            // Export only flags and numeric codes, never messages or card data.
            string daemonState = "ready=" + ready;
            try {
                object error = errorInfo?.Invoke(null, null);
                if (error != null) {
                    Type type = error.GetType();
                    if (errorInfoType != type) {
                        errorOccurred = type.GetProperty("IsOccurred");
                        errorNumber = type.GetProperty("Number");
                        errorSubNumber = type.GetProperty("SubNumber");
                        errorInfoType = type;
                    }
                    if (errorOccurred != null) daemonState += ";occurred=" + Equals(errorOccurred.GetValue(error, null), true);
                    if (errorNumber != null) daemonState += ";number=" + Convert.ToUInt32(errorNumber.GetValue(error, null), CultureInfo.InvariantCulture);
                    if (errorSubNumber != null) daemonState += ";subNumber=" + Convert.ToUInt32(errorSubNumber.GetValue(error, null), CultureInfo.InvariantCulture);
                }
            } catch (Exception) { /* Not all versions expose error info yet. */ }
            if (!daemonOutput.HasWritten(daemonState)) daemonOutput.TryWrite(daemonState);
            if (!ready) return;
            string state = string.Format(CultureInfo.InvariantCulture, "lan={0};wan={1};auth={2};aime={3}",
                lan?.Invoke(null, null), wan?.Invoke(null, null), authGood?.Invoke(null, null), aimeAlive?.Invoke(null, null));
            object info = powerOnInfo?.Invoke(null, null);
            if (info != null) {
                Type type = info.GetType();
                if (infoType != type) {
                    getState = AccessTools.Method(type, "GetState", new[] {testItem});
                    getResult = AccessTools.Method(type, "GetResult", new[] {testItem});
                    infoType = type;
                }
                if (getState != null && getResult != null) {
                    foreach (var test in tests) {
                        state += ";" + test.Key + "=" + getState.Invoke(info, test.Value) + "/" + getResult.Invoke(info, test.Value);
                    }
                }
            }
            if (state == previous && output.HasWritten(state)) {
                next = now + 6000;
                return;
            }
            previous = state;
            output.TryWrite(state);
        } catch (Exception) { /* Observation must never interrupt gameplay. */ }
    }
}

// Optional measurements of Unity's update cadence, including long stalls that
// an average FPS would hide. The counters describe the latest ten-second window.
static class AirmaiUpdateTiming {
    static readonly DiagnosticFile output = new DiagnosticFile(@"C:\AirmaiMobile\frame-timing");
    static long last, next, max;
    static int samples, over50, over100, over1000;
    static int gc0, gc1, gc2;

    public static void Sample() {
        long now = Stopwatch.GetTimestamp();
        if (last == 0) {
            last = now; next = now + 10 * Stopwatch.Frequency;
            gc0 = GC.CollectionCount(0); gc1 = GC.CollectionCount(1); gc2 = GC.CollectionCount(2);
            return;
        }
        long gap = now - last;
        last = now;
        ++samples;
        if (gap > max) max = gap;
        if (gap > Stopwatch.Frequency / 20) ++over50;
        if (gap > Stopwatch.Frequency / 10) ++over100;
        if (gap > Stopwatch.Frequency) ++over1000;
        if (now < next) return;
        output.TryWrite(string.Format(CultureInfo.InvariantCulture, "samples={0};over50ms={1};over100ms={2};maxMs={3};over1000ms={4};gc0={5};gc1={6};gc2={7}",
            samples, over50, over100, max * 1000 / Stopwatch.Frequency, over1000,
            GC.CollectionCount(0) - gc0, GC.CollectionCount(1) - gc1, GC.CollectionCount(2) - gc2));
        gc0 = GC.CollectionCount(0); gc1 = GC.CollectionCount(1); gc2 = GC.CollectionCount(2);
        next = now + 10 * Stopwatch.Frequency;
        max = 0;
        samples = over50 = over100 = over1000 = 0;
    }
}

sealed class DiagnosticFile {
    readonly string path;
    int inFlight;
    volatile string lastWritten;

    public DiagnosticFile(string path) { this.path = path; }

    public bool HasWritten(string text) { return inFlight == 0 && lastWritten == text; }

    public void TryWrite(string text) {
        if (Interlocked.Exchange(ref inFlight, 1) != 0) return;
        try {
            if (ThreadPool.QueueUserWorkItem(Write, text)) return;
        } catch (Exception) { /* Diagnostics are best effort. */ }
        Interlocked.Exchange(ref inFlight, 0);
    }

    void Write(object data) {
        try {
            var text = (string)data;
            File.WriteAllText(path, text);
            lastWritten = text;
        } catch (Exception) { /* A later sample retries. */ }
        finally { Interlocked.Exchange(ref inFlight, 0); }
    }
}
