/**
 * A refusal from the API, or the network failing: its status, its `message_code` (`app.key-invalid`,
 * `auth.insufficient-perk`…), and how long it asked to wait when it was throttled.
 *
 * Only {@link ViaVeritas.request} throws it. Features catch it, log it and keep the values they hold.
 */
export class ViaVeritasError extends Error {
    /**
     * @param message - The API's `message`, or what went wrong (`network: …`, `HTTP 502`).
     * @param status - The HTTP status, or 0 when no answer came (the network, a timeout).
     * @param code - The API's `message_code`, when it sent one.
     * @param retryAfter - How long to wait before trying again (ms), from `Retry-After`.
     */
    constructor(
        message: string,
        /** The HTTP status, or 0 when no answer came (the network, a timeout). */
        readonly status: number,
        /** The API's `message_code` (`app.key-invalid`, `app.key-restricted`, `auth.insufficient-perk`…), or null. */
        readonly code: string | null,
        /** How long the API asked to wait (ms), from `Retry-After`; null when it didn't. */
        readonly retryAfter: number | null,
    ) {
        super(message);
        this.name = 'ViaVeritasError';
    }

    /** Whether it is worth sending again later: the network, a throttle (429), a timeout (408) or the server's own failure (5xx). A refusal isn't. */
    get retryable() {
        return this.status === 0 || this.status === 408 || this.status === 429 || this.status >= 500;
    }
}

/** What {@link ViaVeritas.request} resolves with: the status, the body parsed as JSON (null for a `304` or an empty body), and the `ETag`. */
export type THttpResponse<T> = {status: number; body: T | null; etag: string | null};

export type THttpRequest = {
    method: 'GET' | 'POST';
    url: string;
    headers: Record<string, string>;
    body?: unknown;
    /** Outlives the page (an unload's last flush). */
    keepalive?: boolean;
    timeout: number;
};

// An answer longer than this is a fault, never a ruleset: reading on would only hold the memory.
const MAX_BODY = 10 * 1024 * 1024;
const MAX_RETRY_AFTER = 3600;

/**
 * One request: a 2xx or a 304 resolves, anything else (the network included, as status 0) rejects with
 * `ViaVeritasError`. `timeout` covers the whole exchange, the body included; a body over 10 MB fails as status 0.
 * A body that can't be written as JSON throws its own error, before anything is sent.
 */
export async function send<T>(fetchImpl: typeof fetch, request: THttpRequest): Promise<THttpResponse<T>> {
    const body = request.body === undefined ? undefined : JSON.stringify(request.body);
    const controller = typeof AbortController !== 'undefined' ? new AbortController() : null;
    let timer: ReturnType<typeof setTimeout> | null = null;
    const expired = new Promise<never>((_, reject) => {
        timer = setTimeout(() => {
            controller?.abort();
            reject(new ViaVeritasError('network: timed out', 0, null, null));
        }, request.timeout);
    });
    expired.catch(() => undefined);

    try {
        let response: Response;
        try {
            response = await Promise.race([
                fetchImpl(request.url, {
                    method: request.method,
                    headers: body === undefined ? request.headers : {...request.headers, 'content-type': 'application/json'},
                    body,
                    keepalive: request.keepalive,
                    signal: controller?.signal,
                }),
                expired,
            ]);
        } catch (error) {
            if (error instanceof ViaVeritasError) throw error;
            throw new ViaVeritasError(`network: ${(error as Error)?.message ?? error}`, 0, null, null);
        }

        const etag = response.headers.get('etag');
        if (response.status === 304) return {status: 304, body: null, etag};
        const text = await Promise.race([readText(response), expired]);
        const parsed = text ? safeJson(text) : null;
        if (response.ok) return {status: response.status, body: parsed as T, etag};

        const error = (parsed ?? {}) as {message?: unknown; message_code?: unknown};
        const retry = Number(response.headers.get('retry-after'));
        throw new ViaVeritasError(
            typeof error.message === 'string' ? error.message : `HTTP ${response.status}`,
            response.status,
            typeof error.message_code === 'string' ? error.message_code : null,
            Number.isFinite(retry) && retry > 0 ? Math.min(retry, MAX_RETRY_AFTER) * 1000 : null,
        );
    } finally {
        if (timer) clearTimeout(timer);
    }
}

async function readText(response: Response): Promise<string> {
    try {
        const length = Number(response.headers.get('content-length'));
        if (Number.isFinite(length) && length > MAX_BODY) throw new Error('the answer is over 10 MB');
        const reader = response.body?.getReader?.();
        if (!reader || typeof TextDecoder === 'undefined') {
            const text = await response.text();
            if (text.length > MAX_BODY) throw new Error('the answer is over 10 MB');
            return text;
        }
        const decoder = new TextDecoder();
        let text = '';
        let read = 0;
        for (;;) {
            const {done, value} = await reader.read();
            if (done) break;
            read += value.byteLength;
            if (read > MAX_BODY) {
                void reader.cancel().catch(() => undefined);
                throw new Error('the answer is over 10 MB');
            }
            text += decoder.decode(value, {stream: true});
        }
        return text + decoder.decode();
    } catch (error) {
        throw new ViaVeritasError(`network: ${(error as Error)?.message ?? error}`, 0, null, null);
    }
}

function safeJson(text: string): unknown {
    try {
        return JSON.parse(text);
    } catch {
        return null;
    }
}
