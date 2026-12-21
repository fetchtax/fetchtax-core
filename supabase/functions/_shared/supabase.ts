// Calls to the Supabase APIs, always with the caller's access token and the
// API key the caller sent (ground rules 3.1, 3.10). Nothing here holds a key of
// its own. Every failed request throws an EngineError that carries the
// failed request's own error code and message (ground rules 2.11).

export class EngineError extends Error {
  constructor(
    readonly code: string,
    readonly status: number,
    message: string,
    readonly permanent = false,
  ) {
    super(message);
    this.name = "EngineError";
  }
}

export type Caller = { apikey: string; token: string };

const TUS_VERSION = "1.0.0";

export class Api {
  constructor(readonly baseUrl: string, readonly caller: Caller) {}

  private headers(extra: Record<string, string> = {}): Record<string, string> {
    return {
      apikey: this.caller.apikey,
      authorization: `Bearer ${this.caller.token}`,
      ...extra,
    };
  }

  // ------------------------------------------------------------- Data API --

  private async rest(path: string, init: RequestInit = {}): Promise<Response> {
    const res = await fetch(`${this.baseUrl}/rest/v1/${path}`, {
      ...init,
      headers: { ...this.headers({ "content-type": "application/json" }), ...(init.headers ?? {}) },
    });
    if (!res.ok) {
      const body = await res.json().catch(() => ({}));
      throw restError(res.status, body);
    }
    return res;
  }

  /** Calls a database function. `query` adds PostgREST parameters, such as a limit. */
  async rpc<T>(fn: string, args: Record<string, unknown>, query = ""): Promise<T> {
    const res = await this.rest(`rpc/${fn}${query ? `?${query}` : ""}`, { method: "POST", body: JSON.stringify(args) });
    const text = await res.text();
    return (text ? JSON.parse(text) : null) as T;
  }

  /** Inserts rows. */
  async insert(table: string, rows: unknown[]): Promise<void> {
    if (rows.length === 0) return;
    const res = await this.rest(table, {
      method: "POST",
      headers: { prefer: "return=minimal" },
      body: JSON.stringify(rows),
    });
    await res.body?.cancel();
  }

  /** Inserts rows, or updates the rows that clash on `onConflict`. */
  async upsert(table: string, onConflict: string, rows: unknown[]): Promise<void> {
    if (rows.length === 0) return;
    const res = await this.rest(`${table}?on_conflict=${encodeURIComponent(onConflict)}`, {
      method: "POST",
      // on_conflict alone would only insert; merge-duplicates makes it an upsert.
      headers: { prefer: "resolution=merge-duplicates,return=minimal" },
      body: JSON.stringify(rows),
    });
    await res.body?.cancel();
  }

  /** Rows of a table, following PostgREST pagination. */
  async select<T>(table: string, query: string, pageSize = 1000): Promise<T[]> {
    const rows: T[] = [];
    for (let offset = 0;; offset += pageSize) {
      const res = await this.rest(`${table}?${query}&limit=${pageSize}&offset=${offset}`);
      const page = (await res.json()) as T[];
      rows.push(...page);
      if (page.length < pageSize) return rows;
    }
  }

  async update(table: string, filter: string, values: Record<string, unknown>): Promise<void> {
    const res = await this.rest(`${table}?${filter}`, {
      method: "PATCH",
      headers: { prefer: "return=minimal" },
      body: JSON.stringify(values),
    });
    await res.body?.cancel();
  }

  // ---------------------------------------------------------- Storage API --

