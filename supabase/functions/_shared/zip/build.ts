// The ZIP engine's steps (docs/zip-engine.md), which export-run runs for
// each package of an export:
//
//   zipCreateJob  { files: [{ bucket, path, name? }, ...], file_name? }
//                   -> the job: { job_id, status: 'building', member_count, archive_size, ... }
//   zipBuildJob   { job_id }
//                   -> { status: 'building', phase: 'checksum' | 'write', job_id, offset, ... }
//                      run again, it continues where this request stopped
//                   -> { status: 'complete', archive_bucket, archive_path, archive_size, ... }
//
// The edge runtime allows about 2 seconds of CPU time per request, so one
// zipBuildJob call does one bounded step: it either advances the CRC-32
// of the next source files by at most ZIP_CHUNK_BYTES, or writes one chunk of
// the archive to the resumable upload. It also reads at most 500 source
// files. Progress lives in Supabase: the running checksums in zip_job_members
// and the offset of the resumable upload in Storage. Any request picks up
// where the last one stopped, and repeating a request is safe. Every read of
// a source file checks its ETag and size against the values zip_job_create
// recorded, so a file that changes during the build fails the job instead of
// producing a broken archive.

import { type Ctx, type Input, numberSetting, optStr, str } from "../engine.ts";
import { Api, EngineError } from "../supabase.ts";
import { buildRange, layout, type Member, membersIn, planChecksums, runChecksumStep, SourceChangedError } from "./zip.ts";

const MIB = 1024 * 1024;
// Supabase's resumable uploads work in 6 MiB chunks, so every request except
// the last sends a multiple of that.
const CHUNK_UNIT = 6 * MIB;
const DEFAULT_CHUNK = 4 * CHUNK_UNIT;
const MAX_CHUNK = 8 * CHUNK_UNIT;
// Each source file read is one HTTP request. Capping the files per request
// keeps a job of many tiny files from doing thousands of reads in one go.
const MAX_FILES_PER_REQUEST = 500;
const READ_CONCURRENCY = 8;

type Job = {
  id: string;
  status: string;
  archive_bucket: string;
  archive_path: string;
  member_count: number | null;
  archive_size: number | null;
  upload_id: string | null;
};

type MemberRow = {
  position: number;
  name: string;
  source_bucket: string;
  source_path: string;
  source_etag: string;
  byte_size: number;
  crc_offset: number;
  crc_state: number;
  crc32: number | null;
};

type SourceMember = Member & { bucket: string; path: string; etag: string };

/** ZIP_CHUNK_BYTES: a multiple of 6 MiB up to 48 MiB (default 24 MiB). */
function chunkSize(ctx: Ctx): number {
  const n = numberSetting(ctx.env, "ZIP_CHUNK_BYTES", DEFAULT_CHUNK, CHUNK_UNIT, MAX_CHUNK);
  if (n % CHUNK_UNIT !== 0) throw new EngineError("misconfigured", 500, `ZIP_CHUNK_BYTES must be a multiple of ${CHUNK_UNIT}`);
  return n;
}

/** Runs `fn` over `items` with at most `limit` at a time, in order of start. */
async function pool<T, R>(items: T[], limit: number, fn: (item: T) => Promise<R>): Promise<R[]> {
  const out: R[] = new Array(items.length);
  let next = 0;
  let failed = false;
  const worker = async () => {
    while (!failed && next < items.length) {
      const i = next++;
      try {
        out[i] = await fn(items[i]);
      } catch (err) {
        failed = true;
        throw err;
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(limit, items.length) }, worker));
  return out;
}

/**
 * One bounded step of a build. Each call does at most `chunk` bytes of work
 * and touches at most MAX_FILES_PER_REQUEST source files:
 *
 * 1. checksum phase: continue the CRC-32 of the next members, reading byte
 *    ranges of their source files and storing the running state;
 * 2. write phase, once every checksum is known: write the next chunk of the
 *    archive to the resumable upload, reading only the bytes in that chunk;
 * 3. mark the job complete once the upload has every byte.
 */
