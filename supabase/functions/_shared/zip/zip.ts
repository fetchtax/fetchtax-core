// Pure ZIP logic for the zip-build edge function: CRC-32 computed in steps,
// the archive layout, and materialising any byte range of the archive. No I/O
// happens here, so it is unit tested in zip_test.ts.
//
// The edge runtime allows about 2 seconds of CPU time per request, so no
// request may do work proportional to a file or the archive. A build has two
// phases: first every member's CRC-32 is computed over byte ranges of at most
// one chunk per request, with the running register stored between requests;
// then the archive is written one chunk per request, reading only the bytes of
// the source files that fall into that chunk.
//
// The archive is STORE-mode (no compression) and never needs ZIP64: the limits
// in supabase/migrations keep it below 4 GiB and 65535 members. Its bytes are a
// pure function of the member names, sizes and contents, so any range can be
// rebuilt identically by a later request. Every timestamp is the fixed DOS date
// 1980-01-01 00:00 for the same reason.

export type Member = {
  position: number;
  name: string;
  size: number;
  /** Bytes already covered by the running checksum. */
  crcOffset: number;
  /** The running CRC-32 register after crcOffset bytes (before the final xor). */
  crcState: number;
  /** The finished checksum, or null while it is still being computed. */
  crc32: number | null;
};

export type Entry = {
  member: Member;
  nameBytes: Uint8Array;
  /** Offset of the local file header in the archive. */
  headerOffset: number;
  /** Offset of the member's data, right after its local header. */
  dataOffset: number;
  /** First offset after the member's data. */
  end: number;
};

export type Layout = {
  entries: Entry[];
  /** Offset of the central directory. */
  directoryOffset: number;
  /** Size of the central directory plus the end record. */
  directorySize: number;
  total: number;
};

const LOCAL_HEADER = 30;
const CENTRAL_HEADER = 46;
const END_RECORD = 22;
const DOS_TIME = 0x0000;
const DOS_DATE = 0x0021; // 1980-01-01
const FLAG_UTF8 = 0x0800;
const U32_MAX = 0xffffffff;
const U16_MAX = 0xffff;

const encoder = new TextEncoder();

// ---------------------------------------------------------------- CRC-32 ---

// Slice-by-8 tables: about five times faster than a byte-at-a-time loop, which
// matters under the edge runtime's CPU limit.
const TABLE = new Uint32Array(8 * 256);
for (let n = 0; n < 256; n++) {
  let c = n;
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
  TABLE[n] = c >>> 0;
}
for (let n = 0; n < 256; n++) {
  let c = TABLE[n];
  for (let t = 1; t < 8; t++) {
    c = TABLE[c & 0xff] ^ (c >>> 8);
    TABLE[t * 256 + n] = c >>> 0;
  }
}

/** The CRC-32 register before any byte has been read. */
export const CRC_INITIAL = 0xffffffff;

/** The finished CRC-32 for a register state. */
export const crcFinish = (state: number) => (state ^ 0xffffffff) >>> 0;

/** CRC-32 (IEEE) of `data`. */
export const crc32 = (data: Uint8Array) => crcFinish(crcUpdate(CRC_INITIAL, data));

/**
 * Feed `data` into a running CRC-32 register and return the new register. The
 * register can be stored between requests, so one file's checksum can be
 * computed over many requests, each reading only a range of the file.
 */
export function crcUpdate(state: number, data: Uint8Array): number {
  let c = state >>> 0;
  let i = 0;
  const n8 = data.length - (data.length % 8);
  while (i < n8) {
    c ^= data[i] | (data[i + 1] << 8) | (data[i + 2] << 16) | (data[i + 3] << 24);
    c = TABLE[1792 + (c & 0xff)] ^ TABLE[1536 + ((c >>> 8) & 0xff)] ^
      TABLE[1280 + ((c >>> 16) & 0xff)] ^ TABLE[1024 + (c >>> 24)] ^
      TABLE[768 + data[i + 4]] ^ TABLE[512 + data[i + 5]] ^
      TABLE[256 + data[i + 6]] ^ TABLE[data[i + 7]];
    i += 8;
  }
  while (i < data.length) c = TABLE[(c ^ data[i++]) & 0xff] ^ (c >>> 8);
  return c >>> 0;
}

// ---------------------------------------------------------------- layout ---

