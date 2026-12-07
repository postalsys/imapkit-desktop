// The IMAP counters of the Connections section as the one line every shell shows

/**
 * "1 session", "2 sessions"
 *
 * @param {Number} count
 * @param {String} word The singular
 * @return {String}
 */
export const plural = (count, word) => `${count} ${word}${count === 1 ? '' : 's'}`;

/**
 * A size in bytes as a person reads it: 512 bytes, 1.5 KB, 12 MB
 *
 * @param {Number} bytes
 * @return {String}
 */
export function byteSize(bytes) {
    const units = ['KB', 'MB', 'GB', 'TB'];
    if (!(bytes >= 1024)) {
        return plural(bytes || 0, 'byte');
    }
    let value = bytes / 1024;
    let unit = 0;
    while (value >= 1024 && unit < units.length - 1) {
        value /= 1024;
        unit++;
    }
    return `${value.toFixed(value < 10 ? 1 : 0)} ${units[unit]}`;
}

/**
 * The counters as one line: sessions, logins, commands with NO and BAD, the latency and the traffic
 *
 * @param {Object} stats The result of imapkit's control.stats()
 * @return {String} "IMAP: 2 sessions  ·  1 login  ·  7 commands (1 NO, 0 BAD)  ·  p95 1.23 ms  ·  in 100 bytes, out 2.0 KB"
 */
export function statsLine(stats) {
    const commands = stats.commands || {};
    const bytes = stats.bytes || {};
    const p95 = stats.latency && stats.latency.p95;
    const parts = [
        plural(stats.sessions || 0, 'session'),
        plural(stats.logins || 0, 'login'),
        `${plural(commands.total || 0, 'command')} (${commands.NO || 0} NO, ${commands.BAD || 0} BAD)`,
        typeof p95 === 'number' && `p95 ${p95.toFixed(2)} ms`,
        `in ${byteSize(bytes.in)}, out ${byteSize(bytes.out)}`
    ];
    return 'IMAP: ' + parts.filter(Boolean).join('  ·  ');
}
