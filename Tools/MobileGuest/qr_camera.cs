using System;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Threading;
using HarmonyLib;

// Substitute a QR camera on supported Chime builds. The game continues to
// parse the scanned string and authenticate it through its original service.
public static class AirmaiQRCamera {
    const string Root = @"C:\AirmaiMobile\";
    const int MaxBytes = 4096;
    static readonly object Gate = new object();
    static long sequence, active, resultTicket, nextRead;
    static bool reading, enabled;
    static int port;
    static string nonce, result;

    public static void Install() {
        try {
            if (!File.Exists(Root + "qr-bridge")) return;
            string[] config = File.ReadAllLines(Root + "qr-bridge");
            if (config.Length != 2 || !Int32.TryParse(config[0], out port) || port <= 0 || port > 65535 || config[1].Length != 32) return;
            nonce = config[1];
            Type cam = AccessTools.TypeByName("Manager.ChimeDevice");
            if (cam == null || !Array.Exists(cam.GetInterfaces(), type =>
                type.FullName == "ChimeLib.NET.UsbCameraDevice" && type.Assembly.GetName().Name == "ChimeLib.NET")) return;
            var names = new[] { "HasError", "IsReady", "BeginScan", "EndScan", "CancelScan", "GetDecodeStrings" };
            var types = new[] { typeof(bool), typeof(bool), typeof(void), typeof(void), typeof(void), typeof(string[]) };
            var hooks = new[] { "HasError", "IsReady", "Begin", "End", "End", "Decode" };
            var methods = new MethodInfo[names.Length];
            for (int i = 0; i < names.Length; ++i) {
                methods[i] = AccessTools.DeclaredMethod(cam, names[i], Type.EmptyTypes);
                if (methods[i] == null || methods[i].IsStatic || methods[i].ReturnType != types[i]) return;
            }
            var harmony = new HarmonyLib.Harmony("com.airmai.mobile.qrcamera");
            for (int i = 0; i < names.Length; ++i) {
                var hook = new HarmonyMethod(typeof(AirmaiQRCamera).GetMethod(hooks[i]));
                if (i < 2 || i == 5) harmony.Patch(methods[i], prefix: hook);
                else harmony.Patch(methods[i], postfix: hook);
            }
            File.WriteAllText(Root + "qr-ready", "camera");
            enabled = true;
        } catch (Exception) { /* Keep the original camera behavior if the adapter could not bind. */ }
    }

    public static bool HasError(ref bool __result) { if (!enabled) return true; __result = false; return false; }
    public static bool IsReady(ref bool __result) { if (!enabled) return true; __result = true; return false; }

    public static void Begin() {
        if (!enabled) return;
        lock (Gate) {
            if (active != 0) return;
            active = ++sequence;
            result = null;
            Publish(active);
        }
    }

    public static void End() {
        if (!enabled) return;
        lock (Gate) {
            if (active == 0) return;
            active = 0;
            result = null;
            Publish(0);
        }
    }

    static void Publish(long ticket) {
        try { File.WriteAllText(Root + "qr-page", ticket.ToString(CultureInfo.InvariantCulture)); }
        catch (IOException) { }
        catch (UnauthorizedAccessException) { }
    }

    public static bool Decode(ref string[] __result) {
        if (!enabled) return true;
        lock (Gate) {
            if (active == 0) return true;
            if (result != null && resultTicket == active) {
                __result = new[] { result };
                result = null;
                // Record delivery without storing the code or the login result.
                try { File.WriteAllText(Root + "qr-consumed", active.ToString(CultureInfo.InvariantCulture)); }
                catch (IOException) {}
                return false;
            }
            long now = Environment.TickCount & Int32.MaxValue;
            if (!reading && (now >= nextRead || nextRead - now > 1000)) {
                nextRead = now + 200;
                if (File.Exists(Root + "qr-available")) {
                    reading = true;
                    long ticket = active;
                    if (!ThreadPool.QueueUserWorkItem(_ => Poll(ticket))) reading = false;
                }
            }
        }
        return true;
    }

    static void Poll(long ticket) {
        string decoded = null;
        try {
            using (var client = new TcpClient(AddressFamily.InterNetwork)) {
                var connect = client.BeginConnect(IPAddress.Loopback, port, null, null);
                using (var wait = connect.AsyncWaitHandle) if (!wait.WaitOne(500, false)) return;
                client.EndConnect(connect);
                client.ReceiveTimeout = 450;
                client.SendTimeout = 450;
                using (var stream = client.GetStream()) {
                    byte[] request = Encoding.ASCII.GetBytes(nonce + ticket.ToString("D20", CultureInfo.InvariantCulture));
                    stream.Write(request, 0, request.Length);
                    byte[] header = ReadExactly(stream, 2);
                    int length = header[0] | (header[1] << 8);
                    if (length > 0 && length <= MaxBytes) decoded = new UTF8Encoding(false, true).GetString(ReadExactly(stream, length));
                }
            }
        } catch (Exception) { /* No login code, transport details, or identifiers in logs. */ }
        finally {
            lock (Gate) {
                if (active == ticket && decoded != null) { result = decoded; resultTicket = ticket; }
                reading = false;
            }
        }
    }

    static byte[] ReadExactly(Stream stream, int size) {
        byte[] data = new byte[size];
        int offset = 0;
        while (offset < size) {
            int count = stream.Read(data, offset, size - offset);
            if (count <= 0) throw new EndOfStreamException();
            offset += count;
        }
        return data;
    }
}
