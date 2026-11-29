using System;
using UdonSharp;
using UnityEngine;

namespace Wasdon
{
    /// <summary>
    /// The Julia gallery's UdonSharp baseline. Same integer kernel and same
    /// interface as sdk/conformance/reference/julia.zig, which every
    /// language pack's conformance/julia implements: fields data, side, cre,
    /// cim (c in Q12 fixed point, 4096 = 1.0), maxIter, rowsPerStep and
    /// finished; events Load, Step, Run, Read and SelfTest. Its pixels are
    /// therefore identical to every Wasdon lane's.
    /// </summary>
    [UdonBehaviourSyncMode(BehaviourSyncMode.None)]
    public class UdonSharpJulia : UdonSharpBehaviour
    {
        public const int MaxSide = 256;

        public byte[] data;
        public int side = 64;
        public int cre = -3277;
        public int cim = 639;
        public int maxIter = 32;
        public int rowsPerStep = 8;
        public int finished;

        private byte[] pixels;
        private int size;
        private int cr;
        private int ci;
        private int limit;
        private int row;

        public void Load()
        {
            if (pixels == null) pixels = new byte[MaxSide * MaxSide];
            size = Math.Max(1, Math.Min(side, MaxSide));
            cr = cre;
            ci = cim;
            limit = Math.Max(1, Math.Min(maxIter, 255));
            row = 0;
            finished = 0;
        }

        public void Step()
        {
            Rows(Math.Max(1, rowsPerStep));
        }

        public void Run()
        {
            Rows(size);
        }

        public void Read()
        {
            int count = size * size;
            if (data != null && data.Length >= count) Buffer.BlockCopy(pixels, 0, data, 0, count);
        }

        public void SelfTest()
        {
            Load();
            Run();
            uint hash = 0x811C9DC5;
            int count = size * size;
            for (int i = 0; i < count; i++) hash = (hash ^ pixels[i]) * 16777619u;
            Debug.Log("julia " + size.ToString("D3") + "x" + size.ToString("D3") + " iter=" + limit.ToString("D3") +
                " fnv=0x" + hash.ToString("x8"));
        }

        /// Escape iterations of `count` more rows: |z| > 2 in Q12.
        private void Rows(int count)
        {
            int end = Math.Min(row + count, size);
            for (; row < end; row++)
            {
                int offset = row * size;
                int startIm = (2 * row + 1 - size) * 6144 / size;
                for (int x = 0; x < size; x++)
                {
                    int zr = (2 * x + 1 - size) * 6144 / size;
                    int zi = startIm;
                    int n = 0;
                    while (n < limit)
                    {
                        int zr2 = (zr * zr) >> 12;
                        int zi2 = (zi * zi) >> 12;
                        if (zr2 + zi2 > 16384) break;
                        zi = ((zr * zi) >> 11) + ci;
                        zr = zr2 - zi2 + cr;
                        n++;
                    }
                    pixels[offset + x] = (byte)n;
                }
            }
            finished = row >= size ? 1 : 0;
        }
    }
}
