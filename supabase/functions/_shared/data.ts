// Deleting a user's data (ground rules section 5):
//
//   data-purge-expired  {}  -> { status: 'complete' | 'more', files_deleted, rows_deleted }
//   data-delete-all     {}  -> { status: 'complete' | 'more', files_deleted, rows_deleted }
//
// Files go first, through the Storage API, because deleting rows in SQL
// doesn't delete files; then the rows, through security invoker functions.
// 'more' means a batch limit was reached: call again.

import type { Ctx, Input } from "./engine.ts";
import type { Api } from "./supabase.ts";

/** Files listed per request; if that many come back, there may be more. */
const FILE_BATCH = 1000;
/** Synchronised data-source rows deleted per request. */
const RAW_ROW_BATCH = 20_000;

type StoredFile = { bucket: string; path: string };

/** Deletes the listed files, up to 100 per Storage request and bucket. Returns how many were listed. */
async function deleteFiles(api: Api, listing: string): Promise<{ count: number; more: boolean }> {
  const files = (await api.rpc<StoredFile[]>(listing, {}, `limit=${FILE_BATCH}`)).filter((f) => f.bucket);
  const byBucket = new Map<string, string[]>();
  for (const f of files) byBucket.set(f.bucket, [...(byBucket.get(f.bucket) ?? []), f.path]);
  for (const [bucket, paths] of byBucket) {
    for (let i = 0; i < paths.length; i += 100) await api.remove(bucket, paths.slice(i, i + 100));
  }
  return { count: files.length, more: files.length >= FILE_BATCH };
}

/** The caller's expiring data past expires_at. Idempotent. */
export async function dataPurgeExpired(ctx: Ctx, _input: Input): Promise<Record<string, unknown>> {
  const files = await deleteFiles(ctx.api, "data_expired_files");
  if (files.more) return { status: "more", files_deleted: files.count, rows_deleted: 0 };
  const rows = await ctx.api.rpc<number>("data_purge_expired", {});
  return { status: "complete", files_deleted: files.count, rows_deleted: Number(rows) };
}

/**
 * Every file and row of the caller, in every category. Files the engine only
 * read, such as ZIP sources, are left alone. Afterwards the integration
 * deletes the user from Supabase Auth (ground rules 6.6).
 */
export async function dataDeleteAll(ctx: Ctx, _input: Input): Promise<Record<string, unknown>> {
  const files = await deleteFiles(ctx.api, "data_all_files");
  if (files.more) return { status: "more", files_deleted: files.count, rows_deleted: 0 };
  const raw = Number(await ctx.api.rpc<number>("data_delete_raw", { p_limit: RAW_ROW_BATCH }));
  if (raw >= RAW_ROW_BATCH) return { status: "more", files_deleted: files.count, rows_deleted: raw };
  const rows = Number(await ctx.api.rpc<number>("data_delete_all", {}));
  return { status: "complete", files_deleted: files.count, rows_deleted: raw + rows };
}