/** Where every member, the central directory and the end record go. */
export function layout(members: Member[]): Layout {
  if (members.length === 0) throw new Error("an archive needs at least one member");
  if (members.length > U16_MAX) throw new Error("too many members for an archive without ZIP64");
  const sorted = [...members].sort((a, b) => a.position - b.position);
  const entries: Entry[] = [];
  let at = 0;
  let directorySize = END_RECORD;
  for (const member of sorted) {
    const nameBytes = encoder.encode(member.name);
    const dataOffset = at + LOCAL_HEADER + nameBytes.length;
    const end = dataOffset + member.size;
    entries.push({ member, nameBytes, headerOffset: at, dataOffset, end });
    directorySize += CENTRAL_HEADER + nameBytes.length;
    at = end;
  }
  const total = at + directorySize;
  if (total > U32_MAX) throw new Error("archive too large for an archive without ZIP64");
  return { entries, directoryOffset: at, directorySize, total };
}

const flagsFor = (nameBytes: Uint8Array) => nameBytes.some((b) => b >= 0x80) ? FLAG_UTF8 : 0;

/** Local file header of one member. */
export function localHeader(entry: Entry, crc: number): Uint8Array {
  const { nameBytes, member } = entry;
  const out = new Uint8Array(LOCAL_HEADER + nameBytes.length);
  const v = new DataView(out.buffer);
  v.setUint32(0, 0x04034b50, true);
  v.setUint16(4, 20, true); // version needed to extract
  v.setUint16(6, flagsFor(nameBytes), true);
  v.setUint16(8, 0, true); // STORE
  v.setUint16(10, DOS_TIME, true);
  v.setUint16(12, DOS_DATE, true);
  v.setUint32(14, crc, true);
  v.setUint32(18, member.size, true);
  v.setUint32(22, member.size, true);
  v.setUint16(26, nameBytes.length, true);
  v.setUint16(28, 0, true);
  out.set(nameBytes, LOCAL_HEADER);
  return out;
}

/** Central directory and end record. Needs the checksum of every member. */
export function directory(lay: Layout, crcs: Map<number, number>): Uint8Array {
  const out = new Uint8Array(lay.directorySize);
  const v = new DataView(out.buffer);
  let p = 0;
  for (const e of lay.entries) {
    const crc = crcs.get(e.member.position);
    if (crc === undefined) throw new Error(`no checksum for member ${e.member.position}`);
    v.setUint32(p, 0x02014b50, true);
    v.setUint16(p + 4, 20, true); // version made by: MS-DOS, 2.0
    v.setUint16(p + 6, 20, true); // version needed to extract
    v.setUint16(p + 8, flagsFor(e.nameBytes), true);
    v.setUint16(p + 10, 0, true); // STORE
    v.setUint16(p + 12, DOS_TIME, true);
    v.setUint16(p + 14, DOS_DATE, true);
    v.setUint32(p + 16, crc, true);
    v.setUint32(p + 20, e.member.size, true);
    v.setUint32(p + 24, e.member.size, true);
    v.setUint16(p + 28, e.nameBytes.length, true);
    // extra field length, comment length, disk number, internal and external
    // attributes are all zero
    v.setUint32(p + 42, e.headerOffset, true);
    out.set(e.nameBytes, p + CENTRAL_HEADER);
    p += CENTRAL_HEADER + e.nameBytes.length;
  }
  const count = lay.entries.length;
  v.setUint32(p, 0x06054b50, true);
  v.setUint16(p + 8, count, true);
  v.setUint16(p + 10, count, true);
  v.setUint32(p + 12, lay.directorySize - END_RECORD, true);
  v.setUint32(p + 16, lay.directoryOffset, true);
  return out;
}

// -------------------------------------------------------------- checksums ---

/** One step of a member's checksum: read bytes [from, to) of its source file. */
export type ChecksumStep = { member: Member; from: number; to: number };

/** The result of a step, as zip_job_record_checksums stores it. */
export type ChecksumProgress = {
  position: number;
  from: number;
  offset: number;
  state: number;
  crc32: number | null;
};

/**
 * The checksum work for one request: the next ranges of members whose
 * checksum isn't finished, in archive order, until `maxBytes` bytes or
 * `maxMembers` members are planned. A file larger than the budget is split
 * over several requests; a request always makes progress on at least one.
 */
