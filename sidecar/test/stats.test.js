// The IMAP counters as the line of the Connections section (src/stats.js)
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { byteSize, statsLine } from '../src/stats.js';

describe('the stats line', () => {
    it('writes the counters the way every shell shows them', () => {
        const stats = { sessions: 2, logins: 1, commands: { total: 7, OK: 6, NO: 1, BAD: 0 }, latency: { p95: 1.234 }, bytes: { in: 100, out: 2048 } };
        assert.equal(
            statsLine(stats),
            'IMAP: 2 sessions  \u00b7  1 login  \u00b7  7 commands (1 NO, 0 BAD)  \u00b7  p95 1.23 ms  \u00b7  in 100 bytes, out 2.0 KB'
        );
    });

    it('leaves out the latency before the first command and counts one in the singular', () => {
        const stats = { sessions: 1, logins: 0, commands: { total: 1, NO: 0, BAD: 0 }, latency: { count: 0, p95: null }, bytes: { in: 1, out: 0 } };
        assert.equal(statsLine(stats), 'IMAP: 1 session  \u00b7  0 logins  \u00b7  1 command (0 NO, 0 BAD)  \u00b7  in 1 byte, out 0 bytes');
    });

    it('formats sizes in binary units', () => {
        assert.deepEqual([0, 1023, 1536, 10 * 1024, 5 * 1024 * 1024, 3 * 1024 ** 4, 2048 * 1024 ** 4].map(byteSize), [
            '0 bytes',
            '1023 bytes',
            '1.5 KB',
            '10 KB',
            '5.0 MB',
            '3.0 TB',
            '2048 TB'
        ]);
    });
});
