import { assert, assertEquals, assertRejects } from "jsr:@std/assert@1";
import {
  buildRange,
  CRC_INITIAL,
  crc32,
  crcFinish,
  crcUpdate,
  layout,
  type Member,
  planChecksums,
  runChecksumStep,
  SourceChangedError,
} from "./zip.ts";

const enc = new TextEncoder();

function pseudoRandom(size: number, seed: number): Uint8Array {
  const out = new Uint8Array(size);
  let x = seed >>> 0 || 1;
  for (let i = 0; i < size; i++) {
    x ^= x << 13;
    x ^= x >>> 17;
    x ^= x << 5;
    out[i] = x & 0xff;
  }
  return out;
}

function fixture(sizes: number[], names?: string[]) {
  const data = new Map<number, Uint8Array>();
  const members: Member[] = sizes.map((size, i) => {
    data.set(i, pseudoRandom(size, i + 1));
    return {
      position: i,
      name: names?.[i] ?? `folder/file-${i}.bin`,
      size,
      crcOffset: 0,
      crcState: CRC_INITIAL,
      crc32: null,
    };
  });
  const readRange = (m: Member, from: number, to: number) => Promise.resolve(data.get(m.position)!.slice(from, to));
  return { members, data, readRange };
}

/** Runs the checksum phase the way the edge function does, request by request. */
async function checksumAll(members: Member[], data: Map<number, Uint8Array>, budget: number, maxMembers = 500) {
  let requests = 0;
  for (;;) {
    const steps = planChecksums(members, budget, maxMembers);
    if (steps.length === 0) return requests;
    requests++;
    const planned = steps.reduce((n, s) => n + s.to - s.from, 0);
    assert(planned <= Math.max(budget, 1), `request ${requests} planned ${planned} bytes`);
    for (const step of steps) {
      const p = await runChecksumStep(step, (s, sink) => {
        // Deliver in odd-sized pieces, like a network stream.
        const bytes = data.get(s.member.position)!.subarray(s.from, s.to);
        for (let i = 0; i < bytes.length; i += 777) sink(bytes.subarray(i, i + 777));
        return Promise.resolve();
      });
      const m = members.find((x) => x.position === p.position)!;
      assertEquals(m.crcOffset, p.from);
      m.crcOffset = p.offset;
      m.crcState = p.state;
      m.crc32 = p.crc32;
    }
  }
}

async function wholeArchive(sizes: number[], names?: string[]) {
  const { members, data, readRange } = fixture(sizes, names);
  await checksumAll(members, data, 1 << 30);
  const lay = layout(members);
  const bytes = await buildRange(lay, 0, lay.total, readRange);
  return { lay, bytes, data, members };
}

/** A minimal reader: walks the central directory and checks every member. */
function readZip(bytes: Uint8Array) {
  const v = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const eocd = bytes.length - 22;
  assertEquals(v.getUint32(eocd, true), 0x06054b50);
  const count = v.getUint16(eocd + 10, true);
  const cdSize = v.getUint32(eocd + 12, true);
  const cdOffset = v.getUint32(eocd + 16, true);
  assertEquals(cdOffset + cdSize, eocd);
  const out: { name: string; data: Uint8Array; flags: number }[] = [];
  let p = cdOffset;
  for (let i = 0; i < count; i++) {
    assertEquals(v.getUint32(p, true), 0x02014b50);
    const flags = v.getUint16(p + 8, true);
    const crc = v.getUint32(p + 16, true);
    const size = v.getUint32(p + 20, true);
    const nameLen = v.getUint16(p + 28, true);
    const local = v.getUint32(p + 42, true);
    const name = new TextDecoder().decode(bytes.subarray(p + 46, p + 46 + nameLen));
    assertEquals(v.getUint32(local, true), 0x04034b50);
    assertEquals(v.getUint32(local + 14, true), crc);
    const localNameLen = v.getUint16(local + 26, true);
    const data = bytes.subarray(local + 30 + localNameLen, local + 30 + localNameLen + size);
    assertEquals(crc32(data), crc);
    out.push({ name, data, flags });
    p += 46 + nameLen;
  }
  return out;
}

Deno.test("crc32 matches known values", () => {
  assertEquals(crc32(new Uint8Array()), 0);
  assertEquals(crc32(enc.encode("123456789")), 0xcbf43926);
  assertEquals(crc32(enc.encode("The quick brown fox jumps over the lazy dog")), 0x414fa339);
});

Deno.test("a checksum computed in pieces equals the checksum of the whole", () => {
  const data = pseudoRandom(100_003, 9);
  for (const piece of [1, 7, 8, 4096, 65_537]) {
    let state = CRC_INITIAL;
    for (let i = 0; i < data.length; i += piece) state = crcUpdate(state, data.subarray(i, i + piece));
    assertEquals(crcFinish(state), crc32(data), `pieces of ${piece}`);
  }
});