export function planChecksums(members: Member[], maxBytes: number, maxMembers: number): ChecksumStep[] {
  const steps: ChecksumStep[] = [];
  let bytes = 0;
  for (const member of [...members].sort((a, b) => a.position - b.position)) {
    if (member.crc32 !== null) continue;
    if (steps.length >= maxMembers || (steps.length > 0 && bytes >= maxBytes)) break;
    const from = member.crcOffset;
    const to = Math.min(member.size, from + Math.max(1, maxBytes - bytes));
    steps.push({ member, from, to });
    bytes += to - from;
  }
  return steps;
}

/**
 * Feeds one step's bytes into the member's running checksum. `read` delivers
 * the bytes of [from, to) in order, in pieces of any size.
 */
export async function runChecksumStep(
  step: ChecksumStep,
  read: (step: ChecksumStep, sink: (piece: Uint8Array) => void) => Promise<void>,
): Promise<ChecksumProgress> {
  let state = step.member.crcState;
  let got = 0;
  if (step.to > step.from) {
    await read(step, (piece) => {
      state = crcUpdate(state, piece);
      got += piece.length;
    });
  }
  if (got !== step.to - step.from) {
    throw new SourceChangedError(
      step.member,
      `${step.member.name}: expected ${step.to - step.from} bytes at ${step.from}, got ${got}`,
    );
  }
  return {
    position: step.member.position,
    from: step.from,
    offset: step.to,
    state,
    crc32: step.to === step.member.size ? crcFinish(state) : null,
  };
}

// ----------------------------------------------------------------- ranges ---

/** A source file changed after the job was created. Rebuilding cannot help. */
export class SourceChangedError extends Error {
  constructor(readonly member: Member, message: string) {
    super(message);
    this.name = "SourceChangedError";
  }
}

/** Reads bytes [from, to) of a member's source file. */
export type RangeReader = (member: Member, from: number, to: number) => Promise<Uint8Array>;

/** Copy the part of `src`, which sits at `srcOffset` in the archive, that falls into [start, end). */
function copyOverlap(out: Uint8Array, start: number, end: number, src: Uint8Array, srcOffset: number) {
  const from = Math.max(start, srcOffset);
  const to = Math.min(end, srcOffset + src.length);
  if (from >= to) return;
  out.set(src.subarray(from - srcOffset, to - srcOffset), from - start);
}

/** Members whose header or data overlaps [start, end). */
export const membersIn = (lay: Layout, start: number, end: number) =>
  lay.entries.filter((e) => e.headerOffset < end && e.end > start);

/**
 * Bytes [start, end) of the archive. Needs every member's finished checksum,
 * because the local headers and the central directory carry them. Reads only
 * the part of each source file that falls into the range, so the work is
 * proportional to the size of the range, not to the size of the files.
 */
export async function buildRange(
  lay: Layout,
  start: number,
  end: number,
  readRange: RangeReader,
  concurrency = 8,
): Promise<Uint8Array> {
  if (!(0 <= start && start < end && end <= lay.total)) {
    throw new Error(`invalid range [${start}, ${end}) of ${lay.total}`);
  }
  const missing = lay.entries.find((e) => e.member.crc32 === null);
  if (missing) throw new Error(`member ${missing.member.position} has no checksum yet`);

  const out = new Uint8Array(end - start);
  const touched = membersIn(lay, start, end);
  let next = 0;
  let failed = false;
  const worker = async () => {
    while (!failed && next < touched.length) {
      const e = touched[next++];
      try {
        copyOverlap(out, start, end, localHeader(e, e.member.crc32!), e.headerOffset);
        const from = Math.max(start, e.dataOffset) - e.dataOffset;
        const to = Math.min(end, e.end) - e.dataOffset;
        if (from < to) {
          const data = await readRange(e.member, from, to);
          if (data.length !== to - from) {
            throw new SourceChangedError(
              e.member,
              `${e.member.name}: expected ${to - from} bytes at ${from}, got ${data.length}`,
            );
          }
          out.set(data, e.dataOffset + from - start);
        }
      } catch (err) {
        failed = true;
        throw err;
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(Math.max(1, concurrency), touched.length) }, worker));

  if (end > lay.directoryOffset) {
    const crcs = new Map(lay.entries.map((e) => [e.member.position, e.member.crc32!]));
    copyOverlap(out, start, end, directory(lay, crcs), lay.directoryOffset);
  }
  return out;
}
