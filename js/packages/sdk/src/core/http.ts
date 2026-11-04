/**
 * A refusal from the API: its status, its `message_code` (`app.key-invalid`, `auth.insufficient-perk`…), and how long it
 * asked to wait (`Retry-After`, in ms) when it was throttled.
 */
export class ViaVeritasError extends Error {
    constructor(
        message: string,
        readonly status: number,
        readonly code: string | null,
        readonly retryAfter: number | null,
    ) {
        super(message);
        this.name = 'ViaVeritasError';
    }

    /** Worth sending again later: the network, a throttle, a timeout or the server's own failure. A refusal isn't. */
    get retryable() {
        return this.status === 0 || this.status === 408 || this.status === 429 || this.status >= 500;
    }
}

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

/** One request: a 2xx or a 304 resolves, anything else (the network included, as status 0) rejects with `ViaVeritasError`. */
export async function send<T>(fetchImpl: typeof fetch, request: THttpRequest): Promise<THttpResponse<T>> {
    const controller = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = controller ? setTimeout(() => controller.abort(), request.timeout) : null;
    let response: Response;
    try {
        response = await fetchImpl(request.url, {
            method: request.method,
            headers: request.body === undefined ? request.headers : {...request.headers, 'content-type': 'application/json'},
            body: request.body === undefined ? undefined : JSON.stringify(request.body),
            keepalive: request.keepalive,
            signal: controller?.signal,
        });
    } catch (error) {
        throw new ViaVeritasError(`network: ${(error as Error)?.message ?? error}`, 0, null, null);
    } finally {
        if (timer) clearTimeout(timer);
    }

    const etag = response.headers.get('etag');
    if (response.status === 304) return {status: 304, body: null, etag};
    const text = await response.text().catch(() => '');
    const body = text ? safeJson(text) : null;
    if (response.ok) return {status: response.status, body: body as T, etag};

    const error = (body ?? {}) as {message?: unknown; message_code?: unknown};
    const retry = Number(response.headers.get('retry-after'));
    throw new ViaVeritasError(
        typeof error.message === 'string' ? error.message : `HTTP ${response.status}`,
        response.status,
        typeof error.message_code === 'string' ? error.message_code : null,
        Number.isFinite(retry) && retry > 0 ? retry * 1000 : null,
    );
}

function safeJson(text: string): unknown {
    try {
        return JSON.parse(text);
    } catch {
        return null;
    }
}
