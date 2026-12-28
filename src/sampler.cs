// Timer-resolution sampler for CS2 load tests.
// Runs as its own process, sets NtSetTimerResolution requests and logs every Sleep(1) delta.
//
// Usage: sampler.exe <samplesCsv> <blocksCsv> "<spec>" <settleMs> <maxSeconds>
//   spec: semicolon-separated  units:durationMs  entries, repeated round-robin
//         e.g. "5115:8000;5105:8000;5080:8000"
// Samples CSV : block_id,wall_epoch_ms,slept_ms,delta_ms
// Blocks CSV  : block_id,cycle,spec_units,requested_ms,ntstatus,granted_units,actual_units,actual_ms,wall_start_epoch_ms,wall_end_epoch_ms,samples
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

static class Sampler
{
    [DllImport("ntdll.dll")]
    static extern int NtQueryTimerResolution(out uint minRes, out uint maxRes, out uint curRes);

    [DllImport("ntdll.dll")]
    static extern int NtSetTimerResolution(uint desired, [MarshalAs(UnmanagedType.U1)] bool set, out uint curRes);

    [DllImport("kernel32.dll")]
    static extern IntPtr GetCurrentProcess();

    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_POWER_THROTTLING_STATE { public uint Version; public uint ControlMask; public uint StateMask; }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetProcessInformation(IntPtr hProcess, int infoClass, ref PROCESS_POWER_THROTTLING_STATE info, uint size);

    static readonly CultureInfo Inv = CultureInfo.InvariantCulture;
    static long swStart;
    static double freq;
    static long epochStart;

    static long EpochNow() { return DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(); }

    static double WallMsFromTicks(long ticks)
    {
        return epochStart + (ticks - swStart) * 1000.0 / freq;
    }

