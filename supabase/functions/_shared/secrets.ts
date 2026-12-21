// Encryption of connections.secrets (ground rules 2.14).
//
// AES-256-GCM with a key only the adapter edge functions hold, in the
// environment variable ADAPTER_KEY_ENCRYPTION_KEY (32 bytes, base64). The
// connection's id and owner are bound to the ciphertext as additional data,
// so a sealed value copied into another row doesn't decrypt.
//
// Stored shape: { "v": 1, "iv": "<base64>", "ct": "<base64>" }

export type Sealed = { v: 1; iv: string; ct: string };

const enc = new TextEncoder();
const dec = new TextDecoder();

function b64(bytes: Uint8Array): string {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s);
}

function unb64(text: string): Uint8Array<ArrayBuffer> {
  const s = atob(text);
  const out = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) out[i] = s.charCodeAt(i);
  return out;
}

export async function importKey(base64Key: string | undefined): Promise<CryptoKey> {
  if (!base64Key) throw new Error("ADAPTER_KEY_ENCRYPTION_KEY is not set");
  const raw = unb64(base64Key.trim());
  if (raw.length !== 32) throw new Error("ADAPTER_KEY_ENCRYPTION_KEY must be 32 bytes, base64-encoded");
  return await crypto.subtle.importKey("raw", raw, "AES-GCM", false, ["encrypt", "decrypt"]);
}

function binding(connectionId: string, ownerId: string): Uint8Array<ArrayBuffer> {
  return new Uint8Array(enc.encode(`fetchtax-connection:${connectionId}:${ownerId}`));
}

export async function seal(
  key: CryptoKey,
  connectionId: string,
  ownerId: string,
  value: Record<string, unknown>,
): Promise<Sealed> {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: binding(connectionId, ownerId) },
    key,
    enc.encode(JSON.stringify(value)),
  );
  return { v: 1, iv: b64(iv), ct: b64(new Uint8Array(ct)) };
}

/** The decrypted value, or null if it doesn't decrypt for this connection. */
export async function open(
  key: CryptoKey,
  connectionId: string,
  ownerId: string,
  sealed: unknown,
): Promise<Record<string, unknown> | null> {
  const s = sealed as Partial<Sealed> | null;
  if (!s || s.v !== 1 || typeof s.iv !== "string" || typeof s.ct !== "string") return null;
  try {
    const plain = await crypto.subtle.decrypt(
      { name: "AES-GCM", iv: unb64(s.iv), additionalData: binding(connectionId, ownerId) },
      key,
      unb64(s.ct),
    );
    const value = JSON.parse(dec.decode(plain));
    return value && typeof value === "object" && !Array.isArray(value) ? value : null;
  } catch {
    return null;
  }
}