  /**
   * Bytes [from, to) of a stored object, delivered to `sink` in order as they
   * arrive, without buffering the range. Fails with source_changed if the
   * object's ETag or size differ from what the job recorded, because then the
   * archive would mix two versions of the file.
   */
  async readRange(
    bucket: string,
    path: string,
    from: number,
    to: number,
    expect: { size: number; etag: string },
    sink: (piece: Uint8Array) => void,
  ): Promise<void> {
    if (to <= from) return;
    const url = `${this.baseUrl}/storage/v1/object/authenticated/${bucket}/${encodePath(path)}`;
    for (let attempt = 0;; attempt++) {
      const res = await fetch(url, { headers: this.headers({ range: `bytes=${from}-${to - 1}` }) });
      if (res.ok && res.body) {
        const etag = normalizeEtag(res.headers.get("etag"));
        const total = res.status === 206
          ? Number((res.headers.get("content-range") ?? "").split("/")[1])
          : Number(res.headers.get("content-length"));
        const changed = (expect.etag !== "" && etag !== normalizeEtag(expect.etag)) || total !== expect.size ||
          (res.status !== 206 && !(from === 0 && to === expect.size));
        if (changed) {
          await res.body.cancel();
          throw new EngineError(
            "source_changed",
            409,
            `source file ${bucket}/${path} changed after the job was created`,
            true,
          );
        }
        const reader = res.body.getReader();
        let got = 0;
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          got += value.length;
          if (got > to - from) {
            await reader.cancel();
            throw new EngineError("source_changed", 409, `source file ${bucket}/${path} sent more bytes than asked`, true);
          }
          sink(value);
        }
        return;
      }
      const text = await res.text();
      // Storage reports a missing object as 400 or 404 with a not_found error.
      if (res.status === 404 || (res.status === 400 && /not.?found/i.test(text))) {
        throw new EngineError("source_missing", 409, `source file ${bucket}/${path} no longer exists`, true);
      }
      if (res.status === 416) {
        throw new EngineError("source_changed", 409, `source file ${bucket}/${path} is shorter than recorded`, true);
      }
      if (res.status >= 500 && attempt < 2) {
        await new Promise((r) => setTimeout(r, 250 * (attempt + 1)));
        continue;
      }
      throw new EngineError("storage_error", 502, `reading ${bucket}/${path} failed: ${res.status} ${text}`);
    }
  }

  /** Bytes [from, to) of a stored object in one buffer. */
  async readRangeBytes(
    bucket: string,
    path: string,
    from: number,
    to: number,
    expect: { size: number; etag: string },
  ): Promise<Uint8Array> {
    const out = new Uint8Array(to - from);
    let at = 0;
    await this.readRange(bucket, path, from, to, expect, (piece) => {
      out.set(piece, at);
      at += piece.length;
    });
    return at === out.length ? out : out.subarray(0, at);
  }

  /** Size of a stored object, or null if it doesn't exist. */
  async objectSize(bucket: string, path: string): Promise<number | null> {
    const res = await fetch(
      `${this.baseUrl}/storage/v1/object/info/authenticated/${bucket}/${encodePath(path)}`,
      { headers: this.headers() },
    );
    if (!res.ok) {
      await res.body?.cancel();
      if (res.status === 400 || res.status === 404) return null;
      throw new EngineError("storage_error", 502, `reading the size of ${path} failed: ${res.status}`);
    }
    const info = await res.json().catch(() => null);
    const size = info?.size ?? info?.metadata?.size;
    return typeof size === "number" ? size : null;
  }

  /** Stores an object, replacing one at the same path. */
  async upload(bucket: string, path: string, body: BodyInit, contentType: string): Promise<void> {
    const res = await fetch(`${this.baseUrl}/storage/v1/object/${bucket}/${encodePath(path)}`, {
      method: "POST",
      headers: this.headers({ "content-type": contentType, "x-upsert": "true" }),
      body,
    });
    if (!res.ok) throw await storageError(res, `storing ${bucket}/${path}`);
    await res.body?.cancel();
  }

  /** Deletes up to 100 objects of one bucket. */
  async remove(bucket: string, paths: string[]): Promise<void> {
    const res = await fetch(`${this.baseUrl}/storage/v1/object/${bucket}`, {
      method: "DELETE",
      headers: this.headers({ "content-type": "application/json" }),
      body: JSON.stringify({ prefixes: paths }),
    });
    if (!res.ok) throw await storageError(res, `deleting files in ${bucket}`);
    await res.body?.cancel();
  }

  // ----------------------------------------------- resumable uploads (TUS) --

  private tusUrl(id = ""): string {
    return `${this.baseUrl}/storage/v1/upload/resumable${id ? `/${id}` : ""}`;
  }

  /** Start a resumable upload. Returns the upload id. */
  async tusCreate(bucket: string, path: string, length: number): Promise<string> {
    const meta = [
      ["bucketName", bucket],
      ["objectName", path],
      ["contentType", "application/zip"],
    ].map(([k, v]) => `${k} ${btoa(v)}`).join(",");
    const res = await fetch(this.tusUrl(), {
      method: "POST",
      headers: this.headers({
        "tus-resumable": TUS_VERSION,
        "upload-length": String(length),
        "upload-metadata": meta,
        "x-upsert": "true",
      }),
    });
    const text = await res.text();
    if (res.status === 413) {
      throw new EngineError("archive_too_large", 413, "the archive is larger than the zip-archives bucket allows", true);
    }
    const location = res.headers.get("location");
    if (!res.ok || !location) {
      throw new EngineError("storage_error", 502, `starting the upload failed: ${res.status} ${text}`);
    }
    // Keep only the id: the host in Location is the one the request came in on.
    return location.replace(/\/+$/, "").split("/").pop()!;
  }

  /** Bytes the upload has received, or null if the upload no longer exists. */
  async tusOffset(id: string): Promise<number | null> {
    const res = await fetch(this.tusUrl(id), {
      method: "HEAD",
      headers: this.headers({ "tus-resumable": TUS_VERSION }),
    });
    await res.body?.cancel();
    if (res.status === 404 || res.status === 410) return null;
    const offset = res.headers.get("upload-offset");
    if (!res.ok || offset === null) {
      throw new EngineError("storage_error", 502, `reading the upload offset failed: ${res.status}`);
    }
    return Number(offset);
  }

  /**
   * Append bytes at `offset`. Returns "ok", "conflict" when the upload is at a
   * different offset (another request got there first), or "gone".
   */
  async tusPatch(id: string, offset: number, bytes: Uint8Array): Promise<"ok" | "conflict" | "gone"> {
    const res = await fetch(this.tusUrl(id), {
      method: "PATCH",
      headers: this.headers({
        "tus-resumable": TUS_VERSION,
        "upload-offset": String(offset),
        "content-type": "application/offset+octet-stream",
      }),
      body: bytes as Uint8Array<ArrayBuffer>,
    });
    const text = await res.text();
    if (res.ok) return "ok";
    if (res.status === 409 || res.status === 423) return "conflict";
    if (res.status === 404 || res.status === 410) return "gone";
    if (res.status === 413) {
      throw new EngineError("archive_too_large", 413, "the archive is larger than the zip-archives bucket allows", true);
    }
    throw new EngineError("storage_error", 502, `uploading at offset ${offset} failed: ${res.status} ${text}`);
  }
}

