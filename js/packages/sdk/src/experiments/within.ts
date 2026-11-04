/** Resolves when the work does, or after `ms` regardless; the timer never holds a process open. */
export function within(work: Promise<unknown>, ms: number): Promise<void> {
    return new Promise((resolve) => {
        const timer = setTimeout(resolve, ms);
        (timer as {unref?: () => void}).unref?.();
        work.then(
            () => resolve(),
            () => resolve()
        ).finally(() => clearTimeout(timer));
    });
}