export async function step(api: Api, jobId: string, chunk: number) {
  const jobs = await api.select<Job>(
    "zip_jobs",
    `id=eq.${encodeURIComponent(jobId)}&select=id,status,archive_bucket,archive_path,member_count,archive_size,upload_id`,
  );
  const job = jobs[0];
  if (!job) throw new EngineError("job_not_found", 404, "zip job not found", true);
  const report = (phase: string, offset: number, checksummed: number) => ({
    status: phase === "complete" ? "complete" : "building",
    phase,
    job_id: job.id,
    member_count: job.member_count,
    members_checksummed: checksummed,
    offset,
    archive_size: job.archive_size,
  });
  if (job.status === "complete") return report("complete", job.archive_size ?? 0, job.member_count ?? 0);
  if (job.status === "failed") throw new EngineError("job_failed", 409, "zip job failed", true);
  if (job.status !== "building" || job.archive_size === null) {
    throw new EngineError("job_state", 409, "zip job has no layout yet", true);
  }

  const rows = await api.select<MemberRow>(
    "zip_job_members",
    `job_id=eq.${encodeURIComponent(job.id)}` +
      "&select=position,name,source_bucket,source_path,source_etag,byte_size,crc_offset,crc_state,crc32&order=position",
  );
  const members: SourceMember[] = rows.map((r) => ({
    position: r.position,
    name: r.name,
    size: Number(r.byte_size),
    crcOffset: Number(r.crc_offset),
    crcState: Number(r.crc_state),
    crc32: r.crc32 === null ? null : Number(r.crc32),
    bucket: r.source_bucket,
    path: r.source_path,
    etag: r.source_etag,
  }));
  const lay = layout(members);
  if (lay.total !== Number(job.archive_size)) {
    throw new EngineError(
      "layout_mismatch",
      409,
      `the archive layout has ${lay.total} bytes, the job recorded ${job.archive_size}`,
      true,
    );
  }
  const expect = (m: SourceMember) => ({ size: m.size, etag: m.etag });

  // 1. Checksum phase.
  const steps = planChecksums(members, chunk, MAX_FILES_PER_REQUEST);
  if (steps.length > 0) {
    const progress = await pool(steps, READ_CONCURRENCY, (s) =>
      runChecksumStep(s, (st, sink) => {
        const m = st.member as SourceMember;
        return api.readRange(m.bucket, m.path, st.from, st.to, expect(m), sink);
      }));
    await api.rpc("zip_job_record_checksums", { p_job_id: job.id, p_progress: progress });
    const done = members.filter((m) => m.crc32 !== null).length + progress.filter((p) => p.crc32 !== null).length;
    return report("checksum", 0, done);
  }

  // 2. Write phase. Find the upload and how far it got, or start one.
  let uploadId = job.upload_id;
  let offset = uploadId ? await api.tusOffset(uploadId) : null;
  if (uploadId !== null && offset === null) {
    // The upload is gone. If it was the last request that finished it, the
    // archive is already in place and only the completion is missing.
    if (await api.objectSize(job.archive_bucket, job.archive_path) === lay.total) offset = lay.total;
  }
  if (uploadId === null || offset === null) {
    uploadId = await api.tusCreate(job.archive_bucket, job.archive_path, lay.total);
    await api.update("zip_jobs", `id=eq.${job.id}`, { upload_id: uploadId });
    offset = 0;
  }

  if (offset < lay.total) {
    // Up to `chunk` bytes, ending on an upload unit boundary or at the end of
    // the archive. Fewer units when the chunk would read too many files, but
    // never less than one.
    const base = Math.floor(offset / CHUNK_UNIT) * CHUNK_UNIT;
    const endOf = (units: number) => Math.min(lay.total, base + units * CHUNK_UNIT);
    let units = chunk / CHUNK_UNIT;
    while (units > 1 && membersIn(lay, offset, endOf(units)).length > MAX_FILES_PER_REQUEST) units--;
    const end = endOf(units);
    const bytes = await buildRange(lay, offset, end, (m, from, to) => {
      const s = m as SourceMember;
      return api.readRangeBytes(s.bucket, s.path, from, to, expect(s));
    }, READ_CONCURRENCY);

    const result = await api.tusPatch(uploadId, offset, bytes);
    if (result === "gone") {
      await api.update("zip_jobs", `id=eq.${job.id}`, { upload_id: null });
      return report("write", 0, members.length);
    }
    if (result === "conflict") return report("write", offset, members.length);
    offset = end;
  }

  // 3. Complete.
  if (offset === lay.total) {
    await api.rpc("zip_job_complete", { p_job_id: job.id });
    return report("complete", offset, members.length);
  }
  return report("write", offset, members.length);
}

/** Records the sources and lays out the archive. */
export async function zipCreateJob(ctx: Ctx, input: Input): Promise<Record<string, unknown>> {
  return await ctx.api.rpc("zip_job_create", { p_files: input.files ?? null, p_file_name: optStr(input, "file_name") });
}

const JOB_FIELDS = "job_id:id,status,file_name,member_count,archive_bucket,archive_path,archive_size,completed_at,expires_at";

/** One bounded step; the finished job once the archive is complete. */
export async function zipBuildJob(ctx: Ctx, input: Input): Promise<Record<string, unknown>> {
  const jobId = str(input, "job_id");
  let report: Record<string, unknown>;
  try {
    report = await step(ctx.api, jobId, chunkSize(ctx));
  } catch (err) {
    // A permanent failure while building marks the job failed, so nobody keeps
    // retrying a build that cannot succeed.
    const failure = err instanceof SourceChangedError ? new EngineError("source_changed", 409, err.message, true) : err;
    if (
      failure instanceof EngineError && failure.permanent &&
      ["source_changed", "source_missing", "layout_mismatch", "archive_too_large"].includes(failure.code)
    ) {
      await ctx.api.rpc("zip_job_fail", { p_job_id: jobId, p_code: failure.code, p_message: failure.message })
        .catch(() => undefined);
    }
    throw failure;
  }
  if (report.status !== "complete") return report;
  const [job] = await ctx.api.select<Record<string, unknown>>("zip_jobs", `id=eq.${encodeURIComponent(jobId)}&select=${JOB_FIELDS}`);
  return job;
}
