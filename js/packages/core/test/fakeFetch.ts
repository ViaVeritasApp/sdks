/** A `fetch` that answers from a handler and remembers every request: what the tests stand the API up with. */
export type TSeen = {method: string; url: string; headers: Record<string, string>; body: any};

export function fakeFetch(handler: (request: TSeen) => {status: number; body?: unknown; headers?: Record<string, string>} | Promise<{status: number; body?: unknown; headers?: Record<string, string>}>) {
    const seen: TSeen[] = [];
    const impl = (async (url: string, init: RequestInit = {}) => {
        const request: TSeen = {method: init.method ?? 'GET', url, headers: {...(init.headers as Record<string, string>)}, body: init.body ? JSON.parse(String(init.body)) : undefined};
        seen.push(request);
        const answer = await handler(request);
        return new Response(answer.status === 304 || answer.body === undefined ? null : JSON.stringify(answer.body), {status: answer.status, headers: answer.headers});
    }) as typeof fetch;
    return {impl, seen};
}