    static int Main(string[] args)
    {
        if (args.Length < 5)
        {
            Console.Error.WriteLine("usage: sampler.exe samplesCsv blocksCsv \"spec\" settleMs maxSeconds [shuffleSeed]");
            return 2;
        }
        string samplesCsv = args[0];
        string blocksCsv = args[1];
        string spec = args[2];
        int settleMs = int.Parse(args[3], Inv);
        double maxSeconds = double.Parse(args[4], Inv);
        int shuffleSeed = args.Length > 5 ? int.Parse(args[5], Inv) : 0;

        // Try to opt out of EcoQoS "ignore timer resolution" behaviour (best effort).
        try
        {
            var st = new PROCESS_POWER_THROTTLING_STATE();
            st.Version = 1; // PROCESS_POWER_THROTTLING_CURRENT_VERSION
            st.ControlMask = 0x2; // PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION
            st.StateMask = 0;
            SetProcessInformation(GetCurrentProcess(), 4 /* ProcessPowerThrottling */, ref st, (uint)Marshal.SizeOf(typeof(PROCESS_POWER_THROTTLING_STATE)));
        }
        catch { }

        var entries = new List<uint[]>();
        foreach (var part in spec.Split(';'))
        {
            var p = part.Trim();
            if (p.Length == 0) continue;
            var kv = p.Split(':');
            entries.Add(new uint[] { uint.Parse(kv[0], Inv), uint.Parse(kv[1], Inv) });
        }
        if (entries.Count == 0) { Console.Error.WriteLine("empty spec"); return 3; }

        uint min0, max0, cur0;
        int hr0 = NtQueryTimerResolution(out min0, out max0, out cur0);
        Console.WriteLine(string.Format(Inv, "sampler start: entries={0} settleMs={1} maxSeconds={2} NtQuery hr=0x{3:X8} min={4} max={5} cur={6}",
            entries.Count, settleMs, maxSeconds, hr0, min0, max0, cur0));

        freq = Stopwatch.Frequency;
        swStart = Stopwatch.GetTimestamp();
        epochStart = EpochNow();

        var sw = new StreamWriter(samplesCsv, false);
        sw.WriteLine("block_id,wall_epoch_ms,slept_ms,delta_ms");
        var bw = new StreamWriter(blocksCsv, false);
        bw.WriteLine("block_id,cycle,spec_units,requested_ms,ntstatus,granted_units,granted_ms,actual_units,actual_ms,wall_start_epoch_ms,wall_end_epoch_ms,samples");

        // Optional per-cycle reshuffle so a value never keeps the same position
        // relative to the benchmark phases across cycles.
        var rng = new Random(shuffleSeed);
        Action shuffle = () =>
        {
            for (int i = entries.Count - 1; i > 0; i--)
            {
                int j = rng.Next(i + 1);
                var tmp = entries[i]; entries[i] = entries[j]; entries[j] = tmp;
            }
        };

        int blockId = 0;
        int cycle = 0;
        long lastFlush = Stopwatch.GetTimestamp();
        uint lastDesired = entries[0][0];

        while (true)
        {
            double elapsedTotal = (Stopwatch.GetTimestamp() - swStart) * 1.0 / freq;
            if (elapsedTotal >= maxSeconds) break;

            for (int i = 0; i < entries.Count; i++)
            {
                elapsedTotal = (Stopwatch.GetTimestamp() - swStart) * 1.0 / freq;
                if (elapsedTotal >= maxSeconds) break;

                uint desired = entries[i][0];
                uint durationMs = entries[i][1];
                blockId++;
                uint granted = 0;
                int st = NtSetTimerResolution(desired, true, out granted);
                lastDesired = desired;

                // settle: let the timer change take effect and skip transient samples
                Thread.Sleep(settleMs);
                uint actual, aMin, aMax;
                NtQueryTimerResolution(out aMin, out aMax, out actual);

                long blockStart = Stopwatch.GetTimestamp();
                long blockStartEpoch = EpochNow();
                int count = 0;

                while (true)
                {
                    long nowTicks = Stopwatch.GetTimestamp();
                    if ((nowTicks - blockStart) * 1000.0 / freq >= durationMs) break;

                    long t0 = Stopwatch.GetTimestamp();
                    Thread.Sleep(1);
                    long t1 = Stopwatch.GetTimestamp();
                    double sleptMs = (t1 - t0) * 1000.0 / freq;
                    double deltaMs = sleptMs - 1.0;
                    double wall = WallMsFromTicks(t0);
                    sw.Write(blockId.ToString(Inv)); sw.Write(',');
                    sw.Write(((long)Math.Round(wall)).ToString(Inv)); sw.Write(',');
                    sw.Write(sleptMs.ToString("0.000000", Inv)); sw.Write(',');
                    sw.WriteLine(deltaMs.ToString("0.000000", Inv));
                    count++;

                    long sinceFlush = Stopwatch.GetTimestamp() - lastFlush;
                    if (sinceFlush * 1000.0 / freq >= 200)
                    {
                        sw.Flush();
                        lastFlush = Stopwatch.GetTimestamp();
                    }
                }
                long blockEndEpoch = EpochNow();
                sw.Flush();
                bw.WriteLine(string.Join(",", new string[] {
                    blockId.ToString(Inv),
                    cycle.ToString(Inv),
                    desired.ToString(Inv),
                    (desired / 10000.0).ToString("0.0000", Inv),
                    "0x" + st.ToString("X8", Inv),
                    granted.ToString(Inv),
                    (granted / 10000.0).ToString("0.0000", Inv),
                    actual.ToString(Inv),
                    (actual / 10000.0).ToString("0.0000", Inv),
                    blockStartEpoch.ToString(Inv),
                    blockEndEpoch.ToString(Inv),
                    count.ToString(Inv)
                }));
                bw.Flush();
                Console.WriteLine(string.Format(Inv, "block {0} cycle {1} req={2}ms granted={3}ms actual={4}ms st=0x{5:X8} samples={6} start={7} end={8}",
                    blockId, cycle, desired / 10000.0, granted / 10000.0, actual / 10000.0, st, count, blockStartEpoch, blockEndEpoch));
                Console.Out.Flush();
            }
            cycle++;
            if (shuffleSeed != 0) shuffle();
        }

        // release our request on a clean exit
        uint rel;
        NtSetTimerResolution(lastDesired, false, out rel);
        sw.Flush(); sw.Close();
        bw.Flush(); bw.Close();
        Console.WriteLine("sampler exit: blocks=" + blockId);
        return 0;
    }
}

