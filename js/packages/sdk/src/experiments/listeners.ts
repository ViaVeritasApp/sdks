import type {Logger} from '../core/index.js';

/** Listeners of the features whose values changed. */
export class Listeners {
    private listeners = new Set<(changed: string[]) => void>();
    /** Goes up with every change: what a UI library's store compares. */
    revision = 0;

    constructor(private readonly logger: Logger) {}

    add(listener: (changed: string[]) => void) {
        this.listeners.add(listener);
        return () => void this.listeners.delete(listener);
    }

    emit(changed: string[]) {
        if (!changed.length) return;
        this.revision += 1;
        for (const listener of this.listeners) {
            try {
                listener(changed);
            } catch (error) {
                this.logger.error('a change listener failed', error);
            }
        }
    }
}