const encodePath = (p: string) => p.split("/").map(encodeURIComponent).join("/");

/** An ETag without quotes or the weak prefix, for comparing. */
export const normalizeEtag = (etag: string | null) => (etag ?? "").replace(/^W\//, "").replace(/"/g, "");

/** A failed Storage request, with Storage's own error code and message. */
async function storageError(res: Response, what: string): Promise<EngineError> {
  const text = await res.text();
  let body: Record<string, unknown> = {};
  try {
    body = JSON.parse(text);
  } catch { /* not JSON */ }
  const code = typeof body.error === "string" && body.error ? body.error : "storage_error";
  const message = typeof body.message === "string" ? body.message : text.slice(0, 500);
  return new EngineError(code, res.status >= 500 ? 502 : res.status, `${what} failed (${res.status}): ${message}`);
}

/** Map a PostgREST error to an EngineError with the database's error code. */
export function restError(status: number, body: Record<string, unknown>): EngineError {
  const code = String(body?.code ?? "");
  const message = String(body?.message ?? `request failed with ${status}`);
  switch (code) {
    case "ZIP02":
      return new EngineError("job_not_found", 404, message, true);
    case "ZIP03":
      return new EngineError("job_state", 409, message, true);
    case "ZIP04":
      return new EngineError("source_changed", 409, message, true);
    case "PGRST301":
    case "PGRST302":
      return new EngineError("unauthorized", 401, message);
  }
  return new EngineError(code || "database_error", status >= 500 ? 502 : status, message);
}
