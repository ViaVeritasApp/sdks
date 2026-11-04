/** Where the SDK says what went wrong; quiet but for errors unless the app passes its own (`console` for everything). */
export interface Logger {
    debug(message: string, ...details: unknown[]): void;
    warn(message: string, ...details: unknown[]): void;
    error(message: string, ...details: unknown[]): void;
}

export const quietLogger = (): Logger => ({
    debug: () => {},
    warn: () => {},
    error: (message, ...details) => console.error(`[viaveritas] ${message}`, ...details),
});