Deno.test("layout matches the size formula used by zip_job_create", () => {
  const { members } = fixture([0, 5, 1000], ["a", "b/ü.txt", "c"]);
  const lay = layout(members);
  const sql = members.reduce((s, m) => s + 30 + enc.encode(m.name).length + m.size + 46 + enc.encode(m.name).length, 0) + 22;
  assertEquals(lay.total, sql);
});

Deno.test("the checksum phase never plans more than the budget per request", async () => {
  // One file far larger than the budget, small ones and empty ones.
  const sizes = [250_000, 10, 0, 3, 99_999, 0, 40_000];
  const { members, data } = fixture(sizes);
  const requests = await checksumAll(members, data, 32_768);
  members.forEach((m, i) => assertEquals(m.crc32, crc32(data.get(i)!), `member ${i}`));
  assert(requests >= Math.ceil(sizes.reduce((a, b) => a + b) / 32_768), `${requests} requests`);
});

Deno.test("the checksum phase caps the files per request", () => {
  const { members } = fixture(Array(50).fill(1));
  const steps = planChecksums(members, 1 << 20, 20);
  assertEquals(steps.length, 20);
  assertEquals(steps.map((s) => s.member.position), [...Array(20).keys()]);
});

Deno.test("a whole archive reads back with the right names, contents and checksums", async () => {
  const names = ["a.txt", "dir/b.bin", "dir/sub/ümlaut.pdf", "empty"];
  const { bytes, data } = await wholeArchive([10, 70_000, 3, 0], names);
  const entries = readZip(bytes);
  assertEquals(entries.map((e) => e.name), names);
  entries.forEach((e, i) => assertEquals(e.data, data.get(i)));
  assertEquals(entries[2].flags & 0x0800, 0x0800, "non-ASCII names are flagged as UTF-8");
  assertEquals(entries[0].flags & 0x0800, 0);
});

Deno.test("ranges built separately concatenate to the whole archive", async () => {
  const sizes = [1, 4096, 100_000, 7, 65_536, 0, 33_333];
  const whole = await wholeArchive(sizes);
  for (const step of [7, 13, 4096, 50_000, whole.lay.total]) {
    const parts: Uint8Array[] = [];
    for (let at = 0; at < whole.lay.total; at += step) {
      parts.push(await buildRange(whole.lay, at, Math.min(whole.lay.total, at + step), (m, from, to) =>
        Promise.resolve(whole.data.get(m.position)!.slice(from, to))));
    }
    const joined = new Uint8Array(whole.lay.total);
    let p = 0;
    for (const part of parts) {
      joined.set(part, p);
      p += part.length;
    }
    assertEquals(joined, whole.bytes, `step ${step}`);
  }
});

Deno.test("a range reads only the bytes of the source files inside it", async () => {
  const { lay, data } = await wholeArchive([100_000, 100_000, 100_000]);
  const reads: [number, number, number][] = [];
  const start = lay.entries[1].dataOffset + 10;
  const end = lay.entries[1].dataOffset + 1010;
  const bytes = await buildRange(lay, start, end, (m, from, to) => {
    reads.push([m.position, from, to]);
    return Promise.resolve(data.get(m.position)!.slice(from, to));
  });
  assertEquals(reads, [[1, 10, 1010]]);
  assertEquals(bytes, data.get(1)!.slice(10, 1010));
});

Deno.test("no range is written while a checksum is unknown", async () => {
  const { members, readRange } = fixture([100, 100]);
  const lay = layout(members);
  await assertRejects(() => buildRange(lay, 0, 10, readRange), Error, "no checksum");
});

Deno.test("a source that returns the wrong number of bytes is reported, not written", async () => {
  const { lay } = await wholeArchive([100]);
  await assertRejects(
    () => buildRange(lay, 0, lay.total, () => Promise.resolve(new Uint8Array(99))),
    SourceChangedError,
  );
  const { members } = fixture([100]);
  const [step] = planChecksums(members, 1000, 10);
  await assertRejects(
    () => runChecksumStep(step, (_s, sink) => Promise.resolve(sink(new Uint8Array(50)))),
    SourceChangedError,
  );
});

Deno.test("unzip -t accepts the archive", async () => {
  const which = await new Deno.Command("sh", { args: ["-c", "command -v unzip"] }).output().catch(() => null);
  if (!which?.success) {
    console.warn("unzip not installed, skipping");
    return;
  }
  const { bytes } = await wholeArchive([10, 70_000, 0, 1234], ["a.txt", "dir/b.bin", "empty", "dir/ä.txt"]);
  const path = await Deno.makeTempFile({ suffix: ".zip" });
  try {
    await Deno.writeFile(path, bytes);
    const res = await new Deno.Command("unzip", { args: ["-t", path] }).output();
    assert(res.success, new TextDecoder().decode(res.stdout) + new TextDecoder().decode(res.stderr));
  } finally {
    await Deno.remove(path);
  }
});
