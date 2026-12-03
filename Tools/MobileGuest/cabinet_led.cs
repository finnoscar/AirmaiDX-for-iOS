using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Threading;
using HarmonyLib;

// Mirrors the same player-1 RGB calls as macOS Native/AirmaiHdxNativeLed.cs.
// The mobile host forwards only approved light commands to the USB accessory.
static class AirmaiMobileLED {
    const string Marker = @"C:\AirmaiMobile\cabinet-led";
    static readonly object Gate = new object();
    static readonly List<byte> Pending = new List<byte>(1024);
    static DateTime nextCheck;
    static bool tried;
    static volatile bool stopped;
    static int inFlight;
    static UdpClient client;
    static string configuration;
    static readonly BindingFlags Members = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;

    public static void Sample() {
        if (stopped) return;
        if (!tried && DateTime.UtcNow >= nextCheck) {
            nextCheck = DateTime.UtcNow.AddSeconds(1);
            if (File.Exists(Marker)) {
                tried = true;
                try { Install(); } catch (Exception) { /* Other HDD versions can lack this LED API. */ }
            }
        }
        if (!tried || Interlocked.CompareExchange(ref inFlight, 1, 0) != 0) return;
        byte[] bytes;
        lock (Gate) {
            if (Pending.Count == 0) { Interlocked.Exchange(ref inFlight, 0); return; }
            bytes = Pending.ToArray();
            Pending.Clear();
        }
        try {
            if (ThreadPool.QueueUserWorkItem(Send, bytes)) return;
        } catch (Exception) { /* Lights must not block game startup. */ }
        Interlocked.Exchange(ref inFlight, 0);
    }

    static void Install() {
        Type type = AccessTools.TypeByName("Mecha.Bd15070_4Control");
        if (type == null || type.GetField("_bdID", Members) == null) return;
        var harmony = new HarmonyLib.Harmony("airmai.mobile.hdx.lights");
        var prefix = new HarmonyMethod(typeof(AirmaiMobileLED).GetMethod("Forward"));
        foreach (MethodInfo method in type.GetMethods(Members)) {
            int count = method.GetParameters().Length;
            if ((count == 2 && (method.Name == "SetColor" || method.Name == "SetColorMulti" || method.Name == "SetColorMultiFade"))
                || (count == 0 && (method.Name == "SetLedAllOff" || method.Name == "SetColorUpdate"))) {
                try { harmony.Patch(method, prefix); } catch (Exception) { /* Ignore incompatible overloads. */ }
            }
        }
    }

    public static void Forward(object __instance, MethodBase __originalMethod, object[] __args) {
        try {
            if (stopped || Convert.ToInt32(__instance.GetType().GetField("_bdID", Members).GetValue(__instance)) != 0) return;
            switch (__originalMethod.Name) {
                case "SetColor":
                    int button = Convert.ToInt32(__args[0]);
                    if (button >= 0 && button < 8) {
                        object color = __args[1];
                        Enqueue(new byte[] { 0x31, (byte)button, Component(color, "r"), Component(color, "g"), Component(color, "b") });
                    }
                    break;
                case "SetColorMulti":
                case "SetColorMultiFade":
                    object group = __args[0];
                    byte command = __originalMethod.Name == "SetColorMulti" ? (byte)0x32 : (byte)0x33;
                    Enqueue(new byte[] { command, 0, 8, 0, Component(group, "r"), Component(group, "g"),
                        Component(group, "b"), Convert.ToByte(__args[1]) });
                    break;
                case "SetLedAllOff":
                    Enqueue(new byte[] { 0x32, 0, 8, 0, 0, 0, 0, 0 });
                    Enqueue(new byte[] { 0x3c });
                    break;
                case "SetColorUpdate":
                    Enqueue(new byte[] { 0x3c });
                    break;
            }
        } catch (Exception) { /* Preserve the original game method on unknown signatures. */ }
    }

    static byte Component(object color, string name) {
        return Convert.ToByte(color.GetType().GetField(name).GetValue(color));
    }

    static void Enqueue(byte[] bytes) {
        lock (Gate) {
            if (Pending.Count + bytes.Length + 1 > 992) return;
            Pending.Add((byte)bytes.Length);
            Pending.AddRange(bytes);
        }
    }

    static void Send(object state) {
        try {
            if (stopped) return;
            string[] lines = File.ReadAllLines(Marker);
            int port;
            Guid ignored;
            if (lines.Length != 2 || !int.TryParse(lines[0], out port) || port < 1024 || port > 65535
                || !Guid.TryParseExact(lines[1], "N", out ignored)) return;
            string next = string.Join(":", lines);
            if (configuration != next || client == null) {
                if (client != null) client.Close();
                client = new UdpClient(AddressFamily.InterNetwork);
                client.Connect(IPAddress.Loopback, port);
                configuration = next;
            }
            byte[] payload = (byte[])state;
            var packet = new byte[32 + payload.Length];
            Encoding.ASCII.GetBytes(lines[1], 0, 32, packet, 0);
            Buffer.BlockCopy(payload, 0, packet, 32, payload.Length);
            client.Send(packet, packet.Length);
        } catch (Exception) {
            if (client != null) client.Close();
            client = null;
        } finally {
            if (stopped && client != null) { client.Close(); client = null; }
            Interlocked.Exchange(ref inFlight, 0);
        }
    }

    public static void Stop() {
        stopped = true;
        if (Interlocked.CompareExchange(ref inFlight, 1, 0) == 0 && client != null) {
            client.Close();
            client = null;
        }
    }
}
