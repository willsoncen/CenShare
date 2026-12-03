/**
 * Minimal structured logger.
 *
 * PRIVACY RULE (DESIGN.md §5.5 / PROTOCOL.md §6): logs may contain only
 * device names, timestamps and byte counts. NEVER pass a file name, file
 * content, token, or pairing code to this logger. Callers are responsible
 * for only logging safe fields; this module intentionally has no knowledge
 * of file metadata so it cannot leak it by accident.
 */

export type LogLevel = 'debug' | 'info' | 'warn' | 'error';

const LEVELS: Record<LogLevel, number> = { debug: 0, info: 1, warn: 2, error: 3 };

let currentLevel: LogLevel = (process.env.LOG_LEVEL as LogLevel) || 'info';
if (!(currentLevel in LEVELS)) currentLevel = 'info';

export function setLogLevel(level: LogLevel): void {
  currentLevel = level;
}

export function log(
  level: LogLevel,
  message: string,
  fields?: Record<string, string | number | boolean | undefined>,
): void {
  if (LEVELS[level] < LEVELS[currentLevel]) return;
  const entry = {
    ts: new Date().toISOString(),
    level,
    msg: message,
    ...(fields ?? {}),
  };
  const line = JSON.stringify(entry);
  if (level === 'error' || level === 'warn') console.error(line);
  else console.log(line);
}
