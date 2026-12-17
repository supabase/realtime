const MAX_STRING = 512;
const MAX_DEPTH = 6;

// realtime-js logs the socket URL verbatim, apikey query param and all, and that string ends up in
// the log row, its title attribute and the exported file. Strip credentials before anything else
// sees them.
const CREDENTIAL_PARAM = /([?&](?:apikey|token|access_token)=)[^&\s]+/gi;
const JWT = /\beyJ[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\.[A-Za-z0-9_-]{4,}\b/g;

function redact(text) {
  return text.replace(CREDENTIAL_PARAM, "$1[redacted]").replace(JWT, "[redacted]");
}

function fromDomEvent(value) {
  if (typeof Event === "undefined" || !(value instanceof Event)) return null;

  const out = { type: value.type };
  if (typeof value.code === "number") out.code = value.code;
  if (value.reason) out.reason = value.reason;
  if (value.message) out.message = value.message;
  if (value.wasClean !== undefined) out.was_clean = value.wasClean;
  return out;
}

function cleanPayload(value, depth = 0) {
  if (value === null || value === undefined) return undefined;
  if (depth > MAX_DEPTH) return "[nested]";

  if (typeof value === "string") {
    const trimmed = redact(value.trim());
    if (trimmed === "") return undefined;
    return trimmed.length > MAX_STRING ? `${trimmed.slice(0, MAX_STRING)}… (${trimmed.length} chars)` : trimmed;
  }

  if (typeof value !== "object") return value;

  if (value instanceof Error) return { name: value.name, message: value.message };

  const domEvent = fromDomEvent(value);
  if (domEvent) return domEvent;

  if (Array.isArray(value)) {
    const items = value.map((item) => cleanPayload(item, depth + 1)).filter((item) => item !== undefined);
    return items.length ? items : undefined;
  }

  const out = {};
  for (const [key, item] of Object.entries(value)) {
    const cleaned = cleanPayload(item, depth + 1);
    if (cleaned !== undefined) out[key] = cleaned;
  }
  return Object.keys(out).length ? out : undefined;
}

function unwrap(payload) {
  const cleaned = cleanPayload(payload);
  if (cleaned && typeof cleaned === "object" && !Array.isArray(cleaned)) {
    const keys = Object.keys(cleaned);
    if (keys.length === 1 && keys[0] === "data") return cleaned.data;
  }
  return cleaned;
}

export function formatLogEvent(category, event, payload) {
  return {
    category,
    event: typeof event === "string" ? redact(event) : event,
    payload: unwrap(payload) ?? {},
  };
}
