/**
 * Where the SDK says what went wrong; quiet but for errors unless the app passes its own (`console` for everything).
 *
 * Nothing the SDK does after it is made throws into the app: failures land here instead.
 */
export interface Logger {
    /** What the SDK is doing, for following it closely. */
    debug(message: string, ...details: unknown[]): void;
    /** What failed and will be tried again, or was worked around: values not read, events not sent yet, storage refused. */
    warn(message: string, ...details: unknown[]): void;
    /** What failed for good: events the API refused and dropped, a listener that threw. */
    error(message: string, ...details: unknown[]): void;
}

/**
 * The logger a client uses unless given one: errors to `console.error`, prefixed `[viaveritas]`, and nothing else.
 *
 * @returns A new logger.
 */
export const quietLogger = (): Logger => ({
    debug: () => {},
    warn: () => {},
    error: (message, ...details) => console.error(`[viaveritas] ${message}`, ...details),
});
